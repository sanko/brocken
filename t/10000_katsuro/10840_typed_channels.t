use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[wasm_platform];

no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

sub run_source ( $label, $src, $want_exit, $want_stdout ) {
    my $brocken = Brocken->new;
    my $module  = eval { $brocken->compile($src) };
    if ($@) {
        fail("$label compiles");
        diag($@);
        return;
    }
    pass("$label compiles");

    my $funcs = $brocken->codegen->emit_functions( $module->functions );
    my $exe   = $brocken->tmpdir . '/typed_chan_' . $label . $brocken->ext;
    $brocken->linker->write_executable( $exe, $funcs, $brocken->platform );

    my $stdout = `$exe`;
    my $raw    = $?;
    $stdout =~ s/\r\n/\n/g;
    is( $raw & 127, 0, "$label is not killed by a signal" );
    is( $raw >> 8, $want_exit, "$label exit code" );
    is( $stdout, $want_stdout, "$label stdout" );
    unlink $exe if -e $exe;
    return;
}

sub expect_compile_error ( $label, $src, $pattern ) {
    my $ok  = eval { Brocken->new->compile($src); 1 };
    my $err = $@;
    ok( !$ok, "$label is rejected" );
    like( $err, $pattern, "$label has the expected diagnostic" );
    return;
}

subtest 'chan is a typed source alias for the pointer handle' => sub {
    my $prog = Brocken->new->parse(<<'BROCKEN');
my chan $queue;
sub relay(chan $out, i64 $value) :returns(chan) { return $out; }
BROCKEN
    is( $prog->statements->[0]->type, 'chan', 'my chan declares a chan-typed slot' );
    is( $prog->statements->[1]->params->[0]{type}, 'chan', 'a worker parameter can be typed chan' );
    is( $prog->statements->[1]->return_type, 'chan', 'a return annotation can be typed chan' );

    my $module = Brocken->new->compile(<<'BROCKEN');
my chan $queue = Brocken::chan_create(1);
Brocken::chan_send($queue, 7);
my i64 $value = Brocken::chan_recv($queue);
Brocken::chan_close($queue);
exit($value == 7 ? 0 : 1);
BROCKEN
    my $text = $module->as_string;
    like( $text, qr/chan_create/, 'chan_create still lowers to the channel builder' );
    like( $text, qr/alloca ptr/, 'a chan local lowers to a pointer slot' );

    my $shared = Brocken->new->compile('my chan $q = Brocken::chan_create_shared(1);');
    like( $shared->as_string, qr/chan_create_shared/, 'chan_create_shared lowers to the shared builder' );
};

subtest 'shared-memory thread types are gated and lower to pointer slots' => sub {
    expect_compile_error(
        'thread without the shared-thread feature',
        'my thread $worker;',
        qr/Expected variable name after 'my'/
    );
    expect_compile_error(
        'shared without the shared-thread feature',
        'my shared $cell;',
        qr/Expected variable name after 'my'/
    );

    my $prog = Brocken->new->parse(<<'BROCKEN');
use feature 'brocken_shared_threads';
my thread $worker;
my shared $cell;
sub spawn(thread $handle, shared $slot) :returns(thread) { return $handle; }
BROCKEN
    is( $prog->statements->@*, 3, 'the feature pragma leaves only the three real statements' );
    is( $prog->statements->[0]->type, 'thread', 'my thread declares a gated thread-typed slot' );
    is( $prog->statements->[1]->type, 'shared', 'my shared declares a gated shared-pointer slot' );
    is( $prog->statements->[2]->params->[0]{type}, 'thread', 'a parameter can be typed thread' );
    is( $prog->statements->[2]->params->[1]{type}, 'shared', 'a parameter can be typed shared' );
    is( $prog->statements->[2]->return_type, 'thread', 'a return annotation can be typed thread' );

    my $module = Brocken->new->compile(<<'BROCKEN');
use feature 'brocken_shared_threads';
my thread $worker;
my shared $cell;
exit 0;
BROCKEN
    my ($entry) = grep { $_->name eq '_BROCKEN_ENTRY' } $module->functions->@*;
    ok( $entry, 'the compiled module has an entry function' );
    my $text = $entry->as_string;
    like( $text, qr/alloca ptr[^\n]*type="thread"/, 'a thread handle lowers to a typed pointer slot' );
    like( $text, qr/alloca ptr[^\n]*type="shared"/, 'a shared pointer lowers to a typed pointer slot' );
};

subtest 'Wasm rejects shared-memory thread types' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    my $ok = eval {
        $brocken->compile(<<'BROCKEN');
use feature 'brocken_shared_threads';
my thread $worker;
BROCKEN
        1;
    };
    ok( !$ok, 'Wasm rejects a typed thread handle' );
    like( $@, qr/Shared-memory thread types are not supported on Wasm targets/, 'the diagnostic names the gated domain' );
};

subtest 'channel intrinsics require a pointer-shaped handle' => sub {
    expect_compile_error(
        'an integer passed as a channel handle',
        'Brocken::chan_send(1, 2);',
        qr/first argument to Brocken::chan_send must be a chan handle/
    );
    expect_compile_error(
        'an integer passed to chan_recv',
        'my i64 $v = Brocken::chan_recv(1);',
        qr/first argument to Brocken::chan_recv must be a chan handle/
    );
};

subtest 'typed channels still lower on Wasm' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    my $module  = eval {
        $brocken->compile(<<'BROCKEN');
my chan $queue = Brocken::chan_create(1);
Brocken::chan_send($queue, 7);
Brocken::chan_close($queue);
BROCKEN
    };
    ok( $module, 'Wasm accepts typed channel handles' ) or diag($@);
};

subtest 'a shared chan handle crosses into a share-nothing isolate' => sub {
    my $host = Brocken->new->platform;
    skip 'Cross-isolate channels only on native hosts', 4 unless $host->is_native;
    skip 'Isolate spawn segfaults on illumos',           4 if $host->is_solaris;

    run_source(
        'shared_handoff',
        <<'BROCKEN',
use feature 'brocken_native_types';
my chan $results = Brocken::chan_create_shared(2);

sub double(chan $out, i64 $value) :returns(i64) {
    Brocken::chan_send($out, $value * 2);
    return 0;
}

my i64 $first = Brocken::isolate_create(double, $results, 21);
my i64 $second = Brocken::isolate_create(double, $results, 7);
my i64 $first_status = Brocken::isolate_join($first);
my i64 $second_status = Brocken::isolate_join($second);
my i64 $left = Brocken::chan_recv($results);
my i64 $right = Brocken::chan_recv($results);
say($first_status + $second_status);
say($left + $right);
Brocken::chan_close($results);
exit 0;
BROCKEN
        0,
        "0\n56\n"
    );
};

subtest 'an inline isolate worker captures a typed channel explicitly' => sub {
    my $host = Brocken->new->platform;
    skip 'Cross-isolate channels only on native hosts', 4 unless $host->is_native;
    skip 'Isolate spawn segfaults on illumos',           4 if $host->is_solaris;

    run_source(
        'inline_shared_handoff',
        <<'BROCKEN',
use feature 'brocken_native_types';
my chan $results = Brocken::chan_create_shared(2);
my i64 $value = 21;
my i64 $iso = Brocken::isolate_create(sub {
    Brocken::chan_send($results, $value * 2);
    return 0;
}, $results, $value);
my i64 $status = Brocken::isolate_join($iso);
my i64 $got = Brocken::chan_recv($results);
say($status);
say($got);
Brocken::chan_close($results);
exit 0;
BROCKEN
        0,
        "0\n42\n"
    );
};

subtest 'a CCB created inside an isolate survives join' => sub {
    my $host = Brocken->new->platform;
    skip 'Isolate channels only on native hosts', 4 unless $host->is_native;
    skip 'Isolate spawn segfaults on illumos',    4 if $host->is_solaris;

    # The bridge is an ordinary channel so it can carry the raw CCB bits. The worker's CCB must be process-owned:
    # isolate_join unmaps the worker heap before the parent uses the handle it received.
    run_source(
        'worker_ccb',
        <<'BROCKEN',
use feature 'brocken_native_types';
my chan $bridge = Brocken::chan_create(1);

sub make(chan $bridge) :returns(i64) {
    my chan $local = Brocken::chan_create_shared(1);
    Brocken::chan_send($bridge, builtin::refaddr($local));
    return 0;
}

my i64 $iso = Brocken::isolate_create(make, $bridge);
my i64 $bits = Brocken::chan_recv($bridge);
my i64 $status = Brocken::isolate_join($iso);
my chan $local = $bits;
Brocken::chan_send($local, 99);
my i64 $value = Brocken::chan_recv($local);
say($value);
say($status);
Brocken::chan_close($local);
Brocken::chan_close($bridge);
exit 0;
BROCKEN
        0,
        "99\n0\n"
    );
};

done_testing;
