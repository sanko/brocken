use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[answers executable_targets];

# Perl binds a declared name in the enclosing block even when a postfix modifier guards its initializer. Wrapping the
# declaration in a nested `if` would hide the name and leave a skipped native slot uninitialized, so the parser keeps
# the declaration at statement level and the lowerer branches around only the initializer. Every case here runs the
# full compile/link/execute path, with native targets only because the top-level `exit` is the native entry contract.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub native_case { answers( $_[0], $_[1], $_[2], targets => [@native_targets] ) }

subtest 'scalar declaration with if' => sub {
    native_case( 'my i64 $x = 5 if true; exit $x;',  5, 'initializer runs when true' );
    native_case( 'my i64 $x = 5 if false; exit $x;', 0, 'skipped initializer leaves a deterministic zero' );
    native_case( 'my i64 $x if false; exit $x;',     0, 'a declaration with no initializer still binds the name' );
};

subtest 'scalar declaration with unless' => sub {
    native_case( 'my i64 $x = 5 unless false; exit $x;', 5, 'unless runs when false' );
    native_case( 'my i64 $x = 5 unless true; exit $x;',  0, 'unless skips when true' );
};

subtest 'state declaration with a modifier' => sub {
    native_case(
        'sub f(i64 $on) :returns(i64) { state i64 $n = 5 if $on > 0; return $n; } exit f(0);',
        0,
        'a skipped state initializer reads as the zeroed persistent slot'
    );
    native_case(
        'sub f(i64 $on) :returns(i64) { state i64 $n = 5 if $on > 0; return $n; } exit f(1) * 10 + f(0);',
        55,
        'an initialized state slot keeps its value on a later skipped execution'
    );
};

subtest 'list declaration with a modifier' => sub {
    native_case( 'my ($x, $y) = (4, 5) if true; exit $x * 10 + $y;',  45, 'both targets receive their values' );
    native_case( 'my ($x, $y) = (4, 5) if false; exit $x * 10 + $y;', 0,  'both targets remain bound and zeroed' );
};

subtest 'array declaration with a modifier' => sub {
    native_case( 'my [i64; 3] @a if false; @a[1] = 7; exit @a[1];', 7, 'the array exists on the skipped path' );
    native_case( 'my [i64; 3] @a if true; @a[2] = 9; exit @a[2];',  9, 'the taken path allocates normally' );
};

subtest 'hash declaration with a modifier' => sub {
    native_case( 'my %h if false; %h{"a"} = 7; exit %h{"a"};', 7, 'the empty table exists on the skipped path' );
};

subtest 'the declaration remains a statement, not a nested if' => sub {
    my $prog = Brocken->new->parse('my i64 $x = 1 if false; exit $x;');
    isa_ok( $prog->statements->[0], ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    my $decl = $prog->statements->[0];
    ok( $decl->postfix, 'the modifier is recorded on the declaration' );
    is( $decl->postfix->{unless}, !!0, 'if is not inverted' );
    isa_ok( $decl->postfix->{cond}, ['Brocken::Katsuro::AST::Expr::Const'] );

    my $list = Brocken->new->parse('my ($x, $y) = (1, 2) unless false;')->statements->[0];
    isa_ok( $list, ['Brocken::Katsuro::AST::Stmt::ListVarDecl'] );
    is( $list->postfix->{unless}, !!1, 'unless is recorded for the lowerer to invert' );

    my $array = Brocken->new->parse('my [i64; 2] @a if true;')->statements->[0];
    isa_ok( $array, ['Brocken::Katsuro::AST::Stmt::ArrayDecl'] );
    ok( $array->postfix, 'array declarations carry the modifier too' );
};

done_testing;
