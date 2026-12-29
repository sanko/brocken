use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[answers executable_targets];
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub native_case { answers( $_[0], $_[1], $_[2], targets => [@native_targets] ) }
subtest 'double-quoted strings parse to a left-associative concat chain' => sub {
    my $init = Brocken->new->parse('my String $s = "a$n!";')->statements->[0]->init;
    isa_ok( $init, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->op, '.', 'the outer node concatenates the trailing literal' );
    isa_ok( $init->lhs, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    isa_ok( $init->rhs, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $init->rhs->value, '!', 'the trailing literal is a string constant' );
    is( $init->lhs->op,    '.', 'the left side concatenates the leading literal with the variable' );
    isa_ok( $init->lhs->lhs, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $init->lhs->lhs->value, 'a', 'the leading literal is a string constant' );
    isa_ok( $init->lhs->rhs, ['Brocken::Katsuro::AST::Expr::Var'] );
    is( $init->lhs->rhs->name, 'n', 'the interpolated name is an ordinary variable node' );
};
subtest 'strings without variables stay one constant' => sub {
    my $init = Brocken->new->parse('my String $s = "plain\ntext";')->statements->[0]->init;
    isa_ok( $init, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $init->value, "plain\ntext", 'escapes are still decoded by the lexer' );
};
subtest 'simple and braced names interpolate at runtime' => sub {
    native_case( 'my i64 $n = 42; my String $s = "v${n}!"; exit length($s);',           4, '${name} interpolates' );
    native_case( 'my String $who = "Ada"; my String $s = "hi $who!"; exit length($s);', 7, '$name interpolates' );
    native_case( 'my String $x = "x"; my String $s = "$x-$x"; exit length($s);',        3, 'several variables build one string' );
    native_case( 'my i64 $n = 123; exit length(qq{id=$n});',                            6, 'qq interpolates too' );
};
subtest 'constants and escaped dollars behave like literals' => sub {
    native_case( 'const i64 $N = 12; exit length("[$N]");', 4, 'a const interpolates as a literal' );
    native_case( 'my i64 $n = 5; exit length("\$n");',      2, '\$ suppresses interpolation' );
    native_case( 'my i64 $n = 5; exit length(q{$n});',      2, 'q never interpolates' );
};
subtest 'special names still go through the registry' => sub {
    my $err = dies { Brocken->new->compile('my String $s = "status=$?";') };
    like( $err, qr/reserved but not implemented/, 'an unsupported special in a string reports its registry status' );
};
done_testing;
