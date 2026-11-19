use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Named parameters (TODO 4): a leading `:` in a signature marks a parameter a call site may fill with a trailing
# fat-comma pair (`port => 9000`) instead of by position. Positional arguments still fill the leading slots in order,
# a named parameter may also be supplied positionally, and any parameter left unfilled takes its default. A named
# parameter must follow the positional ones, and the trailing hash-literal machinery a constructor already uses is
# reused, so a callee with no named parameters is unchanged. String snippets need rodata, which the Wasm backend does
# not emit yet, so the runnable cases are native-only.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

sub answers ( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] );
}

sub compile_error {
    my ( $source, $pattern, $label ) = @_;
    my $ok = eval { Brocken->new->compile($source); 1 };
    ok( !$ok, $label );
    like( $@, $pattern, '... with the expected diagnostic' ) if !$ok;
}

subtest 'a named parameter is filled by a fat-comma pair' => sub {
    answers( 'sub f(i64 $a, :i64 $b = 5) :returns(i64) { return $a * 10 + $b; } exit f(1, b => 2);', 12,
        'the pair lands in the named slot' );
    answers( 'sub f(i64 $a, :i64 $b = 5) :returns(i64) { return $a * 10 + $b; } exit f(1);', 15,
        'an omitted named parameter takes its default' );
    answers( 'sub f(i64 $a, :i64 $b = 5) :returns(i64) { return $a * 10 + $b; } exit f(1, 2);', 12,
        'a named parameter may also be supplied positionally' );
    answers( 'sub f(i64 $a, :i64 $b = 5, :i64 $c = 7) :returns(i64) { return $a * 100 + $b * 10 + $c; } exit f(1, c => 2);',
        152, 'a later named parameter can be filled while an earlier one defaults' );
};

subtest 'named pairs may appear in any order' => sub {
    answers( 'sub f(:i64 $x = 1, :i64 $y = 2) :returns(i64) { return $x * 10 + $y; } exit f(y => 7, x => 4);', 47,
        'the pairs bind by name, not by position' );
    answers( 'sub f(:i64 $x = 1, :i64 $y = 2, :i64 $z = 3) :returns(i64) { return $x * 100 + $y * 10 + $z; } exit f(z => 4, y => 5);',
        154, 'unfilled named parameters keep their defaults' );
};

subtest 'a default may reference an earlier parameter' => sub {
    answers( 'sub f(i64 $a, :i64 $b = $a + 1) :returns(i64) { return $a * 10 + $b; } exit f(3);', 34,
        'the default reads the earlier positional argument' );
    answers( 'sub f(i64 $a, :i64 $b = $a + 1) :returns(i64) { return $a * 10 + $b; } exit f(3, b => 9);', 39,
        'an explicit pair overrides the referencing default' );
};

subtest 'named parameters work on methods too' => sub {
    answers( <<'BROCKEN', 15, 'a method fills a named parameter from a pair' );
class P {
    method get(i64 $i, :i64 $j = 2) :returns(i64) { return $i + $j; }
}
sub m() :returns(i64) { my $p = P->new(); return $p->get(5, j => 10); }
exit m();
BROCKEN
    answers( <<'BROCKEN', 15, 'a method fills a named parameter positionally' );
class P {
    method get(i64 $i, :i64 $j = 2) :returns(i64) { return $i + $j; }
}
sub m() :returns(i64) { my $p = P->new(); return $p->get(5, 10); }
exit m();
BROCKEN
    answers( <<'BROCKEN', 7, 'a method named parameter defaults when omitted' );
class P {
    method get(i64 $i, :i64 $j = 2) :returns(i64) { return $i + $j; }
}
sub m() :returns(i64) { my $p = P->new(); return $p->get(5); }
exit m();
BROCKEN
};

subtest 'a string-typed named parameter' => sub {
    answers( <<'BROCKEN', 1, 'the pair supplies the string' );
sub greet(:String $who = "x") :returns(i64) { if ($who eq "y") { return 1; } return 0; }
exit greet(who => "y");
BROCKEN
    answers( <<'BROCKEN', 0, 'the default string is used when the pair is absent' );
sub greet(:String $who = "x") :returns(i64) { if ($who eq "y") { return 1; } return 0; }
exit greet();
BROCKEN
};

subtest 'a callee without named parameters keeps the trailing hash as one argument' => sub {
    answers( 'sub f(i64 $a) :returns(i64) { return $a; } exit f(9);', 9,
        'a plain fixed-arity call is unchanged' );
};

subtest 'errors: unknown and duplicate names' => sub {
    compile_error(
        'sub f(i64 $a, :i64 $b = 1) :returns(i64) { return $a; } sub m() :returns(i64) { return f(1, c => 2); } exit m();',
        qr/Unknown named parameter 'c' in a call to 'f'/,
        'a name the signature does not declare is rejected'
    );
    compile_error(
        'sub f(i64 $a, :i64 $b = 1) :returns(i64) { return $a; } sub m() :returns(i64) { return f(1, 2, b => 3); } exit m();',
        qr/Parameter 'b' is already set in a call to 'f'/,
        'naming a parameter already supplied positionally is rejected'
    );
};

subtest 'errors: missing and excess arguments' => sub {
    compile_error(
        'sub f(i64 $a, :i64 $b) :returns(i64) { return $a; } sub m() :returns(i64) { return f(1); } exit m();',
        qr/Missing required argument 2 of 'f'/,
        'a required named parameter must be supplied'
    );
    compile_error(
        'sub f(i64 $a, :i64 $b = 1) :returns(i64) { return $a; } sub m() :returns(i64) { return f(1, 2, 3); } exit m();',
        qr/Too many arguments to 'f': 2 expected, got 3/,
        'an excess positional argument is rejected'
    );
};

subtest 'errors: signature and call-site placement' => sub {
    compile_error(
        'sub f(:i64 $a, i64 $b) :returns(i64) { return $a; } exit 0;',
        qr/A positional parameter cannot follow a named one/,
        'a positional parameter after a named one is rejected'
    );
    compile_error(
        'my $c = sub (:i64 $x) :returns(i64) { return $x; }; exit 0;',
        qr/Named parameters are only supported in sub and method signatures/,
        'a named parameter in an anonymous sub is rejected'
    );
};

done_testing;
