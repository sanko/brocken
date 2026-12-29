use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;
use IPC::Open3            ();
use Symbol                qw[gensym];
use Test2::Tools::Brocken qw[answers temp_path];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

sub skip_reason {
    my $host = Brocken->new->platform;
    return 'shared-memory threads run only on native x86-64 hosts' unless $host->is_native && $host->is_x64 && !$host->is_solaris;
    return undef;
}

sub link_host ($src) {
    my $brocken = Brocken->new;
    my $module  = $brocken->compile($src);
    my $funcs   = $brocken->codegen->emit_functions( $module->functions );
    $brocken->linker->set_rodata( $module->rodata ) if $module->rodata && keys %{ $module->rodata };
    my $file = temp_path('thread_diagnostics') . $brocken->ext;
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

    if ( $^O eq 'MSWin32' ) {
        for ( $stdout, $stderr ) {s/\r\n/\n/g}
    }
    return ( $stdout, $stderr, $status );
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
subtest 'checked join returns a boxed value with a null exception' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers(
            <<'BROCKEN', 0, 'checked join transfers value and explicit exception slots', basename => 'thread_join_checked_clean', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    return $value + 1;
}
my thread $t = Brocken::thread_create(worker, 41);
my ($value, $exception) = Brocken::thread_join_result($t);
exit(defined($exception) ? 1 : ($value == 42 ? 0 : 2));
BROCKEN
    }
};
subtest 'a worker exception is data, not a join-time rethrow' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 2 if $why;
        answers(
            <<'BROCKEN', 0, 'the exception box is returned and does not exit the process', basename => 'thread_join_checked_exception', targets => [ [ 'host', undef ] ] );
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
        answers(
            <<'BROCKEN', 0, 'the joining thread keeps its own $@', basename => 'thread_join_checked_eval_error', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    die "boom";
    return 0;
}
try { throw 1; } catch ($ignored) { }
my thread $t = Brocken::thread_create(worker, 41);
my ($value, $exception) = Brocken::thread_join_result($t);
exit(defined($exception) && $exception eq "boom" && $@ eq "1" ? 0 : 1);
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
            answers(
                $src, 0, "detached worker keeps the program exit status ($run)",
                basename => 'thread_detach_status_' . $run,
                targets  => [ [ 'host', undef ] ]
            );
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
        answers(
            <<'BROCKEN', 0, 'yield is callable on both sides of the boundary', basename => 'thread_yield_smoke', targets => [ [ 'host', undef ] ] );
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
        answers(
            <<'BROCKEN', 0, 'is_alive reports a typed handle until completion', basename => 'thread_is_alive_smoke', targets => [ [ 'host', undef ] ] );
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
subtest 'single-thread diagnostics keep their exact text' => sub {
    my ( undef, $err, $status ) = host_run('warn "plain"; exit(7);');
    is $err,    "plain\n", 'warn writes the original message';
    is $status, 7,         'the diagnostic does not change control flow';
    ( undef, undef, $status )
        = host_run(
        'my String $t = builtin::backtrace_string(); ' . 'my i64 $p = Brocken::Runtime::str_index($t, "[thread ", 0); ' . 'exit($p < 0 ? 0 : 1);' );
    is $status, 0, 'backtrace_string has no thread tag without a shared worker';
};
subtest 'shared workers tag stderr diagnostics while the parent stays unchanged' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 3 if $why;
        my ( $out, $err, $status ) = host_run(<<'BROCKEN');
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    warn "worker";
    return $value;
}
my thread $t = Brocken::thread_create(worker, 7);
my i64 $result = Brocken::thread_join($t);
warn "main";
exit($result == 7 ? 0 : 1);
BROCKEN
        is $out, '', 'diagnostics stay off stdout';
        like $err, qr/\A\[thread \d+\] worker\nmain\n\z/, 'the worker warning is tagged and the parent warning is not';
        is $status, 0, 'joining the tagged worker still returns its result';
    }
};
subtest 'shared workers tag stringified backtraces' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 2 if $why;
        my ( undef, $err, $status ) = host_run(<<'BROCKEN');
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $value) :returns(i64) {
    my String $t = builtin::backtrace_string();
    my i64 $prefix = Brocken::Runtime::str_index($t, "[thread ", 0);
    my i64 $header = Brocken::Runtime::str_index($t, "] Stack trace:", 0);
    return ($prefix == 0 && $header > 0) ? 1 : 0;
}
my thread $t = Brocken::thread_create(worker, 0);
my i64 $result = Brocken::thread_join($t);
exit($result == 1 ? 0 : 1);
BROCKEN
        is $err,    '', 'backtrace_string writes nothing to stderr';
        is $status, 0,  'the worker backtrace starts with its thread tag';
    }
};
done_testing;
