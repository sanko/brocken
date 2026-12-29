use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Katsuro::AST;
use Test2::Tools::Brocken qw[executable_targets];
my @targets        = executable_targets();
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } @targets;

sub answers ( $source, $want, $label, %opts ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, %opts, targets => [@native_targets] );
}

sub decls (@source_lines) {
    my $src = join "\n", @source_lines;
    return Brocken->new->parse($src)->statements;
}
subtest 'brackets after a known sub build an arrayref call, not a subscript' => sub {
    my $stmts = decls( 'sub Mutex($type) { return $type->[0]; }', 'sub i64() { return 1; }', 'exit Mutex[i64];' );
    my $exit  = $stmts->[-1];
    isa_ok( $exit, ['Brocken::Katsuro::AST::Stmt::Exit'] );
    my $call = $exit->code;
    isa_ok( $call, ['Brocken::Katsuro::AST::Expr::Call'] );
    is( $call->func_name, 'Mutex', 'the callee is the capitalized sub' );
    is( $call->args->@*,  1,       'there is exactly one argument' );
    my $arg = $call->args->[0];
    isa_ok( $arg,          ['Brocken::Katsuro::AST::Expr::Ref'] );
    isa_ok( $arg->operand, ['Brocken::Katsuro::AST::Expr::List'] );
    is( $arg->operand->elements->@*, 1, 'the arrayref has one element' );
    my $element = $arg->operand->elements->[0];
    isa_ok( $element, ['Brocken::Katsuro::AST::Expr::Call'] );
    is( $element->func_name, 'i64', 'a type keyword sub is called in the arrayref' );
    is( $element->args->@*,  0,     'i64 is a zero-argument call' );
};
subtest 'nested bracket calls keep their Perl arrayref shape' => sub {
    my $stmts = decls(
        'sub RwLock($type) { return $type->[0]; }',
        'sub Array($type) { return $type->[0]; }',
        'sub i64() { return 1; }',
        'exit RwLock[Array[i64]];'
    );
    my $outer = $stmts->[-1]->code;
    is( $outer->func_name, 'RwLock', 'outer call is RwLock' );
    my $outer_arg = $outer->args->[0];
    isa_ok( $outer_arg, ['Brocken::Katsuro::AST::Expr::Ref'] );
    my $inner = $outer_arg->operand->elements->[0];
    isa_ok( $inner, ['Brocken::Katsuro::AST::Expr::Call'] );
    is( $inner->func_name, 'Array', 'inner call is Array' );
    my $inner_arg = $inner->args->[0];
    isa_ok( $inner_arg, ['Brocken::Katsuro::AST::Expr::Ref'] );
    isa_ok( $inner_arg->operand->elements->[0], ['Brocken::Katsuro::AST::Expr::Call'], 'i64 is called inside Array' );
};
subtest 'ordinary subscripts and postderefs stay subscripts' => sub {
    my $array = decls( 'my [i64; 2] @a;', 'exit @a[1];' );
    isa_ok( $array->[-1]->code, ['Brocken::Katsuro::AST::Expr::ArrayIndex'], '@a[1] is still an index' );
    my $deref = decls( 'my [i64; 2] @a;', 'my ptr $r = \@a;', 'exit $r->[1];' );
    isa_ok( $deref->[-1]->code, ['Brocken::Katsuro::AST::Expr::PostDeref'], '$r->[1] is still a postderef' );
    my $slice = decls( 'my [i64; 2] @a;', 'my ptr $r = \@a;', 'exit $r->@[0,1];' );
    isa_ok( $slice->[-1]->code, ['Brocken::Katsuro::AST::Expr::PostDeref'], '$r->@[0,1] is still a slice' );
    my $hash = decls( 'my %h;', 'exit %h{"key"};' );
    isa_ok( $hash->[-1]->code, ['Brocken::Katsuro::AST::Expr::HashIndex'], '%h{"key"} is still a hash index' );
};
subtest 'bracket calls pass one anonymous arrayref and support postderef' => sub {
    my $header = q{
        sub Mutex($type) { return 'Mutex of ' . $type->[0] . 's'; }
        sub Array($type) { return 'Array of ' . $type->[0] . 's'; }
        sub RwLock($type) { return 'R/W Locking ' . $type->[0]; }
        sub Int() { return 'integer'; }
        sub i64() { return '64bit integer'; }
    };
    answers(
        $header . q{exit Mutex[i64] eq 'Mutex of 64bit integers' ? 0 : 1;},
        0,
        'Mutex[i64] produces the Perl-compatible string',
        basename => 'bracket_mutex'
    );
    answers(
        $header . q{exit Array[i64] eq 'Array of 64bit integers' ? 0 : 1;},
        0,
        'Array[i64] produces the Perl-compatible string',
        basename => 'bracket_array'
    );
    answers(
        $header . q{exit RwLock[Array[i64]] eq 'R/W Locking Array of 64bit integers' ? 0 : 1;},
        0,
        'RwLock[Array[i64]] nests correctly',
        basename => 'bracket_rwlock'
    );
    answers( $header . q{exit Int() eq 'integer' ? 0 : 1;}, 0, 'a type keyword sub is callable normally', basename => 'bracket_int' );
    answers(
        q{sub length_of($type) { return $type->@*; } sub i64() { return 1; } exit length_of[i64];},
        1,
        'the bracket argument is one arrayref',
        basename => 'bracket_length'
    );
};
subtest 'mixed bracket and ordinary calls leave a scalar parameter scalar' => sub {
    answers(
        q{sub f($x) { return 0; } sub i64() { return 1; } exit f[i64] + f(1);},
        0,
        'an unannotated parameter still accepts ordinary scalars',
        basename => 'bracket_mixed'
    );
};
subtest 'a bracket call still checks callee arity' => sub {
    my $src = q{sub zero() { return 0; } sub i64() { return 1; } exit zero[i64];};
    my $ok  = eval { Brocken->new->compile($src); 1 };
    ok( !$ok, 'a bracket call to a zero-parameter sub fails' ) or diag($@);
    like( $@, qr/Too many arguments to 'zero': 0 expected, got 1/, 'arity diagnostic names the bracket argument' );
};
done_testing;
