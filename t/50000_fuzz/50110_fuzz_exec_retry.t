use v5.42;
use Test2::V0;
use blib;
use Brocken::Fuzz;

# A freshly linked image occasionally misses its first launch deadline on a busy or slow host, while the same bytes run
# immediately on the next attempt. The fuzz runner must retry that timeout once instead of reporting a compiler failure.
subtest 'a first-launch timeout is retried once' => sub {
    my $fuzz  = Brocken::Fuzz->new;
    my $calls = 0;
    my $result = $fuzz->_system_retry(
        1,
        sub {
            $calls++;
            sleep 4 if $calls == 1;
            return 0;
        }
    );
    is $calls,           2,      'the command runs a second time';
    is $result->{status}, 0,     'the retry status is kept';
    ok !defined $result->{error}, 'the transient timeout is not reported';
};

# A real hang must still fail: one retry is a launch-anomaly allowance, not an unlimited wait.
subtest 'two timeouts still report failure' => sub {
    my $fuzz  = Brocken::Fuzz->new;
    my $calls = 0;
    my $result = $fuzz->_system_retry(
        1,
        sub {
            $calls++;
            sleep 4;
            return 0;
        }
    );
    is $calls, 2, 'exactly one retry';
    like $result->{error}, qr/fuzz_timeout/, 'the timeout survives the retry';
};

done_testing;
