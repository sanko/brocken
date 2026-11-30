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
    return 'shared-memory threads run only on native x86-64 hosts' unless $host->is_native && $host->is_x64 && !$host->is_solaris;
    return undef;
}
subtest 'a worker die reaches the joiner as an exception box' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers(
            <<'BROCKEN', 0, 'the parent returns normally with the worker message in the exception slot', basename => 'thread_containment_die_box', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    die "boom";
    return 0;
}
my thread $t = Brocken::thread_create(worker, 41);
my ($value, $exception) = Brocken::thread_join_result($t);
exit($value == 0 && defined($exception) && $exception eq "boom" ? 0 : 1);
BROCKEN
    }
};
subtest 'a worker integer throw keeps its boxed payload' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers(
            <<'BROCKEN', 0, 'the exception box unboxes to the thrown integer', basename => 'thread_containment_integer_box', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    throw 99;
    return 0;
}
my thread $t = Brocken::thread_create(worker, 41);
my ($value, $exception) = Brocken::thread_join_result($t);
exit($value == 0 && defined($exception) && ($exception + 0) == 99 ? 0 : 1);
BROCKEN
    }
};
subtest 'a worker exception does not enter a parent catch' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers(
            <<'BROCKEN', 0, 'the joining try block completes without unwinding', basename => 'thread_containment_parent_catch', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    die "boom";
    return 0;
}
my i64 $observer = 0;
try {
    my thread $t = Brocken::thread_create(worker, 41);
    my ($value, $exception) = Brocken::thread_join_result($t);
    if (defined($exception) && $exception eq "boom") { $observer = 1; }
} catch ($e) {
    $observer = 9;
}
exit($observer == 1 ? 0 : 1);
BROCKEN
    }
};
subtest 'scalar join drops an unconsumed worker exception without rethrowing' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers(
            <<'BROCKEN', 0, 'the raw join result and the parent $@ are unchanged', basename => 'thread_containment_scalar_join', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    die "boom";
    return 0;
}
try { throw 1; } catch ($ignored) { }
my thread $t = Brocken::thread_create(worker, 41);
my i64 $result = Brocken::thread_join($t);
exit($result == 0 && $@ eq "1" ? 0 : 1);
BROCKEN
    }
};
subtest 'worker finally cleanup runs before the exception is published' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers(
            <<'BROCKEN', 0, 'the shared cleanup marker is visible after the checked join', basename => 'thread_containment_finally', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(shared $marker) :returns(i64) {
    try {
        Brocken::atomic_store_i64($marker, 7, 'seq_cst');
        die "boom";
    } finally {
        Brocken::atomic_store_i64($marker, 11, 'seq_cst');
    }
    return 0;
}
my shared $marker = Brocken::Runtime::ffi_malloc(16);
Brocken::atomic_store_i64($marker, 0, 'seq_cst');
my thread $t = Brocken::thread_create(worker, $marker);
my ($value, $exception) = Brocken::thread_join_result($t);
my i64 $cleanup = Brocken::atomic_load_i64($marker, 'acquire');
exit(($cleanup == 11 && $value == 0 && defined($exception) && $exception eq "boom") ? 0 : 1);
BROCKEN
    }
};
done_testing;
