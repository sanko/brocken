use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[answers executable_targets];
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub native_case { answers( $_[0], $_[1], $_[2], targets => [@native_targets] ) }
subtest 'const leaves no runtime declaration in the AST' => sub {
    my $program = Brocken->new->parse('const i64 $LIMIT = 2 + 3; exit $LIMIT;');
    is scalar( $program->statements->@* ), 1, 'only the exit statement remains';
    like ref( $program->statements->[0] ), qr/Stmt::Exit/, 'the remaining statement is the exit';
};
subtest 'const initializers fold before lowering' => sub {
    native_case( 'const i64 $LIMIT = 2 + 3 * 4; exit $LIMIT;',                14, 'arithmetic folds to a literal' );
    native_case( 'const i64 $A = 6; const i64 $B = $A * 2 + 1; exit $B;',     13, 'earlier constants fold into later ones' );
    native_case( 'const String $TEXT = "hi " . "there"; exit length($TEXT);', 8,  'string concatenation folds to rodata' );
    native_case( 'const f64 $PI = 3.5; exit $PI * 2;',                        7,  'typed float constants lower through lower_const' );
};
subtest 'const values work wherever an expression does' => sub {
    native_case( 'const i64 $N = 7; sub twice() :returns(i64) { return $N * 2; } exit twice();', 14, 'a sub reads a constant' );
    native_case( 'const i64 $N = 3; my $f = sub { return $N + 1; }; exit $f();',                 4,  'a closure reads a constant' );
};
subtest 'non-constant initializers are rejected' => sub {
    my $err = dies { Brocken->new->compile('my i64 $runtime = 1; const i64 $X = $runtime;') };
    like( $err, qr/must be a compile-time constant/, 'a variable initializer is rejected' );
    $err = dies { Brocken->new->compile('const i64 $X = length("abc");') };
    like( $err, qr/must be a compile-time constant/, 'a call initializer is rejected' );
};
subtest 'const declarations are strict about their shape' => sub {
    my $err = dies { Brocken->new->compile('const $X = 1;') };
    like( $err, qr/requires an explicit type/, 'the type is mandatory' );
    $err = dies { Brocken->new->compile('const i64 $X = 1 if true;') };
    like( $err, qr/Statement modifiers are not supported on const/, 'postfix modifiers are rejected' );
};
subtest 'writes to constants are rejected' => sub {
    my $err = dies { Brocken->new->compile('const i64 $X = 1; $X = 2;') };
    like( $err, qr/Cannot modify compile-time constant '\$X' with =/, 'plain assignment is rejected' );
    $err = dies { Brocken->new->compile('const i64 $X = 1; $X++;') };
    like( $err, qr/Cannot modify compile-time constant '\$X' with \+\+/, 'increment is rejected' );
};
done_testing;
