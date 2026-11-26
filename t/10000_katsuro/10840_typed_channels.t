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

subtest 'a typed chan handle crosses into a share-nothing isolate' => sub {
    my $host = Brocken->new->platform;
    skip 'Cross-isolate channels only on native hosts', 4 unless $host->is_native;
    skip 'Isolate spawn segfaults on illumos',           4 if $host->is_solaris;

    run_source(
        'scalar_handoff',
        <<'BROCKEN',
use feature 'brocken_native_types';
my chan $results = Brocken::chan_create(2);

sub double(chan $out, i64 $value) :returns(i64) {
    Brocken::chan_send($out, $value * 2);
    return 0;
}

my i64 $first = Brocken::isolate_create(double, $results, 21);
my i64 $second = Brocken::isolate_create(double, $results, 7);
my i64 $left = Brocken::chan_recv($results);
my i64 $right = Brocken::chan_recv($results);
my i64 $first_status = Brocken::isolate_join($first);
my i64 $second_status = Brocken::isolate_join($second);
say($left + $right);
say($first_status + $second_status);
Brocken::chan_close($results);
exit 0;
BROCKEN
        0,
        "56\n0\n"
    );
};

done_testing;
