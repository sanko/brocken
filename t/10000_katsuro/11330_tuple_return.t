use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[];

# Typed tuple returns use hidden caller-stack result slots rather than a multi-register ABI. The IR function returns
# `void`; a call in list context loads the slots into a tag-7 list and lets the existing destructuring paths do the rest.
sub answers ( $source, $want, $label ) { Test2::Tools::Brocken::answers( $source, $want, $label ) }

subtest 'tuple returns unpack in list context' => sub {
    answers( <<'BROCKEN', 8, 'two integers' );
sub pair() :returns(i64, i64) {
    return (3, 5);
}
my (i64 $a, i64 $b) = pair();
exit $a + $b;
BROCKEN

    answers( <<'BROCKEN', 123, 'three values with an implicit tail return' );
sub triple(i64 $x) :returns(i64, i64, i64) {
    ($x, $x * 2, $x * 3);
}
my (i64 $a, i64 $b, i64 $c) = triple(1);
exit $a * 100 + $b * 10 + $c;
BROCKEN

    answers( <<'BROCKEN', 5, 'mixed integer and boolean results' );
sub mixed(i64 $x) :returns(i64, bool) {
    return ($x + 1, $x > 2);
}
my (i64 $a, bool $ok) = mixed(3);
exit $a + $ok;
BROCKEN

    answers( <<'BROCKEN', 10, 'a float and an integer result' );
sub frac() :returns(f64, i64) {
    return (2.5, 8);
}
my (f64 $f, i64 $n) = frac();
exit $f + $n;
BROCKEN

    answers( <<'BROCKEN', 5, 'boxed results' );
sub vals() :returns(Any, Any) {
    return (2, 3);
}
my (Any $a, Any $b) = vals();
exit $a + $b;
BROCKEN

    answers( <<'BROCKEN', 5, 'string results' );
sub words() :returns(String, String) {
    return ('ab', 'cde');
}
my (String $a, String $b) = words();
exit length($a) + length($b);
BROCKEN
};

subtest 'tuple result slots do not disturb parameters' => sub {
    answers( <<'BROCKEN', 5, 'default parameters still fill by user index' );
sub configure(i64 $x, i64 $y = 2) :returns(i64, i64) {
    return ($x + $y, $x * $y);
}
my (i64 $a, i64 $b) = configure(1);
exit $a + $b;
BROCKEN

    answers( <<'BROCKEN', 8, 'methods return tuples too' );
class Pair {
    method pair(i64 $x) :returns(i64, i64) {
        return ($x, $x + 2);
    }
}
my ptr $p = Pair->new();
my (i64 $a, i64 $b) = $p->pair(3);
exit $a + $b;
BROCKEN

    answers( <<'BROCKEN', 6, 'a tuple call can be a list operand' );
sub pair() :returns(i64, i64) {
    return (2, 4);
}
my i64 $sum = 0;
for my i64 $v (pair()) { $sum += $v; }
exit $sum;
BROCKEN

    answers( <<'BROCKEN', 8, 'want(TYPE) sees each tuple element type' );
sub pair() :returns(i64, bool) {
    if (want(i64) && !want(f64)) {
        return (7, 1);
    }
    return (0, 0);
}
my (i64 $a, bool $ok) = pair();
exit $a + $ok;
BROCKEN
};

subtest 'tuple return diagnostics' => sub {
    my $b = Brocken->new;

    eval { $b->compile('sub pair() :returns(i64, i64) { return (1, 2); } my i64 $x = pair();') };
    like( $@, qr/returns a tuple and must be used in list context/, 'scalar-context tuple call rejected' );

    eval { $b->compile('sub pair() :returns(i64, i64) { return (1, 2, 3); }') };
    like( $@, qr/must return exactly 2 values/, 'wrong return arity rejected' );

    eval { $b->compile('sub pair(i64 $x) :returns(i64, i64) { return (1, 2); } my (i64 $a, i64 $b) = pair(1, 2);') };
    like( $@, qr/Too many arguments to 'pair': 1 expected, got 2/, 'hidden result slots excluded from arity' );
};

done_testing;
