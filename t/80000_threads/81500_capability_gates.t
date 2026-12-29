use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;
use Test2::Tools::Brocken qw[temp_path run_exec];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

sub run_capability_denial ( $name, $capabilities, $src ) {
    my $brocken = Brocken->new( capabilities => $capabilities );
    my $module  = eval { $brocken->compile($src) };
    ok( $module, "$name compiles with the partial capability grant" ) or diag($@);
    return unless $module;
    my $funcs = $brocken->codegen->emit_functions( $module->functions );
    my $exe   = temp_path($name) . $brocken->ext;
    $brocken->linker->write_executable( $exe, $funcs, $brocken->platform );
    run_exec( $exe, expected_exit => 3, name => "$name sets err_code=3" );
    return;
}
subtest 'shared capability bits and normalization' => sub {
    is( $Brocken::CAP_SHARED_THREADS,                                   32,  'shared-domain enable bit is unchanged' );
    is( $Brocken::CAP_THREAD_CREATE,                                    64,  'thread creation has its own bit' );
    is( $Brocken::CAP_SHARED_MEMORY,                                    128, 'shared memory has its own bit' );
    is( $Brocken::CAP_SHARED_CAPABILITIES,                              224, 'the shared mask covers all three bits' );
    is( Brocken::_normalize_capabilities($Brocken::CAP_SHARED_THREADS), 224, 'the legacy enable bit expands to all shared gates' );
    is( Brocken::_normalize_capabilities( $Brocken::CAP_SHARED_THREADS | $Brocken::CAP_THREAD_CREATE ),
        96, 'an explicit thread-only grant is preserved' );
    is( Brocken::_normalize_capabilities( $Brocken::CAP_SHARED_THREADS | $Brocken::CAP_SHARED_MEMORY ),
        160, 'an explicit shared-memory-only grant is preserved' );
    is( Brocken::_normalize_capabilities( ~$Brocken::CAP_SHARED_THREADS ) & $Brocken::CAP_SHARED_CAPABILITIES,
        0, 'omitting the legacy bit denies every shared gate' );
};
subtest 'thread and shared operations use distinct capability masks' => sub {
    my $text = Brocken->new->compile(<<'BROCKEN')->as_string;
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $v) :returns(i64) { return $v; }
my mutex $mu = Brocken::mutex_create();
my shared $cell = Brocken::ptr_add(Brocken::heap_base(), 16);
Brocken::atomic_store_i64($cell, 1, 'seq_cst');
my thread $t = Brocken::thread_create(worker, 1);
exit 0;
BROCKEN
    my $thread_checks = () = $text =~ /and i64 \%\d+, 64/g;
    my $shared_checks = () = $text =~ /and i64 \%\d+, 128/g;
    cmp_ok( $thread_checks, '>=', 1, 'thread_create checks CAP_THREAD_CREATE' );
    cmp_ok( $shared_checks, '>=', 1, 'mutex and atomics check CAP_SHARED_MEMORY' );
};
subtest 'isolate workers clear every shared capability bit' => sub {
    my $caps = $Brocken::CAP_SHARED_THREADS | $Brocken::CAP_FFI;
    my $text = Brocken->new( capabilities => $caps )->compile(<<'BROCKEN')->as_string;
use feature 'brocken_native_types';
sub worker(i64 $v) :returns(i64) { return $v; }
my i64 $iso = Brocken::isolate_create(worker, 1);
exit 0;
BROCKEN
    my ($body) = $text =~ /define[^\n]*\@__isolate_0[^\n]*\{(.*?)\n\}/s;
    ok( defined $body, 'isolate wrapper body is present' );
    like( $body, qr/store i64 16,/, 'only the nonshared FFI bit reaches the isolate' )  if defined $body;
    unlike( $body, qr/store i64 208,/, 'the shared bits are removed from the isolate' ) if defined $body;
};
subtest 'a shared-memory grant without CAP_THREAD_CREATE cannot create threads' => sub {
    my $host = Brocken->new->platform;
SKIP: {
        skip 'runtime capability check needs a native x86-64 host', 2 unless $host->is_native && $host->is_x64 && !$host->is_solaris;
        run_capability_denial( 'thread_without_create_cap', $Brocken::CAP_SHARED_THREADS | $Brocken::CAP_SHARED_MEMORY, <<'BROCKEN' );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $v) :returns(i64) { return $v + 1; }
sub attempt() :returns(ptr) {
    my thread $t = Brocken::thread_create(worker, 41);
    return $t;
}
my ptr $t = attempt();
my ptr $hb = Brocken::heap_base();
my i64 $err = Brocken::load_i64(Brocken::ptr_add($hb, 72));
exit($err);
BROCKEN
    }
};
subtest 'a thread-creation grant without CAP_SHARED_MEMORY cannot touch shared memory' => sub {
    my $host = Brocken->new->platform;
SKIP: {
        skip 'runtime capability check needs a native x86-64 host', 2 unless $host->is_native && $host->is_x64 && !$host->is_solaris;
        run_capability_denial( 'atomic_without_shared_cap', $Brocken::CAP_SHARED_THREADS | $Brocken::CAP_THREAD_CREATE, <<'BROCKEN' );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub attempt(shared $cell) { Brocken::atomic_store_i64($cell, 1, 'seq_cst'); }
my shared $cell = Brocken::heap_base();
attempt($cell);
my ptr $hb = Brocken::heap_base();
my i64 $err = Brocken::load_i64(Brocken::ptr_add($hb, 72));
exit($err);
BROCKEN
    }
};
done_testing;
