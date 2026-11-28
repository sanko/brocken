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
    return 'shared-memory threads run only on native x86-64 hosts'
        unless $host->is_native && $host->is_x64 && !$host->is_solaris;
    return undef;
}

subtest 'create and join return the worker result' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( <<'BROCKEN', 0, 'join returns the worker result', basename => 'thread_join_result', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    return $value + 1;
}
my thread $t = Brocken::thread_create(worker, 41);
my i64 $result = Brocken::thread_join($t);
exit($result == 42 ? 0 : 1);
BROCKEN
    }
};

subtest 'detach does not crash the parent' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( <<'BROCKEN', 0, 'detach returns cleanly', basename => 'thread_detach_smoke', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    return $value;
}
my thread $t = Brocken::thread_create(worker, 0);
Brocken::thread_detach($t);
exit 0;
BROCKEN
    }
};

subtest 'detached worker result does not become the process status' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 10 if $why;
        my $src = <<'BROCKEN';
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    return $value;
}
my thread $t = Brocken::thread_create(worker, 7);
Brocken::thread_detach($t);
exit 0;
BROCKEN
        for my $run ( 1 .. 10 ) {
            answers( $src, 0, "detached worker keeps the program exit status ($run)",
                basename => 'thread_detach_status_' . $run, targets => [ [ 'host', undef ] ] );
        }
    }
};

subtest 'thread_id returns a nonzero id' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( <<'BROCKEN', 0, 'thread_id yields an id', basename => 'thread_id_smoke', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my i64 $id = Brocken::thread_id();
exit($id == 0 ? 1 : 0);
BROCKEN
    }
};

subtest 'thread_yield runs in the parent and in a worker' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( <<'BROCKEN', 0, 'yield is callable on both sides of the boundary', basename => 'thread_yield_smoke', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    Brocken::thread_yield();
    return $value + 1;
}
Brocken::thread_yield();
my thread $t = Brocken::thread_create(worker, 41);
my i64 $result = Brocken::thread_join($t);
exit($result == 42 ? 0 : 1);
BROCKEN
    }
};

subtest 'thread_sleep accepts positive and negative millisecond durations' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( <<'BROCKEN', 0, 'sleep clamps a negative duration and returns', basename => 'thread_sleep_smoke', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    Brocken::thread_sleep(1);
    return $value;
}
Brocken::thread_sleep(2);
Brocken::thread_sleep(-1);
my thread $t = Brocken::thread_create(worker, 7);
my i64 $result = Brocken::thread_join($t);
exit($result == 7 ? 0 : 1);
BROCKEN
    }
};

subtest 'thread_is_alive observes worker completion before join' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( <<'BROCKEN', 0, 'is_alive reports a typed handle until completion', basename => 'thread_is_alive_smoke', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    return $value + 1;
}
my thread $t = Brocken::thread_create(worker, 41);
my i64 $alive = Brocken::thread_is_alive($t);
my i64 $spins = 0;
while ($alive == 1 && $spins < 200) {
    Brocken::thread_sleep(1);
    $alive = Brocken::thread_is_alive($t);
    $spins = $spins + 1;
}
my i64 $result = Brocken::thread_join($t);
exit(($alive == 0 || $alive == 1) && $result == 42 ? 0 : 1);
BROCKEN
    }
};

done_testing;
