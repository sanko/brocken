#!/usr/bin/env perl
use v5.42;
use warnings;
use feature qw[class];
no warnings qw[experimental::class];
use Getopt::Long   qw[GetOptions];
use Cwd            qw[abs_path];
use File::Basename qw[dirname];
use lib dirname( abs_path($0) ) . '/../lib';
use Brocken::Fuzz ();
$|++;
my $time_limit = 300;
my $seed;
my $max_ops  = 20;
my $max_vars = 5;
my $count;
my $case_id;
my $minimize_id;
my $max_tests = 500;
my $max_rounds = 20;
my $profile = 'general';
my $help;
GetOptions(
    'time-limit|t=i' => \$time_limit,
    'seed|s=i'       => \$seed,
    'max-ops|o=i'    => \$max_ops,
    'max-vars|v=i'   => \$max_vars,
    'count|c=i'      => \$count,
    'profile|p=s'    => \$profile,
    'id|i=s'         => \$case_id,
    'minimize|m=s'   => \$minimize_id,
    'max-tests=i'    => \$max_tests,
    'max-rounds=i'   => \$max_rounds,
    'help|h'         => \$help
    ) or
    die("Usage: $0 [options]\n");

if ($help) {
    print <<"USAGE";
Usage: $0 [options]

Run the Brocken fuzzer to find compiler bugs.

Options:
  -t, --time-limit SECS   Run for at most SECS seconds (default: 300)
  -s, --seed N            Use specific random seed (default: random)
  -o, --max-ops N         Maximum operations per program (default: 20)
  -v, --max-vars N        Maximum variables per program (default: 5)
  -c, --count N           Run exactly N iterations (instead of time-limited)
  -p, --profile NAME      Program profile: general, eh, or wide (default: general)
  -i, --id HEXID          Replay a specific fuzz case by its hex case_id
  -m, --minimize HEXID    Reduce a failing case by its hex case_id
      --max-tests N       Cap minimizer compile/run attempts (default: 500)
      --max-rounds N      Cap minimizer reduction passes (default: 20)
  -h, --help              Show this help
USAGE
    exit(0);
}

# Minimization mode. --id and --minimize are intentionally exclusive: one replays a case, the other rewrites it.
if ( defined $minimize_id ) {
    die "--id and --minimize are mutually exclusive\n" if defined $case_id;
    my $result = Brocken::Fuzz::minimize_case_id(
        $minimize_id,
        max_tests  => $max_tests,
        max_rounds => $max_rounds,
    );
    my $baseline = $result->{baseline};
    if ( $baseline->{status} eq 'pass' ) {
        print "Case $minimize_id: PASS\n";
        exit(0);
    }
    print "Case $minimize_id: FAIL ($baseline->{reason})\n";
    print "Signature: $result->{signature}\n";
    print "Reduced in $result->{tests} tests / $result->{rounds} rounds\n";
    print "Minimized source:\n$result->{source}\n";
    exit(1);
}

# Single-case replay mode
if ( defined $case_id ) {
    my $result = Brocken::Fuzz::run_case_id($case_id);
    if ( $result->{status} eq 'pass' ) {
        print "Case $case_id: PASS\n";
        exit(0);
    }
    else {
        print "Case $case_id: FAIL ($result->{reason})\n";
        print "Source:\n$result->{source}\n";
        exit(1);
    }
}
# --count is a survey: collect the full pass/fail breakdown. Only the time-limited loop stops on the first failure.
my $fuzz = Brocken::Fuzz->new(
    defined $seed ? ( seed => $seed ) : (),
    profile      => $profile,
    bail_on_fail => !defined $count,
);
if ( defined $count ) {
    my $results = $fuzz->fuzz( $count, $max_ops, $max_vars );
    my $pass    = grep { $_->{status} eq 'pass' } $results->@*;
    my $fail    = grep { $_->{status} ne 'pass' } $results->@*;
    print "Results: $pass pass, $fail fail\n";
    exit( $fail ? 1 : 0 );
}
else {
    eval { $fuzz->fuzz_until_time( $time_limit, $max_ops, $max_vars ); };
    if ( my $err = $@ ) {
        print STDERR "\nFuzzer aborted on failure:\n$err";
        exit(1);
    }
    exit(0);
}
