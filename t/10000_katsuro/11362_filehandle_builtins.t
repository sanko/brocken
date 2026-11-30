use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Lindsay::IR;
use IPC::Open3            ();
use Symbol                qw[gensym];
use Test2::Tools::Brocken qw[temp_path wasm_platform];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

# The filehandle builtins sit directly on the opaque descriptor layer from 11359. `open` folds a literal mode into
# descriptor flags and calls the C `open`/`close` fd family; `print $fh`/`say $fh` reuse the descriptor's fd and the
# existing write path. Wasm has no file IO imports yet, so those programs are rejected at compile time.
sub native_source ($sink) {
    return <<"BROCKEN";
use feature 'brocken_native_types';
my ptr \$fh = open("w", "$sink");
print \$fh "written";
say \$fh 42;
close(\$fh);
exit 0;
BROCKEN
}

sub link_host ($src) {
    my $brocken = Brocken->new;
    my $module  = $brocken->compile($src);
    my $funcs   = $brocken->codegen->emit_functions( $module->functions );
    $brocken->linker->set_rodata( $module->rodata ) if $module->rodata && keys %{ $module->rodata };
    my $file = temp_path('filehandle_builtins') . $brocken->ext;
    $brocken->linker->write_executable( $file, $funcs, $brocken->platform );
    return $file;
}

sub host_run ($src) {
    my $file = link_host($src);
    my $err  = gensym;
    my $pid  = IPC::Open3::open3( my $in, my $out, $err, $file );
    close $in;
    my $stdout = do { local $/; <$out> }
        // '';
    my $stderr = do { local $/; <$err> }
        // '';
    waitpid $pid, 0;
    my $status = $? >> 8;
    unlink $file if -e $file;
    return ( $stdout, $stderr, $status );
}
subtest 'open/close and handle-directed print/say have compact AST nodes' => sub {
    my $prog = Brocken->new->parse( native_source('NUL') );
    is( $prog->statements->@*, 5, 'declaration, two prints, close, exit' );
    my $open = $prog->statements->[0]->init;
    ok( $open->isa('Brocken::Katsuro::AST::Expr::Call'), 'open is a call expression' );
    is( $open->func_name, 'open', 'open keeps its source name' );
    ok( $open->builtin_io, 'parser marks the builtin form' );
    is( $open->args->[0]->value, 'w',   'mode is the first argument' );
    is( $open->args->[1]->value, 'NUL', 'path is the second argument' );

    for my $index ( 1, 2 ) {
        my $call = $prog->statements->[$index];
        is( $call->handle, undef, 'no bareword handle string' );
        ok( $call->handle_expr->isa('Brocken::Katsuro::AST::Expr::Var'), 'a handle expression is recorded' );
        is( $call->handle_expr->name, 'fh', 'it is the opened variable' );
    }
    my $close = $prog->statements->[3];
    is( $close->func_name, 'close', 'close keeps its source name' );
    ok( $close->builtin_io, 'close is the builtin form' );
    is( $close->args->[0]->name, 'fh', 'close takes the handle variable' );
    my $user = Brocken->new->parse('sub open { return 1; } my i64 $r = open(2);')->statements->[1]->init;
    is( $user->func_name, 'open', 'a user sub keeps the name' );
    ok( !$user->builtin_io, 'a user sub is not stamped as the I/O builtin' );

    # A lone scalar is printed as data, not mistaken for a handle (Perl's `say $value`).
    my $say_value = Brocken->new->parse('say $e;')->statements->[0];
    is( $say_value->handle_expr,     undef, 'a lone scalar is not a handle' );
    is( $say_value->args->[0]->name, 'e',   'the scalar is the printed argument' );
};
subtest 'open/close lower through the fd-backed descriptor path' => sub {
    my $mod = Brocken->new->compile( native_source('NUL') );
    my ($text) = $mod->as_string() =~ /(define i64 \@_BROCKEN_ENTRY\b.*?\n\})/s;
    ok( $text, 'found the entry body' );
    like( $text, qr/call\s+i64\s+\@(?:_)?open\(ptr\s+\S+,\s*i64\s+577,\s*i64\s+438\)/, 'write mode folds to O_WRONLY|O_CREAT|O_TRUNC with 0666' );
    like( $text, qr/call\s+i64\s+\@(?:_)?write\(i64\s+%/,                              'print $fh writes through the descriptor fd' );
    like( $text, qr/call\s+i64\s+\@(?:_)?close\(i64\s+%/,                              'close passes the descriptor fd' );
    is( scalar( $text =~ /call\s+ptr\s+\@Brocken::Runtime::bump_alloc\([^,]+,\s*i64\s+32\)/g ), 1, 'open allocates one 32-byte descriptor' );
    is( scalar( $text =~ /store\s+i64\s+67371009\b/g ),                                         1, 'the descriptor has the leaf tag-4 header' );
};
subtest 'open modes fold to the expected flags' => sub {
    my %expected = ( r => [ 0, 1 ], 'r+' => [ 2, 3 ], w => [ 577, 2 ], a => [ 1089, 2 ], x => [ 193, 2 ] );
    for my $mode ( sort keys %expected ) {
        my ( $flags, $mode_bits ) = $expected{$mode}->@*;
        my $src  = "use feature 'brocken_native_types'; my ptr \$fh = open(\"$mode\", \"NUL\"); exit 0;";
        my $text = Brocken->new->compile($src)->as_string;
        like( $text, qr/\@(?:_)?open\(ptr\s+\S+,\s*i64\s+$flags,\s*i64\s+438\)/, "$mode maps to flags $flags" );
        like( $text, qr/store\s+i64\s+$mode_bits,\s+ptr\s+/,                     "$mode stores access bits $mode_bits" );
    }
};
subtest 'malformed builtin calls have explicit diagnostics' => sub {
    my @cases = (
        [ 'open("w");',                       qr/Brocken I\/O: open expects \(mode, path\)/ ],
        [ 'my ptr $fh = open($mode, "NUL");', qr/Brocken I\/O: open expects a literal mode string/ ],
        [ 'my ptr $fh = open("q", "NUL");',   qr/Brocken I\/O: unsupported open mode 'q'/ ],
        [ 'close();',                         qr/Brocken I\/O: close expects one handle/ ]
    );
    for my $case (@cases) {
        my ( $code, $re ) = $case->@*;
        my $src = "use feature 'brocken_native_types';\n$code\nexit 0;";
        my $err;
        eval { Brocken->new->compile($src); 1 } or $err = $@;
        like( $err, $re, "$code is rejected" );
    }
};
subtest 'Wasm rejects file-backed handles until WASI IO imports exist' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    for my $code (
        'my ptr $fh = open("w", "NUL"); exit 0;',
        'my ptr $fh = open("w", "NUL"); print $fh "x"; exit 0;',
        'my ptr $fh = open("w", "NUL"); close($fh); exit 0;'
    ) {
        my $src = "use feature 'brocken_native_types'; $code";
        my $err;
        eval { $brocken->compile($src); 1 } or $err = $@;
        like( $err, qr/Brocken I\/O: file-backed handles are not supported on Wasm yet/, 'Wasm compile is rejected' );
    }
};
subtest 'Wasm STDERR printing stays inside the module' => sub {
    my $mod  = Brocken->new( platform => wasm_platform() )->compile('print STDERR "oops"; exit 0;');
    my $text = $mod->as_string;
    unlike( $text, qr/\@(?:_)?strlen\b/, 'no libc strlen extern is emitted' );
    unlike( $text, qr/\@fflush\b/,       'no libc fflush extern is emitted' );
    like( $text, qr/\@Brocken::Runtime::str_len\b/, 'the managed length helper is used instead' );
};
subtest 'writing to a null-sink handle completes on native hosts' => sub {
    my $sink = $^O eq 'MSWin32' ? 'NUL' : '/dev/null';
    my ( $out, $err, $status ) = host_run( native_source($sink) );
    is( $out,    '', 'print/say to the file handle do not leak to stdout' );
    is( $err,    '', 'no diagnostics reach stderr' );
    is( $status, 0,  'the program exits normally' );
};
done_testing;
