use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Lindsay;
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];
use IPC::Open3            ();
use Symbol                qw[gensym];
use Test2::Tools::Brocken qw[answers executable_targets run_exec temp_path];

# caller() and the backtrace helpers walk native frame pointers and resolve names/locations through the linker's
# .brk_sym/.brk_line tables. Wasm lowers frame_addr/func_addr/rodata_addr to null, so the frame-name checks below are
# native-only; the cross-target subtests separately assert the documented empty/undef degradation.
my @all_targets    = executable_targets();
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } @all_targets;
my @wasm_targets   = grep { $_->[0] eq 'wasm32-unknown-wasi' } @all_targets;

sub chk ( $source, $want, $label ) {
    answers( $source, $want, $label, targets => [@native_targets] );
}

sub chk_all ( $source, $want, $label ) {
    answers( $source, $want, $label, targets => [@all_targets] );
}

sub chk_wasm ( $source, $want, $label ) {
    answers( $source, $want, $label, targets => [@wasm_targets] );
}

sub compile_error ( $source, $pattern, $label ) {
    my $brocken = Brocken->new;
    eval { $brocken->compile($source) };
    like( $@, $pattern, $label );
}

# Link one host executable and read its streams. `answers` compares exit status only, so the diagnostics subtest uses
# this path to prove the new trace helpers did not add a location suffix to `warn` or `die`.
sub host_run ($source) {
    my $brocken = Brocken->new;
    my $module  = $brocken->compile($source);
    my $funcs   = $brocken->codegen->emit_functions( $module->functions );
    $brocken->linker->set_rodata( $module->rodata ) if $module->rodata && keys %{ $module->rodata };
    my $file = temp_path('caller_backtrace') . $brocken->ext;
    $brocken->linker->write_executable( $file, $funcs, $brocken->platform );

    my $err = gensym;
    my $pid = IPC::Open3::open3( my $in, my $out, $err, $file );
    close $in;
    my $stdout = do { local $/; <$out> } // '';
    my $stderr = do { local $/; <$err> } // '';
    waitpid $pid, 0;
    my $status = $? >> 8;
    unlink $file if -e $file;
    if ( $^O eq 'MSWin32' ) {
        for ( $stdout, $stderr ) {s/\r\n/\n/g}
    }
    return ( $stdout, $stderr, $status );
}

# Katsuro has no source-level fiber syntax, so the fiber checks compile a `probe` sub with the builtins and wrap it in
# hand-built Lindsay fiber/driver functions. A fresh fiber receives the ICB in its first argument slot, which is the
# hidden %__heap_base the compiled probe expects; the driver initializes that heap before the first transfer.
sub fiber_probe ( $source, $want, $label, $transfers = 1 ) {
    my $brocken = Brocken->new;
    my $module  = $brocken->compile($source);
    my %by_name = map { $_->name => $_ } $module->functions->@*;
    my $init    = $by_name{'Brocken::Runtime::_init'} or die "missing runtime initializer\n";
    my $probe   = $by_name{'probe'}                   or die "missing probe sub\n";

    my $i64 = Brocken::Lindsay::IR::Type::i64();
    my $ptr = Brocken::Lindsay::IR::Type::ptr();

    my $fiber_fn = Brocken::Lindsay::IR::Function->new(
        name        => 'fiber_probe',
        return_type => $i64,
        params      => [ Brocken::Lindsay::IR::Value->new( type => $ptr, name => '%__heap_base' ) ],
    );
    my $fb = Brocken::Lindsay::IR::Builder->new();
    $fb->position_at_end( $fiber_fn->append_block('entry') );
    my @results;
    for my $i ( 1 .. $transfers ) {
        push @results, $fb->build_call(
            $probe,
            [ $fiber_fn->params->[0], Brocken::Lindsay::IR::Constant->new( type => $i64, value => 2 ) ],
            "%probe.res$i"
        );
        $fb->build_fiber_yield( $results[-1], "%probe.yv$i" );
    }
    $fb->build_ret( $results[-1] );

    my $driver = Brocken::Lindsay::IR::Function->new(
        name        => '_BROCKEN_ENTRY',
        return_type => $i64,
        params      => [ Brocken::Lindsay::IR::Value->new( type => $ptr, name => '%__heap_base' ) ],
    );
    my $db = Brocken::Lindsay::IR::Builder->new();
    $db->position_at_end( $driver->append_block('entry') );
    $db->build_call(
        $init,
        [ $driver->params->[0], Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1048576 ) ],
        undef
    );
    my $fcb = $db->build_fiber_create( $fiber_fn, [], '%fcb' );
    my @received;
    for my $i ( 1 .. $transfers ) {
        push @received, $db->build_fiber_transfer(
            $fcb,
            Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ),
            "%recv$i"
        );
    }
    my $combined = $received[0];
    for my $i ( 2 .. $transfers ) {
        $combined = $db->build_add(
            $db->build_mul( $combined, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 10 ), "%scale$i" ),
            $received[ $i - 1 ],
            "%combined$i"
        );
    }
    $db->build_ret($combined);

    my @funcs = ( ( grep { $_->name ne '_BROCKEN_ENTRY' } $module->functions->@* ), $fiber_fn, $driver );
    my $blobs = $brocken->codegen->emit_functions( \@funcs );
    $brocken->linker->set_rodata( $module->rodata ) if $module->rodata && keys %{ $module->rodata };
    my $file = temp_path('caller_backtrace_fiber') . $brocken->ext;
    $brocken->linker->write_executable( $file, $blobs, $brocken->platform );
    run_exec( $file, expected_exit => $want, name => $label );
    unlink $file if -e $file;
    return;
}

subtest 'bare caller uses Perl frame numbering' => sub {
    chk( <<'BROCKEN', 1, 'scalar caller(0) is the caller package' );
package A {
    sub who() :returns(i64) {
        my String $pkg = caller();
        if ($pkg eq "B") { return 1; }
        return 0;
    }
}
package B {
    sub go() :returns(i64) { return A::who(); }
}
exit B::go();
BROCKEN

    chk( <<'BROCKEN', 1, 'scalar caller(1) is the next caller package' );
package A {
    sub one() :returns(i64) {
        my String $pkg = caller(1);
        if ($pkg eq "C") { return 1; }
        return 0;
    }
}
package B {
    sub two() :returns(i64) { return A::one(); }
}
package C {
    sub three() :returns(i64) { return B::two(); }
}
exit C::three();
BROCKEN

    chk( 'my String $p = caller(); if (defined($p)) { exit 0; } exit 1;',
        1, 'top-level scalar caller is undef rather than a package name' );

    chk( <<'BROCKEN', 1, 'scalar caller beyond the stack depth is undef' );
package A {
    sub deep() :returns(i64) {
        my String $pkg = caller(99);
        if (defined($pkg)) { return 0; }
        return 1;
    }
}
exit A::deep();
BROCKEN
};

subtest 'list caller exposes the Perl fields' => sub {
    chk( <<'BROCKEN', 1, 'caller(0) list fields match package, file, line and subroutine' );
package A {
    sub fields() :returns(i64) {
        my (String $pkg, String $file, i64 $line, String $sub) = caller(0);
        if ($pkg eq "B" && $file eq __FILE__ && $line > 0 && $sub eq "A::fields") { return 1; }
        return 0;
    }
}
package B {
    sub go() :returns(i64) { return A::fields(); }
}
exit B::go();
BROCKEN

    chk( <<'BROCKEN', 1, 'all eleven caller fields can be bound positionally' );
package A {
    sub fields() :returns(i64) {
        my (String $pkg, String $file, i64 $line, String $sub,
            i64 $hasargs, i64 $wantarray, Any $evaltext, i64 $is_require,
            i64 $hints, i64 $bitmask, Any $hinthash) = caller(0);
        if (defined($evaltext)) { return 0; }
        if (defined($hinthash)) { return 0; }
        if ($pkg eq "B" && $sub eq "A::fields") { return 1; }
        return 0;
    }
}
package B {
    sub go() :returns(i64) { return A::fields(); }
}
exit B::go();
BROCKEN

    chk( <<'BROCKEN', 1, 'list caller beyond the stack depth is empty' );
package A {
    sub deep() :returns(i64) {
        my (Any $pkg, Any $file, Any $line, Any $sub,
            Any $hasargs, Any $wantarray, Any $evaltext, Any $is_require,
            Any $hints, Any $bitmask, Any $hinthash) = caller(99);
        if (defined($pkg))  { return 0; }
        if (defined($file)) { return 0; }
        if (defined($line)) { return 0; }
        if (defined($sub))  { return 0; }
        return 1;
    }
}
exit A::deep();
BROCKEN
};

subtest 'programmatic and stringified backtraces' => sub {
    chk( <<'BROCKEN', 1, 'backtrace() is a flat five-field-per-frame list' );
package A {
    sub trace() :returns(i64) {
        my (String $sub0, String $pkg0, String $file0, i64 $line0, i64 $col0,
            String $sub1, String $pkg1, String $file1, i64 $line1, i64 $col1) = builtin::backtrace();
        if ($sub0 eq "A::trace" && $pkg0 eq "A" && $line0 > 0 &&
            defined($sub1) && $pkg1 eq "main") { return 1; }
        return 0;
    }
}
exit A::trace();
BROCKEN

    chk( <<'BROCKEN', 1, 'backtrace_string() uses the Stack trace format' );
package A {
    sub trace() :returns(i64) {
        my String $text = builtin::backtrace_string();
        my i64 $head = Brocken::Runtime::str_index($text, "Stack trace:", 0);
        my i64 $frame = Brocken::Runtime::str_index($text, "  at A::trace", 0);
        if ($head == 0 && $frame >= 0) { return 1; }
        return 0;
    }
}
exit A::trace();
BROCKEN
};

subtest 'recursive frames stay ordered' => sub {
    chk( <<'BROCKEN', 1, 'caller(0) names every recursive frame and caller(1) reaches the outer frame' );
sub rec(i64 $n) :returns(i64) {
    my (String $pkg0, String $file0, i64 $line0, String $sub0) = caller(0);
    if ($sub0 ne "rec") { return 0; }
    if ($file0 ne __FILE__) { return 0; }
    if ($line0 <= 0) { return 0; }
    if ($pkg0 ne "main") { return 0; }
    if ($n == 0) {
        my (String $pkg1, String $file1, i64 $line1, String $sub1) = caller(1);
        if ($pkg1 ne "main") { return 0; }
        if ($line1 <= 0) { return 0; }
        return 1;
    }
    return rec($n - 1);
}
sub start() :returns(i64) { return rec(3); }
exit start();
BROCKEN

    chk( <<'BROCKEN', 1, 'backtrace skip and max select the named frames' );
sub leaf() :returns(i64) {
    my (String $s0, Any $p0, Any $f0, Any $l0, Any $c0,
        String $s1, Any $p1, Any $f1, Any $l1, Any $c1) = builtin::backtrace(0, 2);
    if ($s0 ne "leaf") { return 0; }
    if ($s1 ne "middle") { return 0; }
    if (!defined($p0)) { return 0; }
    if (!defined($f0)) { return 0; }
    if ($l0 <= 0) { return 0; }
    my (String $skip0) = builtin::backtrace(1, 1);
    if ($skip0 ne "middle") { return 0; }
    return 1;
}
sub middle() :returns(i64) { return leaf(); }
exit middle();
BROCKEN

    chk( <<'BROCKEN', 1, 'backtrace_string lists one line per recursive call' );
sub leaf(i64 $n) :returns(i64) {
    if ($n > 0) { return leaf($n - 1); }
    my String $t = builtin::backtrace_string(0, 8);
    my i64 $pos = 0;
    my i64 $count = 0;
    while (true) {
        my i64 $at = Brocken::Runtime::str_index($t, "  at leaf", $pos);
        if ($at < 0) { last; }
        $count = $count + 1;
        $pos = $at + 1;
    }
    if ($count != 4) { return 0; }
    return 1;
}
sub start() :returns(i64) { return leaf(3); }
exit start();
BROCKEN
};

subtest 'closures keep their frame on the chain' => sub {
    chk( <<'BROCKEN', 1, 'caller(0) sees the hidden closure and its caller package' );
package A {
    sub make(i64 $seed) {
        my i64 $n = $seed;
        return sub () :returns(i64) {
            my (String $pkg, String $file, i64 $line, String $sub) = caller(0);
            if ($n != 41) { return 0; }
            if ($pkg ne "A") { return 0; }
            if ($file ne __FILE__) { return 0; }
            if ($line <= 0) { return 0; }
            if (Brocken::Runtime::str_index($sub, "__closure_", 0) < 0) { return 0; }
            return 1;
        };
    }
    sub go() :returns(i64) { my $f = make(41); return $f(); }
}
exit A::go();
BROCKEN

    chk( <<'BROCKEN', 1, 'backtrace_string names the hidden closure frame' );
package A {
    sub make(i64 $seed) {
        my i64 $n = $seed;
        return sub () :returns(i64) {
            if ($n != 41) { return 0; }
            my String $t = builtin::backtrace_string();
            if (Brocken::Runtime::str_index($t, "Stack trace:", 0) != 0) { return 0; }
            if (Brocken::Runtime::str_index($t, "__closure_", 0) < 0) { return 0; }
            return 1;
        };
    }
    sub go() :returns(i64) { my $f = make(41); return $f(); }
}
exit A::go();
BROCKEN
};

subtest 'caller and backtrace survive fiber switches' => sub {
    SKIP: {
        skip 'fiber frame tests only run on native hosts', 2 unless Brocken->new->platform->is_native;
        my $source = <<'BROCKEN';
sub probe() :returns(i64) {
    my (String $pkg, String $file, i64 $line, String $sub) = caller(0);
    if ($pkg ne "main") { return 1; }
    if ($file ne __FILE__) { return 2; }
    if ($line <= 0) { return 3; }
    if ($sub ne "probe") { return 4; }
    my (String $s0, Any $p0, Any $f0, Any $l0, Any $c0,
        String $s1, Any $p1, Any $f1, Any $l1, Any $c1) = builtin::backtrace(0, 2);
    if ($s0 ne "probe") { return 5; }
    if ($s1 ne "fiber_probe") { return 6; }
    return 0;
}
BROCKEN

        fiber_probe( $source, 0, 'a freshly scheduled fiber exposes the probe and wrapper frames', 1 );
        fiber_probe( $source, 0, 'a resumed fiber exposes the same frames after a yield', 2 );
    }
};

subtest 'out-of-range frames are empty on every target' => sub {
    chk_all( <<'BROCKEN', 0, 'native and Wasm targets agree on out-of-range frames' );
sub probe() :returns(i64) {
    my String $s = caller(99);
    if (defined($s)) { return 1; }
    my (Any $p, Any $f, Any $l, Any $sub) = caller(99);
    if (defined($p))   { return 1; }
    if (defined($f))   { return 1; }
    if (defined($l))   { return 1; }
    if (defined($sub)) { return 1; }
    my (Any $b0) = builtin::backtrace(99, 1);
    if (defined($b0)) { return 1; }
    my String $text = builtin::backtrace_string(99, 1);
    if (Brocken::Runtime::str_index($text, "  at ", 0) >= 0) { return 1; }
    return 0;
}
exit probe();
BROCKEN
};

subtest 'Wasm frame helpers degrade to empty results' => sub {
    SKIP: {
        skip 'Wasm runner is unavailable', 4 unless @wasm_targets;
        chk_wasm( <<'BROCKEN', 0, 'scalar caller is undef without native frame pointers' );
package A {
    sub who() :returns(i64) { my String $p = caller(0); if (defined($p)) { return 1; } return 0; }
}
exit A::who();
BROCKEN

        chk_wasm( <<'BROCKEN', 0, 'list caller fields are all undef' );
package A {
    sub who() :returns(i64) {
        my (Any $p, Any $f, Any $l, Any $s, Any $a, Any $w, Any $e, Any $r, Any $h, Any $b, Any $hh) = caller(0);
        if (defined($p)) { return 1; }
        if (defined($f)) { return 1; }
        if (defined($l)) { return 1; }
        if (defined($s)) { return 1; }
        return 0;
    }
}
exit A::who();
BROCKEN

        chk_wasm( <<'BROCKEN', 0, 'backtrace fields are all undef' );
package A {
    sub trace() :returns(i64) {
        my (Any $s0, Any $p0, Any $f0, Any $l0, Any $c0) = builtin::backtrace();
        if (defined($s0)) { return 1; }
        if (defined($p0)) { return 1; }
        if (defined($f0)) { return 1; }
        if (defined($l0)) { return 1; }
        if (defined($c0)) { return 1; }
        return 0;
    }
}
exit A::trace();
BROCKEN

        chk_wasm( <<'BROCKEN', 0, 'backtrace_string keeps the header but adds no frames' );
package A {
    sub trace() :returns(i64) {
        my String $s = builtin::backtrace_string();
        if (Brocken::Runtime::str_index($s, "Stack trace:", 0) != 0) { return 1; }
        if (Brocken::Runtime::str_index($s, "  at ", 0) >= 0) { return 1; }
        return 0;
    }
}
exit A::trace();
BROCKEN
    }
};

subtest 'caller and backtrace argument errors' => sub {
    compile_error( 'my i64 $x = caller;', qr/caller requires parentheses/,
        'bare caller without parentheses is rejected' );
    compile_error( 'my i64 $x = builtin::caller(0, 1);', qr/builtin::caller expects at most one argument/,
        'caller takes at most one frame argument' );
    compile_error( 'my i64 $x = builtin::backtrace(0, 1, 2);', qr/builtin::backtrace expects at most two arguments/,
        'backtrace takes at most skip and max' );
    compile_error( 'my String $x = builtin::backtrace_string(0, 1, 2);',
        qr/builtin::backtrace_string expects at most two arguments/,
        'backtrace_string takes at most skip and max' );
};

subtest 'diagnostics keep their original wording' => sub {
    my ( undef, $err, $status ) = host_run('warn "hello"; exit(7);');
    is $err,    "hello\n", 'warn still writes only its message and newline';
    is $status, 7,         'warn still continues execution';

    ( undef, $err, $status ) = host_run('die "BOOM"; exit(0);');
    is $err,    "BOOM\n", 'die still writes only its message and newline';
    is $status, 255,      'die still ends with Perl\'s status';
};

done_testing;
