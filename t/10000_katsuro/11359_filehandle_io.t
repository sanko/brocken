use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use IPC::Open3       ();
use Symbol           qw[gensym];
use Test2::Tools::Brocken qw[temp_path];

no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

# Brocken I/O starts with the two standard output streams. `STDOUT` stays on the existing `puts` path; `STDERR` reuses
# the runtime's fd-2 writer so no new IR/runtime functions are needed. Both keep Brocken's current print behavior of
# appending a newline. Wasm's libc shim has no fd-2 writer, so these stream captures are host-only.

sub link_host ($src) {
    my $brocken = Brocken->new;
    my $module  = $brocken->compile($src);
    my $funcs   = $brocken->codegen->emit_functions( $module->functions );
    $brocken->linker->set_rodata( $module->rodata ) if $module->rodata && keys %{ $module->rodata };
    my $file = temp_path('filehandle_io') . $brocken->ext;
    $brocken->linker->write_executable( $file, $funcs, $brocken->platform );
    return $file;
}

sub host_run ($src) {
    my $file = link_host($src);
    my $err  = gensym;
    my $pid  = IPC::Open3::open3( my $in, my $out, $err, $file );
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

subtest 'the parser records an explicit standard handle on say/print' => sub {
    my $prog = Brocken->new->parse('print STDERR "oops"; say STDOUT "ok"; print("plain");');
    is( $prog->statements->@*, 3, 'three statements' );

    is( $prog->statements->[0]->func_name, 'print',  'first call is print' );
    is( $prog->statements->[0]->handle,    'STDERR', 'STDERR is stored on the call node' );
    is( $prog->statements->[0]->args->[0]->value, 'oops', 'handle is not an argument' );

    is( $prog->statements->[1]->func_name, 'say',    'second call is say' );
    is( $prog->statements->[1]->handle,    'STDOUT', 'STDOUT is stored on the call node' );

    is( $prog->statements->[2]->func_name, 'print', 'bare print keeps its call node' );
    ok( !defined $prog->statements->[2]->handle, 'no handle is recorded without a bareword' );

    my $paren = Brocken->new->parse('print STDOUT("x");')->statements->[0];
    is( $paren->handle, 'STDOUT', 'a handle still works with a parenthesised list' );
    is( $paren->args->[0]->value, 'x', 'the parenthesised argument is not the handle' );
};

subtest 'STDIN is rejected as an output handle' => sub {
    my $err;
    eval { Brocken->new->compile('print STDIN "x"; exit 0;'); 1 } or $err = $@;
    like( $err, qr/Brocken I\/O: STDIN is not an output handle/, 'compile reports the unsupported sink' );
};

subtest 'explicit STDOUT keeps the existing print behavior' => sub {
    my ( $out, $err, $status ) = host_run('print STDOUT "out"; say STDOUT "line"; exit 0;');
    is( $out,    "out\nline\n", 'both calls reach stdout' );
    is( $err,    '',            'nothing reaches stderr' );
    is( $status, 0,             'the program exits normally' );
};

subtest 'explicit STDERR writes the stringified list to fd 2' => sub {
    my ( $out, $err, $status ) = host_run('print STDERR "oops"; exit 0;');
    is( $out,    '',       'nothing reaches stdout' );
    is( $err,    "oops\n", 'print STDERR writes its text and a newline' );
    is( $status, 0,        'the program exits normally' );

    ( $out, $err ) = host_run('say STDERR "boom"; exit 0;');
    is( $err, "boom\n", 'say STDERR writes its text and a newline' );

    ( $out, $err ) = host_run('print STDERR "n=", 42, "!"; exit 0;');
    is( $err, "n=42!\n", 'STDERR uses the same variadic stringification as stdout' );
};

subtest 'stdout and stderr stay independent streams' => sub {
    my ( $out, $err, $status ) = host_run('print STDOUT "a"; print STDERR "b"; print STDOUT "c"; exit 0;');
    is( $out,    "a\nc\n", 'stdout keeps only its own writes' );
    is( $err,    "b\n",    'stderr keeps only its own writes' );
    is( $status, 0,        'the program exits normally' );
};

done_testing;
