use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# `@_` and the implicit `shift`/`pop` (spec 2.3). A sub or method written *without* a parameter list (`sub f { ... }`)
# is variadic: it accepts any number of arguments, which are boxed into one growable array bound to `@_`. `shift`/`pop`
# with no operand act on `@_`, and `push`/`unshift` grow it. A sub with a declared parameter list (`sub f() {}`,
# `sub f($x) {}`) keeps its fixed arity and does not expose `@_`, which `11190_arity.t` covers.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

sub answers( $source, $want, $label, %args ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [ @{ $args{targets} // [@native_targets] } ] );
}

sub compile_error {
    my ( $source, $pattern, $label ) = @_;
    my $ok = eval { Brocken->new->compile($source); 1 };
    ok( !$ok, $label );
    like( $@, $pattern, '... with the expected diagnostic' ) if !$ok;
}

subtest 'a variadic sub reads its arguments through @_' => sub {
    answers( 'sub first :returns(i64) { return $_[0]; } exit first(42, 7, 9);',                    42, 'the first argument' );
    answers( 'sub second :returns(i64) { return $_[1]; } exit second(1, 2, 3);',                   2,  'a middle argument' );
    answers( 'sub third :returns(i64) { return $_[2]; } exit third(10, 20, 30);',                  30, 'the third argument' );
    answers( 'sub tail :returns(i64) { return $_[2]; } exit tail(4, 5, 6);',                       6,  'the last of exactly three' );
};

subtest 'shift and pop default to @_' => sub {
    answers( 'sub f :returns(i64) { return shift; } exit f(11, 22);',                              11, 'a bare shift takes the first argument' );
    answers( 'sub f :returns(i64) { return pop; } exit f(11, 22);',                                22, 'a bare pop takes the last argument' );
    answers( 'sub f :returns(i64) { my i64 $a = shift; my i64 $b = shift; return $a * 10 + $b; } exit f(3, 4);',
        34, 'successive shifts walk the arguments in order' );
    answers( 'sub f :returns(i64) { my i64 $a = shift @_; return $a; } exit f(7, 8);',             7, 'an explicit `@_` operand is the same array' );
    answers( 'sub f :returns(i64) { my i64 $a = shift @_; my i64 $b = shift @_; return $a + $b; } exit f();',
        0, 'shifting an empty @_ answers 0' );
};

subtest 'push and unshift grow @_' => sub {
    answers( 'sub f :returns(i64) { push @_, 100; return $_[1]; } exit f(1);',                     100, 'push appends a boxed argument' );
    answers( 'sub f :returns(i64) { unshift @_, 9; return $_[0]; } exit f(1, 2);',                 9,   'unshift prepends' );
    answers( 'sub f :returns(i64) { my i64 $gone = shift; return $_[0]; } exit f(5, 6, 7);',       6,   'indexing after a shift sees the survivors' );
};

subtest 'arguments are boxed, so strings and floats survive' => sub {
    answers( <<'BROCKEN', 3, 'a string argument comes back through @_' );
sub first :returns(String) { return $_[0]; }
my i64 $r = 0;
if (first("hi", "there") eq "hi") { $r = $r + 1; }
if (first("hi", "there") ne "there") { $r = $r + 2; }
exit $r;
BROCKEN
    answers( <<'BROCKEN', 3, 'a float argument unboxes back to its value' );
sub pick :returns(f64) { return $_[1]; }
my i64 $r = 0;
if (pick(1.5, 2.25) == 2.25) { $r = $r + 1; }
if (pick(1.5, 2.25) != 1.5) { $r = $r + 2; }
exit $r;
BROCKEN
};

subtest 'a variadic method binds @_ the same way' => sub {
    answers( <<'BROCKEN', 6, 'a method without a parameter list is variadic' );
class Acc {
    method total :returns(i64) {
        my i64 $a = shift;
        my i64 $b = shift;
        my i64 $c = shift;
        return $a + $b + $c;
    }
}
my $o = Acc->new();
exit $o->total(1, 2, 3);
BROCKEN
    answers( <<'BROCKEN', 60, 'the method reads @_ by index' );
class Acc {
    method sum3 :returns(i64) {
        return $_[0] + $_[1] + $_[2];
    }
}
my $o = Acc->new();
exit $o->sum3(10, 20, 30);
BROCKEN
};

subtest 'a declared parameter list keeps its fixed arity' => sub {
    compile_error(
        'sub f($x) :returns(i64) { return $x; } sub m() :returns(i64) { return f(1, 2); } exit m();',
        qr/Too many arguments to 'f'/,
        'a parenthesised parameter list is not variadic'
    );
    answers( 'sub f() :returns(i64) { return 5; } exit f();', 5, 'an empty parameter list accepts no arguments' );
};

subtest '@_ outside a variadic sub is a clear compile error' => sub {
    compile_error( 'sub f() :returns(i64) { return $_[0]; } exit f();', qr/Unknown array variable '\@_/,
        'a fixed-arity sub has no @_ binding' );
    compile_error( 'my i64 $x = shift; exit $x;', qr/Unknown array variable '\@_/,
        'an implicit shift at top level has no @_ binding' );
};

done_testing;
