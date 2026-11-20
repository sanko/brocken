use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use IPC::Open3            ();
use Symbol                qw[gensym];
use Test2::Tools::Brocken qw[answers executable_targets temp_path];

# caller() and the backtrace helpers walk native frame pointers and resolve names/locations through the linker's
# .brk_sym/.brk_line tables. Wasm lowers frame_addr/func_addr/rodata_addr to null, so these checks are native-only.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

sub chk ( $source, $want, $label ) {
    answers( $source, $want, $label, targets => [@native_targets] );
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
