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
    my $exe   = $brocken->tmpdir . '/isolate_api_' . $label . $brocken->ext;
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

subtest 'source isolate create and join run a worker with an argument' => sub {
    my $host = Brocken->new->platform;
    skip 'Isolate intrinsics only on native hosts', 4 unless $host->is_native;
    skip 'Isolate spawn segfaults on illumos',      4 if $host->is_solaris;

    run_source(
        'argument_round_trip',
        <<'BROCKEN',
use feature 'brocken_native_types';
sub worker(i64 $value) :returns(i64) {
    return $value + 1;
}
my i64 $iso = Brocken::isolate_create(worker, 41);
my i64 $ret = Brocken::isolate_join($iso);
say($ret);
exit 0;
BROCKEN
        0,
        "42\n"
    );
};

subtest 'source isolate intrinsics lower to the native IR operations' => sub {
    my $module = Brocken->new->compile(<<'BROCKEN');
use feature 'brocken_native_types';
sub worker(i64 $value) :returns(i64) {
    return $value;
}
my i64 $iso = Brocken::isolate_create('worker', 7);
my i64 $ret = Brocken::isolate_join($iso);
say($ret);
exit 0;
BROCKEN
    my $text = $module->as_string;
    like( $text, qr/isolate_create \@__isolate_0/, 'create names the synthesized static wrapper' );
    like( $text, qr/isolate_join/,                  'join lowers to isolate_join' );
    like( $text, qr/call i64 \@worker/,             'the wrapper calls the source worker' );
};

subtest 'frontend rejects unsupported isolate calls' => sub {
    expect_compile_error(
        'unknown worker',
        <<'BROCKEN',
my i64 $iso = Brocken::isolate_create(no_such_worker);
BROCKEN
        qr/Unknown isolate worker 'no_such_worker'/
    );
    expect_compile_error(
        'wrong arity',
        <<'BROCKEN',
use feature 'brocken_native_types';
sub worker(i64 $value) :returns(i64) { return $value; }
my i64 $iso = Brocken::isolate_create(worker);
BROCKEN
        qr/Isolate worker 'worker' expects 1 argument\(s\), got 0/
    );
    expect_compile_error(
        'too many arguments',
        <<'BROCKEN',
use feature 'brocken_native_types';
sub worker() :returns(i64) { return 1; }
my i64 $iso = Brocken::isolate_create(worker, 1, 2, 3, 4, 5, 6);
BROCKEN
        qr/expects a sub name and up to 5 arguments/
    );
    expect_compile_error(
        'non-integer return',
        <<'BROCKEN',
use feature 'brocken_native_types';
sub worker() :returns(f64) { return 1.5; }
my i64 $iso = Brocken::isolate_create(worker);
BROCKEN
        qr/must return an integer scalar compatible with i64/
    );
};

subtest 'Wasm rejects source isolate intrinsics' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    for my $code (
        'my i64 $iso = Brocken::isolate_create(worker, 1);',
        'my i64 $ret = Brocken::isolate_join(1);',
    ) {
        my $src = "use feature 'brocken_native_types'; sub worker(i64 \$value) :returns(i64) { return \$value; } $code exit 0;";
        my $err;
        eval { $brocken->compile($src); 1 } or $err = $@;
        like( $err, qr/Isolates are not supported on Wasm targets/, 'Wasm compile is rejected' );
    }
};

done_testing;
