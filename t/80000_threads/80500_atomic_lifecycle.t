use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;
use Test2::Tools::Brocken qw[answers];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

sub skip_reason {
    my $host = Brocken->new->platform;
    return 'shared-memory atomics run only on native x86-64 hosts' unless $host->is_native && $host->is_x64 && !$host->is_solaris;
    return undef;
}
subtest 'main-thread store, load, exchange, cmpxchg, fetch_add and fence' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( <<'BROCKEN', 0, 'all six atomics agree on one shared cell', basename => 'atomic_main_lifecycle', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my shared $cell = Brocken::Runtime::ffi_malloc(16);
Brocken::atomic_store_i64($cell, 2, 'release');
my i64 $exchanged = Brocken::atomic_exchange_i64($cell, 9, 'acq_rel');
my i64 $cas1 = Brocken::atomic_cmpxchg_i64($cell, 9, 11, 'seq_cst');
my i64 $cas2 = Brocken::atomic_cmpxchg_i64($cell, 9, 13, 'relaxed');
my i64 $added = Brocken::atomic_fetch_add_i64($cell, 1, 'acq_rel');
Brocken::atomic_fence('seq_cst');
my i64 $final = Brocken::atomic_load_i64($cell, 'acquire');
exit( ( $exchanged == 2 && $cas1 == 9 && $cas2 == 11 && $added == 11 && $final == 12 ) ? 0 : 1 );
BROCKEN
    }
};
subtest 'ptr_add offsets remain typed shared cells' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers(
            <<'BROCKEN', 0, 'a shared cell at an offset serializes correctly', basename => 'atomic_offset_lifecycle', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my shared $base = Brocken::Runtime::ffi_malloc(32);
my shared $cell = Brocken::ptr_add($base, 8);
Brocken::atomic_store_i64($cell, 4, 'seq_cst');
my i64 $v = Brocken::atomic_fetch_add_i64($cell, 3, 'relaxed');
my shared $back = Brocken::ptr_sub(Brocken::ptr_add($cell, 8), 8);
my i64 $loaded = Brocken::atomic_load_i64($back, 'acquire');
exit( ( $v == 4 && $loaded == 7 ) ? 0 : 1 );
BROCKEN
    }
};
subtest 'workers share one atomic counter through read-modify-write' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers(
            <<'BROCKEN', 0, 'two workers increment the same shared counter', basename => 'atomic_thread_fetch_add', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(shared $counter) :returns(i64) {
    my i64 $old = Brocken::atomic_fetch_add_i64($counter, 1, 'acq_rel');
    Brocken::atomic_fence('seq_cst');
    return $old;
}
my shared $counter = Brocken::Runtime::ffi_malloc(16);
Brocken::atomic_store_i64($counter, 0, 'seq_cst');
my thread $t1 = Brocken::thread_create(worker, $counter);
my thread $t2 = Brocken::thread_create(worker, $counter);
my i64 $a = Brocken::thread_join($t1);
my i64 $b = Brocken::thread_join($t2);
my i64 $final = Brocken::atomic_load_i64($counter, 'acquire');
exit( ( $a + $b == 1 && $final == 2 ) ? 0 : 1 );
BROCKEN
    }
};
subtest 'workers observe stored values and publish their own' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers(
            <<'BROCKEN', 0, 'worker load and worker store stay ordered', basename => 'atomic_thread_store_load', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(shared $cell) :returns(i64) {
    my i64 $seen = Brocken::atomic_load_i64($cell, 'acquire');
    Brocken::atomic_store_i64($cell, $seen + 1, 'release');
    return $seen;
}
my shared $cell = Brocken::Runtime::ffi_malloc(16);
Brocken::atomic_store_i64($cell, 9, 'seq_cst');
my thread $t = Brocken::thread_create(worker, $cell);
my i64 $seen = Brocken::thread_join($t);
my i64 $final = Brocken::atomic_load_i64($cell, 'seq_cst');
exit( ( $seen == 9 && $final == 10 ) ? 0 : 1 );
BROCKEN
    }
};
subtest 'inline worker bodies capture a typed shared handle explicitly' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( <<'BROCKEN', 0, 'an inline worker captures one shared cell', basename => 'atomic_inline_capture', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my shared $counter = Brocken::Runtime::ffi_malloc(16);
Brocken::atomic_store_i64($counter, 0, 'seq_cst');
my thread $t = Brocken::thread_create(sub {
    my i64 $old = Brocken::atomic_fetch_add_i64($counter, 1, 'acq_rel');
    return $old;
}, $counter);
my i64 $old = Brocken::thread_join($t);
my i64 $final = Brocken::atomic_load_i64($counter, 'acquire');
exit( ( $old == 0 && $final == 1 ) ? 0 : 1 );
BROCKEN
    }
};
done_testing;
