use v5.42;
use warnings;
use Test2::V0;
use Brocken::Examples qw[example_names run_example];
for my $name ( example_names() ) {
    subtest $name => sub {
        my $result = run_example($name);
        is $result->{signal}, 0,                          "$name was not killed by a signal";
        is $result->{exit},   $result->{expected_exit},   "$name exits with the expected status";
        is $result->{stdout}, $result->{expected_stdout}, "$name prints the expected output";
    };
}
done_testing;
