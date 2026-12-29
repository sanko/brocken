use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Katsuro::AST;
subtest 'Empty program' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('');
    isa_ok( $prog, ['Brocken::Katsuro::AST::Program'] );
    is( $prog->statements->@*, 0, 'empty program has no statements' );
};
subtest 'Variable declarations' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my i64 $x = 42; my ptr $p; my $z;');
    is( $prog->statements->@*, 3, 'three statements' );
    my $s0 = $prog->statements->[0];
    isa_ok( $s0, ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    is( $s0->sigil, '$',   'sigil' );
    is( $s0->name,  'x',   'name' );
    is( $s0->type,  'i64', 'type i64' );
    isa_ok( $s0->init, ['Brocken::Katsuro::AST::Expr::Const'] );
    my $s1 = $prog->statements->[1];
    isa_ok( $s1, ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    is( $s1->name, 'p',   'name p' );
    is( $s1->type, 'ptr', 'type ptr' );
    is( $s1->init, undef, 'no initializer' );
    my $s2 = $prog->statements->[2];
    isa_ok( $s2, ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    is( $s2->name, 'z',   'name z' );
    is( $s2->type, 'Any', 'default type Any' );
};
subtest 'Assignment statement' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my i64 $x; $x = 99;');
    is( $prog->statements->@*, 2, 'two statements' );
    my $s1 = $prog->statements->[1];
    isa_ok( $s1,         ['Brocken::Katsuro::AST::Stmt::Assign'] );
    isa_ok( $s1->target, ['Brocken::Katsuro::AST::Expr::Var'] );
    is( $s1->target->name, 'x', 'assign to x' );
    isa_ok( $s1->expr, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $s1->op, '=', 'plain assignment carries op =' );
};
subtest 'Compound assignment operators //= and ||=' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my i64 $x; $x = 1; $x //= 2; $x ||= 3;');
    is( $prog->statements->@*,      4,     'four statements' );
    is( $prog->statements->[1]->op, '=',   'plain =' );
    is( $prog->statements->[2]->op, '//=', 'defined-or assign' );
    is( $prog->statements->[3]->op, '||=', 'or assign' );
    isa_ok( $prog->statements->[2]->target, ['Brocken::Katsuro::AST::Expr::Var'] );
    is( $prog->statements->[2]->expr->value, 2, '//= rhs value' );
    is( $prog->statements->[3]->expr->value, 3, '||= rhs value' );
};
subtest 'Declaration with //= or ||= parses as an initializer' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my Any $x //= 5; my Any $y ||= 6;');
    is( $prog->statements->@*, 2, 'two declarations' );
    isa_ok( $prog->statements->[0],       ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    isa_ok( $prog->statements->[0]->init, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $prog->statements->[0]->init->value, 5, '//= initializer value' );
    is( $prog->statements->[1]->init->value, 6, '||= initializer value' );
};
subtest 'Defined-or operator //' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my Any $r = $a // $b;');
    my $init = $prog->statements->[0]->init;
    isa_ok( $init, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->op, '//', 'top op is //' );
    isa_ok( $init->lhs, ['Brocken::Katsuro::AST::Expr::Var'] );
    isa_ok( $init->rhs, ['Brocken::Katsuro::AST::Expr::Var'] );
};
subtest '// and || share precedence and are left-associative' => sub {
    my $c = Brocken->new;

    # `$a // $b // $c` groups as `($a // $b) // $c`.
    my $chain = $c->parse('my Any $r = $a // $b // $c;')->statements->[0]->init;
    isa_ok( $chain, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $chain->op, '//', 'top op is //' );
    isa_ok( $chain->lhs, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $chain->lhs->op, '//', 'inner op is // (left associative)' );
    isa_ok( $chain->rhs, ['Brocken::Katsuro::AST::Expr::Var'] );

    # `$a || $b // $c` groups as `($a || $b) // $c`: same precedence, still left.
    my $mixed = $c->parse('my Any $r = $a || $b // $c;')->statements->[0]->init;
    is( $mixed->op, '//', '// is the top op' );
    isa_ok( $mixed->lhs, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $mixed->lhs->op, '||', '|| binds first (left to right)' );

    # `+` binds tighter than `//`, so `$a + $b // $c` is `($a + $b) // $c`.
    my $arith = $c->parse('my Any $r = $a + $b // $c;')->statements->[0]->init;
    is( $arith->op, '//', '// is the top op over +' );
    isa_ok( $arith->lhs, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $arith->lhs->op, '+', '+ binds tighter than //' );
};
subtest 'If/elsif/else' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
if (1) { my i64 $a; } elsif (2) { my i64 $b; } else { my i64 $c; }
BROCKEN
    is( $prog->statements->@*, 1, 'one statement' );
    my $s = $prog->statements->[0];
    isa_ok( $s,       ['Brocken::Katsuro::AST::Stmt::If'] );
    isa_ok( $s->cond, ['Brocken::Katsuro::AST::Expr::Const'] );
    isa_ok( $s->then, ['Brocken::Katsuro::AST::Stmt::Block'] );
    is( $s->elsif->@*, 1, 'one elsif branch' );
    isa_ok( $s->elsif->[0]->[0], ['Brocken::Katsuro::AST::Expr::Const'] );
    isa_ok( $s->elsif->[0]->[1], ['Brocken::Katsuro::AST::Stmt::Block'] );
    isa_ok( $s->else,            ['Brocken::Katsuro::AST::Stmt::Block'] );
};
subtest 'While loop' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('while (true) { my i64 $x; }');
    is( $prog->statements->@*, 1, 'one statement' );
    my $s = $prog->statements->[0];
    isa_ok( $s,       ['Brocken::Katsuro::AST::Stmt::While'] );
    isa_ok( $s->cond, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $s->cond->value, 1, 'true is 1' );
    isa_ok( $s->body, ['Brocken::Katsuro::AST::Stmt::Block'] );
};
subtest 'Prefix unless negates its condition' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
unless (1) { my i64 $a; } elsif (2) { my i64 $b; } else { my i64 $c; }
BROCKEN
    is( $prog->statements->@*, 1, 'one statement' );
    my $s = $prog->statements->[0];
    isa_ok( $s,       ['Brocken::Katsuro::AST::Stmt::If'] );
    isa_ok( $s->cond, ['Brocken::Katsuro::AST::Expr::UnOp'] );
    is( $s->cond->op, '!', 'condition is inverted' );
    isa_ok( $s->cond->expr, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $s->cond->expr->value, 1, 'original condition is preserved under !' );
    isa_ok( $s->then, ['Brocken::Katsuro::AST::Stmt::Block'] );
    is( $s->elsif->@*, 1, 'elsif branch is preserved' );
    isa_ok( $s->else, ['Brocken::Katsuro::AST::Stmt::Block'] );
};
subtest 'Prefix until negates its condition' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('until (false) { my i64 $x; }');
    is( $prog->statements->@*, 1, 'one statement' );
    my $s = $prog->statements->[0];
    isa_ok( $s,       ['Brocken::Katsuro::AST::Stmt::While'] );
    isa_ok( $s->cond, ['Brocken::Katsuro::AST::Expr::UnOp'] );
    is( $s->cond->op, '!', 'condition is inverted' );
    isa_ok( $s->cond->expr, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $s->cond->expr->value, 0, 'false is 0' );
    isa_ok( $s->body, ['Brocken::Katsuro::AST::Stmt::Block'] );
};
subtest 'Return statement' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('sub f() :returns(i64) { return 42; return; }');
    is( $prog->statements->@*, 1, 'one declaration' );
    my $body = $prog->statements->[0]->body->statements;
    is( $body->@*, 2, 'two statements' );
    isa_ok( $body->[0],       ['Brocken::Katsuro::AST::Stmt::Return'] );
    isa_ok( $body->[0]->expr, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $body->[0]->expr->value, 42 );
    ok( !defined $body->[1]->expr, 'void return' );
};
subtest 'Subroutine declaration' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
sub add(i64 $a, i64 $b) :returns(i64) {
    return 0;
}
sub empty() :returns(ptr);
BROCKEN
    is( $prog->statements->@*, 2, 'two declarations' );
    my $s0 = $prog->statements->[0];
    isa_ok( $s0, ['Brocken::Katsuro::AST::Stmt::SubDecl'] );
    is( $s0->name,              'add' );
    is( $s0->params->@*,        2, 'two params' );
    is( $s0->params->[0]{type}, 'i64' );
    is( $s0->params->[0]{name}, 'a' );
    is( $s0->params->[1]{type}, 'i64' );
    is( $s0->params->[1]{name}, 'b' );
    is( $s0->return_type,       'i64' );
    isa_ok( $s0->body, ['Brocken::Katsuro::AST::Stmt::Block'] );
    is( $s0->body->statements->@*, 1, 'one stmt in body' );
    my $s1 = $prog->statements->[1];
    isa_ok( $s1, ['Brocken::Katsuro::AST::Stmt::SubDecl'] );
    is( $s1->name,        'empty' );
    is( $s1->return_type, 'ptr' );
    is( $s1->body->statements->@*, 0, 'forward decl has empty body' );
};
subtest 'Parameter defaults parse' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
sub greet(String $name = "someone") :returns(i64) {
    return 0;
}
sub add(i64 $a = 1, i64 $b = $a + 1) :returns(i64) {
    return 0;
}
BROCKEN
    my $s0 = $prog->statements->[0];
    isa_ok( $s0, ['Brocken::Katsuro::AST::Stmt::SubDecl'] );
    is( $s0->params->[0]{name}, 'name' );
    isa_ok( $s0->params->[0]{default}, ['Brocken::Katsuro::AST::Expr::Const'] );
    my $s1 = $prog->statements->[1];
    isa_ok( $s1->params->[0]{default}, ['Brocken::Katsuro::AST::Expr::Const'], 'first param default' );
    is( $s1->params->[1]{name}, 'b' );
    isa_ok( $s1->params->[1]{default}, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $s1->params->[1]{default}->op, '+', 'default expression stops at the comma' );
};
subtest 'Return annotation :returns(Type)' => sub {
    my $c = Brocken->new;

    # Class-typed and pointer returns on subs.
    my $prog = $c->parse('sub make() :returns(Point); sub raw() :returns(ptr);');
    is( $prog->statements->[0]->return_type, 'Point', 'class-typed return' );
    is( $prog->statements->[1]->return_type, 'ptr',   'ptr return' );

    # The old '-> Type' spelling has been removed.
    eval { $c->parse('sub old() -> i64 { return 0; }') };
    ok( $@, 'legacy -> TYPE syntax rejected' );

    # A multi-type annotation is recorded as a list of type names.
    my $tuple = $c->parse('sub pair() :returns(i64, bool) { return (1, 1); }');
    is( $tuple->statements->[0]->return_type, [qw[i64 bool]], 'tuple return types parsed in order' );

    # Anonymous subs do not have a static signature at the call site, so they keep the uniform boxed closure ABI.
    eval { $c->parse('my $f = sub () :returns(i64, bool) { return (1, 1); };') };
    like( $@, qr/Tuple returns are only supported on named subs and methods/, 'tuple returns rejected on anonymous subs' );

    # Unknown sub/method attributes keep their original diagnostic.
    eval { $c->parse('sub weird() :nope(1) { return 0; }') };
    like( $@, qr/Unknown sub\/method attribute ':nope'/, 'unknown attribute rejected' );
};
subtest 'Foreign binding attribute :affix' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
sub abs(i64 $value) :returns(i64) :affix(libc());
sub absolute(i64 $value) :returns(i64) :affix(libc(), 'abs');
sub square(f64 $value) :returns(f64) :affix(libm(), "pow");
BROCKEN
    my ( $abs, $alias, $math ) = $prog->statements->@*;
    is( $abs->attrs->@*,           1, 'one attribute on the implicit-symbol binding' );
    is( $abs->attrs->[0]{name},    'affix' );
    is( $abs->attrs->[0]{library}, 'libc', 'libc helper recorded' );
    ok( !defined $abs->attrs->[0]{arg}, 'symbol defaults to the sub name' );
    is( $alias->attrs->[0]{library}, 'libc' );
    is( $alias->attrs->[0]{arg},     'abs',  'renamed symbol recorded' );
    is( $math->attrs->[0]{library},  'libm', 'libm helper recorded' );
    is( $math->attrs->[0]{arg},      'pow',  'string symbol recorded' );
    eval { $c->parse("sub bad() :returns(i64) :affix(libc(), 'x', 'y');") };
    like( $@, qr/Too many arguments in '\:affix\(\.\.\.\)'/, 'extra affix arguments rejected' );
    eval { $c->parse("sub bad() :returns(i64) :affix(42);") };
    like( $@, qr/library helper or string literal/, 'numeric libraries are rejected' );
};
subtest 'Class declaration' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
class Channel {
    field i32 $capacity;
    field ptr $buffer;
}
BROCKEN
    is( $prog->statements->@*, 1, 'one declaration' );
    my $s = $prog->statements->[0];
    isa_ok( $s, ['Brocken::Katsuro::AST::Stmt::ClassDecl'] );
    is( $s->name,              'Channel' );
    is( $s->fields->@*,        2, 'two fields' );
    is( $s->fields->[0]->type, 'i32' );
    is( $s->fields->[0]->name, 'capacity' );
    is( $s->fields->[1]->type, 'ptr' );
    is( $s->fields->[1]->name, 'buffer' );
};
subtest 'Class version, attributes, and the statement form' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
class Point 1.0.0 :isa(Base) {
    field i64 $x;
}
class Forward;
BROCKEN
    is( $prog->statements->@*, 2, 'two declarations' );
    my $p = $prog->statements->[0];
    is( $p->name,             'Point', 'name' );
    is( $p->version,          '1.0.0', 'version literal' );
    is( $p->attrs->@*,        1,       'one class attribute' );
    is( $p->attrs->[0]{name}, 'isa',   'the attribute is :isa' );
    is( $p->attrs->[0]{arg},  'Base',  ':isa carries its argument' );
    is( $p->fields->@*,       1,       'the body still parses' );
    my $f = $prog->statements->[1];
    is( $f->name,       'Forward', 'statement form name' );
    is( $f->version,    undef,     'no version' );
    is( $f->attrs->@*,  0,         'no attributes' );
    is( $f->fields->@*, 0,         'no body' );
};
subtest 'A v-string class version parses' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('class V v1.2.3 { field i64 $x; }');
    is( $prog->statements->[0]->version, 'v1.2.3', 'v-string version' );
};
subtest 'DESTROY parses as a class member and a method call' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
class Resource {
    field ptr $handle;
    DESTROY { cleanup(); }
}
BROCKEN
    my $s = $prog->statements->[0];
    isa_ok( $s, ['Brocken::Katsuro::AST::Stmt::ClassDecl'] );
    is( $s->destroys->@*, 1, 'one DESTROY member' );
    is( $s->adjusts->@*,  0, 'DESTROY is not recorded as an ADJUST' );
    isa_ok( $s->destroys->[0]->body, ['Brocken::Katsuro::AST::Stmt::Block'] );

    # The lexer reserves DESTROY, so the member name is a keyword; after `->` it names a method like any other.
    my $call = $c->parse('$obj->DESTROY();')->statements->[0];
    isa_ok( $call, ['Brocken::Katsuro::AST::Expr::MethodCall'] );
    is( $call->method, 'DESTROY', 'the reserved word reaches the call as the method name' );
};
subtest 'Binary expressions (precedence)' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my i64 $r = 1 + 2 * 3;');
    my $init = $prog->statements->[0]->init;
    isa_ok( $init, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->op,         '+', 'top op is +' );
    is( $init->lhs->value, 1,   'lhs is 1' );
    isa_ok( $init->rhs, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->rhs->op,         '*', 'inner op is *' );
    is( $init->rhs->lhs->value, 2,   'inner lhs is 2' );
    is( $init->rhs->rhs->value, 3,   'inner rhs is 3' );
};
subtest 'Comparison operators' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my i64 $r = $a == $b && $c < $d || $e != $f;');
    my $init = $prog->statements->[0]->init;
    isa_ok( $init, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->op, '||', 'top op is ||' );
    isa_ok( $init->lhs, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->lhs->op, '&&', 'inner op is &&' );
    isa_ok( $init->lhs->lhs, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->lhs->lhs->op, '==' );
    isa_ok( $init->lhs->rhs, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->lhs->rhs->op, '<' );
    isa_ok( $init->rhs, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->rhs->op, '!=' );
};
subtest 'Shift operators << and >>' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my i64 $r = 1 << 2 + 3 >> 4;');
    my $init = $prog->statements->[0]->init;
    isa_ok( $init, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->op, '>>', 'top op is >>' );
    isa_ok( $init->lhs, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->lhs->op,         '<<', 'inner op is <<' );
    is( $init->lhs->lhs->value, 1,    'lhs of << is 1' );
    isa_ok( $init->lhs->rhs, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->lhs->rhs->op, '+', 'inner op is + (higher precedence than <<)' );
    is( $init->rhs->value,   4,   'rhs of >> is 4' );
};
subtest 'Function calls' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('foo(1, 2); bar();');
    is( $prog->statements->@*, 2, 'two statements' );
    isa_ok( $prog->statements->[0], ['Brocken::Katsuro::AST::Expr::Call'] );
    is( $prog->statements->[0]->func_name, 'foo' );
    is( $prog->statements->[0]->args->@*,  2 );
    isa_ok( $prog->statements->[1], ['Brocken::Katsuro::AST::Expr::Call'] );
    is( $prog->statements->[1]->func_name, 'bar' );
    is( $prog->statements->[1]->args->@*,  0 );
};
subtest 'Intrinsic calls (Brocken::)' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my ptr $p = Brocken::ptr_add($base, 16);');
    my $init = $prog->statements->[0]->init;
    isa_ok( $init, ['Brocken::Katsuro::AST::Expr::IntrinsicCall'] );
    is( $init->name,     'ptr_add' );
    is( $init->args->@*, 2 );
    isa_ok( $init->args->[0], ['Brocken::Katsuro::AST::Expr::Var'] );
    is( $init->args->[0]->name,  'base' );
    is( $init->args->[1]->value, 16 );
};
subtest 'Built-in say/print' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('say(42); print("hello");');
    is( $prog->statements->@*, 2, 'two statements' );
    isa_ok( $prog->statements->[0], ['Brocken::Katsuro::AST::Expr::Call'] );
    is( $prog->statements->[0]->func_name,        'say' );
    is( $prog->statements->[0]->args->[0]->value, 42 );
    is( $prog->statements->[1]->func_name,        'print' );
    is( $prog->statements->[1]->args->[0]->value, 'hello' );
};
subtest 'Parenthesized expressions' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my i64 $r = (1 + 2) * 3;');
    my $init = $prog->statements->[0]->init;
    isa_ok( $init, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->op, '*', 'top op is *' );
    isa_ok( $init->lhs,       ['Brocken::Katsuro::AST::Expr::Paren'] );
    isa_ok( $init->lhs->expr, ['Brocken::Katsuro::AST::Expr::BinOp'] );
    is( $init->lhs->expr->op, '+' );
    is( $init->rhs->value,    3 );
};
subtest 'Unary operators' => sub {
    my $c       = Brocken->new;
    my $prog    = $c->parse('my i64 $r = -42; my i64 $b = !true;');
    my $s0_init = $prog->statements->[0]->init;
    isa_ok( $s0_init, ['Brocken::Katsuro::AST::Expr::UnOp'] );
    is( $s0_init->op, '-', 'negation' );
    is( $s0_init->expr->value, 42 );
    my $s1_init = $prog->statements->[1]->init;
    isa_ok( $s1_init, ['Brocken::Katsuro::AST::Expr::UnOp'] );
    is( $s1_init->op, '!', 'not' );
    is( $s1_init->expr->value, 1 );
};
subtest 'Class with field attributes and defaults' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
class Point {
    field i64 $x :reader :param = 0;
    field i64 $y :reader :writer :param;
    field i64 $z :reader //= 0;
}
BROCKEN
    is( $prog->statements->@*, 1, 'one declaration' );
    my $s = $prog->statements->[0];
    isa_ok( $s, ['Brocken::Katsuro::AST::Stmt::ClassDecl'] );
    is( $s->name, 'Point' );
    is( $s->fields->@*, 3, 'three fields' );
    my $f0 = $s->fields->[0];
    is( $f0->type,                'i64' );
    is( $f0->name,                'x' );
    is( scalar( $f0->attrs->@* ), 2, 'attrs count' );
    is( $f0->attrs->[0]->{name},  'reader' );
    is( $f0->attrs->[0]->{arg},   undef );
    is( $f0->attrs->[1]->{name},  'param' );
    is( $f0->attrs->[1]->{arg},   undef );
    isa_ok( $f0->default, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $f0->default->value, 0 );
    is( $f0->default_op,     '=' );
    my $f1 = $s->fields->[1];
    is( $f1->type,                'i64' );
    is( $f1->name,                'y' );
    is( scalar( $f1->attrs->@* ), 3, 'attrs count' );
    is( $f1->attrs->[0]->{name},  'reader' );
    is( $f1->attrs->[1]->{name},  'writer' );
    is( $f1->attrs->[2]->{name},  'param' );
    ok( !defined $f1->default, 'no default' );
    my $f2 = $s->fields->[2];
    is( $f2->type,                'i64' );
    is( $f2->name,                'z' );
    is( scalar( $f2->attrs->@* ), 1, 'attrs count' );
    is( $f2->attrs->[0]->{name},  'reader' );
    isa_ok( $f2->default, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $f2->default->value, 0 );
    is( $f2->default_op,     '//=' );
};
subtest 'Field :accessor attribute and ||= default' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
class Point {
    field i64 $x :accessor ||= 7;
}
BROCKEN
    is( $prog->statements->@*, 1, 'one declaration' );
    my $s = $prog->statements->[0];
    isa_ok( $s, ['Brocken::Katsuro::AST::Stmt::ClassDecl'] );
    my $f0 = $s->fields->[0];
    is( $f0->type,                'i64' );
    is( $f0->name,                'x' );
    is( scalar( $f0->attrs->@* ), 1, 'attrs count' );
    is( $f0->attrs->[0]->{name},  'accessor' );
    is( $f0->attrs->[0]->{arg},   undef );
    isa_ok( $f0->default, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $f0->default->value, 7 );
    is( $f0->default_op,     '||=' );
};
subtest 'Field attributes carry custom-name payloads' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
class Point {
    field i64 $x :param(x_amount) :reader(get_x) :writer(set_x);
    field i64 $_total :param;
}
BROCKEN
    is( $prog->statements->@*, 1, 'one declaration' );
    my $s  = $prog->statements->[0];
    my $f0 = $s->fields->[0];
    is( $f0->name,                'x' );
    is( scalar( $f0->attrs->@* ), 3,          'three attributes' );
    is( $f0->attrs->[0]->{name},  'param',    'param attribute name' );
    is( $f0->attrs->[0]->{arg},   'x_amount', 'param custom name' );
    is( $f0->attrs->[1]->{name},  'reader' );
    is( $f0->attrs->[1]->{arg},   'get_x', 'reader custom name' );
    is( $f0->attrs->[2]->{name},  'writer' );
    is( $f0->attrs->[2]->{arg},   'set_x', 'writer custom name' );
    my $f1 = $s->fields->[1];
    is( $f1->name,               '_total' );
    is( $f1->attrs->[0]->{name}, 'param' );
    ok( !defined $f1->attrs->[0]->{arg}, 'no payload on plain :param' );
};
subtest 'Method declaration inside class' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
class Counter {
    field i64 $count :reader;
    method increment() { $count = $count + 1; }
    method get_value() :returns(i64) { return $count; }
    method add(i64 $n) :returns(i64) { $count = $count + $n; return $count; }
}
BROCKEN
    is( $prog->statements->@*, 1, 'one declaration' );
    my $s = $prog->statements->[0];
    isa_ok( $s, ['Brocken::Katsuro::AST::Stmt::ClassDecl'] );
    is( $s->methods->@*, 3, 'three methods' );
    my $m0 = $s->methods->[0];
    is( $m0->name,       'increment' );
    is( $m0->params->@*, 0 );
    ok( !defined $m0->return_type, 'return_type undef (no annotation)' );
    isa_ok( $m0->body, ['Brocken::Katsuro::AST::Stmt::Block'] );
    my $m1 = $s->methods->[1];
    is( $m1->name,        'get_value' );
    is( $m1->params->@*,  0 );
    is( $m1->return_type, 'i64' );
    isa_ok( $m1->body, ['Brocken::Katsuro::AST::Stmt::Block'] );
    my $m2 = $s->methods->[2];
    is( $m2->name,              'add' );
    is( $m2->params->@*,        1 );
    is( $m2->params->[0]{type}, 'i64' );
    is( $m2->params->[0]{name}, 'n' );
    is( $m2->return_type,       'i64' );
};
subtest 'ADJUST blocks inside class' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
class Channel {
    field i32 $capacity :param;
    ADJUST {
        if ($capacity < 1) { $capacity = 1; }
    }
    ADJUST {
        if ($capacity > 100) { $capacity = 100; }
    }
}
BROCKEN
    is( $prog->statements->@*, 1, 'one declaration' );
    my $s = $prog->statements->[0];
    isa_ok( $s, ['Brocken::Katsuro::AST::Stmt::ClassDecl'] );
    is( $s->adjusts->@*, 2, 'has two ADJUST blocks' );
    isa_ok( $s->adjusts->[0],       ['Brocken::Katsuro::AST::Stmt::Adjust'] );
    isa_ok( $s->adjusts->[1],       ['Brocken::Katsuro::AST::Stmt::Adjust'] );
    isa_ok( $s->adjusts->[0]->body, ['Brocken::Katsuro::AST::Stmt::Block'] );
};
subtest 'Field access and method call syntax' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
sub test() :returns(i64) {
    my ptr $p;
    $p->count;
    $p->increment();
    return $p->get_value();
}
BROCKEN
    my $sub   = $prog->statements->[0];
    my $stmts = $sub->body->statements;
    isa_ok( $stmts->[1], ['Brocken::Katsuro::AST::Expr::FieldAccess'], 'field access' );
    is( $stmts->[1]->field, 'count' );
    isa_ok( $stmts->[1]->obj, ['Brocken::Katsuro::AST::Expr::Var'] );
    is( $stmts->[1]->obj->name, 'p' );
    isa_ok( $stmts->[2], ['Brocken::Katsuro::AST::Expr::MethodCall'], 'method call' );
    is( $stmts->[2]->method,   'increment' );
    is( $stmts->[2]->args->@*, 0 );
    my $ret = $stmts->[3];
    isa_ok( $ret,       ['Brocken::Katsuro::AST::Stmt::Return'] );
    isa_ok( $ret->expr, ['Brocken::Katsuro::AST::Expr::MethodCall'] );
    is( $ret->expr->method,   'get_value' );
    is( $ret->expr->args->@*, 0 );
};
subtest '__CLASS__ expression' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
sub test() {
    say(__CLASS__);
}
BROCKEN
    my $sub  = $prog->statements->[0];
    my $stmt = $sub->body->statements->[0];
    isa_ok( $stmt,            ['Brocken::Katsuro::AST::Expr::Call'] );
    isa_ok( $stmt->args->[0], ['Brocken::Katsuro::AST::Expr::ClassConst'] );
};
subtest 'Full program: sub + class + vars + calls' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
class Channel {
    field i32 $capacity;
    field i32 $count;
    field i32 $closed;
}

sub channel_send(ptr $chan, i64 $val) :returns(i64) {
    my i64 $result = 0;
    if ($closed) {
        return 0;
    }
    while ($count >= $capacity) {
        # spin
    }
    return $result;
}
BROCKEN
    is( $prog->statements->@*, 2, 'two top-level declarations' );
    isa_ok( $prog->statements->[0], ['Brocken::Katsuro::AST::Stmt::ClassDecl'] );
    isa_ok( $prog->statements->[1], ['Brocken::Katsuro::AST::Stmt::SubDecl'] );
    my $sub = $prog->statements->[1];
    is( $sub->name,                 'channel_send' );
    is( $sub->params->@*,           2 );
    is( $sub->params->[0]{type},    'ptr' );
    is( $sub->params->[0]{name},    'chan' );
    is( $sub->params->[1]{type},    'i64' );
    is( $sub->params->[1]{name},    'val' );
    is( $sub->return_type,          'i64' );
    is( $sub->body->statements->@*, 4, '4 stmts in body' );
    isa_ok( $sub->body->statements->[0], ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    isa_ok( $sub->body->statements->[1], ['Brocken::Katsuro::AST::Stmt::If'] );
    isa_ok( $sub->body->statements->[2], ['Brocken::Katsuro::AST::Stmt::While'] );
    isa_ok( $sub->body->statements->[3], ['Brocken::Katsuro::AST::Stmt::Return'] );
};

# Subtest: Array declaration
subtest 'Array declaration' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
my [i64; 10] @arr;
BROCKEN
    is( $prog->statements->@*, 1, 'one statement' );
    isa_ok( $prog->statements->[0], ['Brocken::Katsuro::AST::Stmt::ArrayDecl'] );
    my $ad = $prog->statements->[0];
    is( $ad->name,      'arr', 'array name' );
    is( $ad->elem_type, 'i64', 'element type' );
    isa_ok( $ad->size_expr, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $ad->size_expr->value, 10, 'size' );
};

# Subtest: Array element access (read)
subtest 'Array element access' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
my [i64; 10] @arr;
my i64 $x = @arr[3];
BROCKEN
    is( $prog->statements->@*, 2, 'two statements' );
    isa_ok( $prog->statements->[0],       ['Brocken::Katsuro::AST::Stmt::ArrayDecl'] );
    isa_ok( $prog->statements->[1],       ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    isa_ok( $prog->statements->[1]->init, ['Brocken::Katsuro::AST::Expr::ArrayIndex'] );
    my $ai = $prog->statements->[1]->init;
    isa_ok( $ai->array, ['Brocken::Katsuro::AST::Expr::Var'] );
    is( $ai->array->sigil, '@',   'array sigil' );
    is( $ai->array->name,  'arr', 'array name' );
    isa_ok( $ai->index, ['Brocken::Katsuro::AST::Expr::Const'] );
    is( $ai->index->value, 3, 'index value' );
};

# Subtest: Array element write
subtest 'Array element write' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
my [i64; 10] @arr;
@arr[3] = 42;
BROCKEN
    is( $prog->statements->@*, 2, 'two statements' );
    isa_ok( $prog->statements->[1], ['Brocken::Katsuro::AST::Stmt::Assign'] );
    my $assign = $prog->statements->[1];
    isa_ok( $assign->target, ['Brocken::Katsuro::AST::Expr::ArrayIndex'] );
    is( $assign->target->array->name,  'arr' );
    is( $assign->target->index->value, 3 );
    is( $assign->expr->value,          42 );
};

# Subtest: use feature brocken_native_types
subtest 'use feature brocken_native_types' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
use feature 'brocken_native_types';
my i128 $x = 0;
BROCKEN
    is( $prog->statements->@*, 1, 'one statement (use feature filtered out)' );
    isa_ok( $prog->statements->[0], ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    is( $prog->statements->[0]->type, 'i128', 'i128 type enabled by feature' );
};
subtest 'Perl compatibility pragmas are consumed' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
use v5.42;
use 5.004;
use strict;
use warnings;
no strict;
no warnings;
my i64 $x = 42;
exit $x;
BROCKEN
    is( $prog->statements->@*, 2, 'only the real statements remain' );
    isa_ok( $prog->statements->[0], ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    isa_ok( $prog->statements->[1], ['Brocken::Katsuro::AST::Stmt::Exit'] );
    my $ok = eval { $c->parse("use POSIX;\nmy i64 \$x = 1;"); 1 };
    ok( !$ok, 'unsupported use form is rejected' );
    like( $@, qr/Unsupported use form/, 'diagnostic names the unsupported form' );
    $ok = eval { $c->parse("no magic;\nmy i64 \$x = 1;"); 1 };
    ok( !$ok, 'unsupported no form is rejected' );
    like( $@, qr/Unsupported no form/, 'diagnostic names the unsupported form' );
};
subtest 'no feature turns a Brocken feature back off' => sub {
    my $c  = Brocken->new;
    my $ok = eval {
        $c->parse(<<'BROCKEN');
use feature 'brocken_native_types';
no feature 'brocken_native_types';
my i128 $x = 1;
BROCKEN
        1;
    };
    ok( !$ok, 'i128 is no longer a type after no feature' );
    like( $@, qr/Expected variable name after 'my'/, 'parse fails at the declaration' );
};
subtest 'int type keyword' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my int $x = 42;');
    is( $prog->statements->@*,        1,     'one statement' );
    is( $prog->statements->[0]->type, 'int', 'int type recognized' );
};
subtest 'bool type keyword' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my bool $flag = 1;');
    is( $prog->statements->@*,        1,      'one statement' );
    is( $prog->statements->[0]->type, 'bool', 'bool type recognized' );
};
subtest 'u8-u64 type keywords' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my u8 $a; my u16 $b; my u32 $c; my u64 $d;');
    is( $prog->statements->@*,        4,     'four statements' );
    is( $prog->statements->[0]->type, 'u8',  'u8 type recognized' );
    is( $prog->statements->[1]->type, 'u16', 'u16 type recognized' );
    is( $prog->statements->[2]->type, 'u32', 'u32 type recognized' );
    is( $prog->statements->[3]->type, 'u64', 'u64 type recognized' );
};
subtest 'u128 requires feature flag' => sub {
    my $c = Brocken->new;
    eval { $c->parse('my u128 $x;') };
    ok( $@, 'u128 without feature flag throws error' );
    my $c2    = Brocken->new;
    my $prog2 = $c2->parse(<<'BROCKEN');
use feature 'brocken_native_types';
my u128 $x;
BROCKEN
    is( $prog2->statements->@*,        1,      'one statement with feature' );
    is( $prog2->statements->[0]->type, 'u128', 'u128 type with feature flag' );
};
subtest 'Int and Bool aliases' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my Int $x; my Bool $b;');
    is( $prog->statements->@*,        2,      'two statements' );
    is( $prog->statements->[0]->type, 'Int',  'Int type recognized' );
    is( $prog->statements->[1]->type, 'Bool', 'Bool type recognized' );
};

# === Source position tests ===
subtest 'Source positions on expressions and statements' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse( <<'BROCKEN', 'test.br' );
my i64 $x = 42;
exit $x;
if (1) { exit 1; }
sub foo(i64 $n) :returns(i64) { return $n; }
class Point { field i64 $x; }
BROCKEN

    # VarDecl position comes from $var_token (e.g. '$x'), not 'my' keyword
    my $vd = $prog->statements->[0];
    is( $vd->file, 'test.br', 'VarDecl file' );
    is( $vd->line, 1,         'VarDecl line' );
    is( $vd->col,  8,         'VarDecl col ($x)' );

    # Const position comes from the NUM token '42'
    my $init = $vd->init;
    is( $init->line, 1,  'Const line' );
    is( $init->col,  13, 'Const col (42)' );

    # 'exit' keyword at col 1, line 2
    my $ret = $prog->statements->[1];
    is( $ret->line,      2, 'Exit line' );
    is( $ret->col,       1, 'Exit col' );
    is( $ret->code->col, 6, 'Var col ($x)' );

    # 'if' keyword at col 1, line 3
    my $if = $prog->statements->[2];
    is( $if->line, 3, 'If line' );
    is( $if->col,  1, 'If col' );

    # 'sub' keyword at col 1, line 4
    my $sub = $prog->statements->[3];
    is( $sub->line, 4, 'Sub line' );
    is( $sub->col,  1, 'Sub col' );

    # 'class' keyword at col 1, line 5
    my $class = $prog->statements->[4];
    is( $class->line, 5, 'Class line' );
    is( $class->col,  1, 'Class col' );
};
subtest 'Source positions on expressions (in call)' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse( <<'BROCKEN', 'test.br' );
my i64 $r = foo(1 + 2 * 3);
BROCKEN

    # Call position comes from '(' token (opening paren of arg list) 'm'=1, 'y'=2, ' '=3, 'i'=4, '6'=5, '4'=6, ' '=7,
    # '$'=8, 'r'=9, ' '=10, '='=11, ' '=12, 'f'=13, 'o'=14, 'o'=15, '('=16
    my $call = $prog->statements->[0]->init;
    is( $call->line, 1,  'Call line' );
    is( $call->col,  16, 'Call col (opening paren)' );

    # BinOp position comes from the OP token (the operator itself)
    # ... '('=16, '1'=17, ' '=18, '+'=19
    my $inner = $call->args->[0];
    is( $inner->line, 1,  'BinOp line' );
    is( $inner->col,  19, 'BinOp col (+)' );
};
subtest 'Parser error includes position' => sub {
    my $c = Brocken->new;
    eval { $c->parse( 'my i64 $x = ;', 'test.br' ) };
    ok( $@, 'parse error thrown' );
    like( $@, qr/test\.br/, 'error mentions filename' );
    like( $@, qr/line 1/,   'error mentions line' );
};
subtest 'Default filename is (eval)' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my i64 $x = 42;');
    is( $prog->statements->[0]->file, '(eval)', 'default file is (eval)' );
};
subtest 'Role declaration' => sub {
    my $prog = Brocken->new->parse(<<'BROCKEN');
role Printable {
    field i64 $width :param :reader;
    requires describe() :returns(i64);
    requires compare(Any $other) :returns(i64);
    method render() :returns(i64) { return $self->describe() + $width; }
}
class Report {
    adjoin Printable;
    method describe() :returns(i64) { return 40; }
    method compare(Any $other) :returns(i64) { return 1; }
}
BROCKEN
    is( $prog->statements->@*, 2, 'one role and one class' );
    my $role = $prog->statements->[0];
    isa_ok( $role, ['Brocken::Katsuro::AST::Stmt::RoleDecl'] );
    is( $role->name,                'Printable' );
    is( $role->fields->@*,          1, 'one role field' );
    is( $role->methods->@*,         1, 'one role method' );
    is( $role->requires->@*,        2, 'two requirements' );
    is( $role->requires->[0]->name, 'describe' );
    ok( $role->requires->[0]->has_signature, 'a return annotation is a signature' );
    is( $role->requires->[1]->params->@*,        1, 'the second requirement has a parameter' );
    is( $role->requires->[1]->params->[0]{type}, 'Any' );
    is( $role->requires->[1]->return_type,       'i64' );
    my $class = $prog->statements->[1];
    isa_ok( $class, ['Brocken::Katsuro::AST::Stmt::ClassDecl'] );
    is( $class->adjoins->@*, 1, 'one adjoin in the class body' );
    is( $class->adjoins->[0]->name, 'Printable' );
};
subtest 'Forward role and nested role adjoin' => sub {
    my $prog = Brocken->new->parse(<<'BROCKEN');
role Base;
role Outer {
    adjoin Base;
}
class User {
    adjoin Outer;
}
BROCKEN
    my ( $forward, $outer, $class ) = $prog->statements->@*;
    isa_ok( $forward, ['Brocken::Katsuro::AST::Stmt::RoleDecl'] );
    is( $forward->fields->@*,       0, 'a forward role carries no members' );
    is( $outer->adjoins->@*,        1, 'a role may adjoin another role' );
    is( $outer->adjoins->[0]->name, 'Base' );
    is( $class->adjoins->[0]->name, 'Outer' );
};
subtest 'lock statement parses its expression and protected block' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
use feature 'brocken_shared_threads';
my mutex $mu = Brocken::mutex_create();
lock ($mu) {
    my i64 $x = 1;
}
BROCKEN
    my $lock = $prog->statements->[1];
    isa_ok( $lock,       ['Brocken::Katsuro::AST::Stmt::Lock'] );
    isa_ok( $lock->expr, ['Brocken::Katsuro::AST::Expr::Var'] );
    is( $lock->expr->name, 'mu', 'lock expression names the mutex' );
    isa_ok( $lock->body, ['Brocken::Katsuro::AST::Stmt::Block'] );
    is( $lock->body->statements->@*, 1, 'protected block keeps its statements' );
    my $err = dies { $c->parse("lock (\$mu) { }\n") };
    like( $err, qr/lock requires use feature 'brocken_shared_threads'/, 'lock is feature-gated' );
};
subtest 'condvar declarations parse as a feature-gated type' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
use feature 'brocken_shared_threads';
my condvar $cv = Brocken::condvar_create();
BROCKEN
    my $decl = $prog->statements->[0];
    isa_ok( $decl, ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    is( $decl->type, 'condvar', 'declaration keeps the condvar source type' );
    isa_ok( $decl->init, ['Brocken::Katsuro::AST::Expr::IntrinsicCall'] );
    is( $decl->init->name, 'condvar_create', 'initializer names the condvar intrinsic' );
    my $err = dies { $c->parse("my condvar \$cv;\n") };
    like( $err, qr/Expected variable name after 'my'/, 'condvar is not a type without the shared-thread feature' );
};
subtest 'rwlock declarations and scoped read/write locks parse' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
use feature 'brocken_shared_threads';
my rwlock $rw = Brocken::rwlock_create();
read_lock ($rw) {
    my i64 $x = 1;
}
write_lock ($rw) {
    my i64 $y = 2;
}
BROCKEN
    my ( $decl, $read, $write ) = $prog->statements->@*;
    isa_ok( $decl, ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    is( $decl->type, 'rwlock', 'declaration keeps the rwlock source type' );
    isa_ok( $read, ['Brocken::Katsuro::AST::Stmt::Lock'] );
    is( $read->mode,       'read', 'read_lock carries the read mode' );
    is( $read->expr->name, 'rw',   'read_lock expression names the rwlock' );
    isa_ok( $write, ['Brocken::Katsuro::AST::Stmt::Lock'] );
    is( $write->mode,                 'write', 'write_lock carries the write mode' );
    is( $write->body->statements->@*, 1,       'protected block keeps its statements' );

    for my $keyword (qw[read_lock write_lock]) {
        my $err = dies { $c->parse("$keyword (\$rw) { }\n") };
        like( $err, qr/$keyword requires use feature 'brocken_shared_threads'/, "$keyword is feature-gated" );
    }
};
subtest 'barrier declarations parse as a feature-gated type' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
use feature 'brocken_shared_threads';
my barrier $bar = Brocken::barrier_create(3);
Brocken::barrier_wait($bar);
BROCKEN
    my ( $decl, $wait ) = $prog->statements->@*;
    isa_ok( $decl, ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    is( $decl->type, 'barrier', 'declaration keeps the barrier source type' );
    isa_ok( $decl->init, ['Brocken::Katsuro::AST::Expr::IntrinsicCall'] );
    is( $decl->init->name,     'barrier_create', 'initializer names the barrier intrinsic' );
    is( $decl->init->args->@*, 1,                'create keeps its count argument' );
    isa_ok( $wait, ['Brocken::Katsuro::AST::Expr::IntrinsicCall'] );
    is( $wait->name, 'barrier_wait', 'wait stays an intrinsic call statement' );
    my $err = dies { $c->parse("my barrier \$bar;\n") };
    like( $err, qr/Expected variable name after 'my'/, 'barrier is not a type without the shared-thread feature' );
};
subtest 'once declarations and scoped initialization parse as feature-gated constructs' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
use feature 'brocken_shared_threads';
my once $o = Brocken::once_create();
once ($o) {
    my i64 $x = 1;
}
BROCKEN
    my ( $decl, $once ) = $prog->statements->@*;
    isa_ok( $decl, ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    is( $decl->type, 'once', 'declaration keeps the once source type' );
    isa_ok( $decl->init, ['Brocken::Katsuro::AST::Expr::IntrinsicCall'] );
    is( $decl->init->name, 'once_create', 'initializer names the once intrinsic' );
    isa_ok( $once,       ['Brocken::Katsuro::AST::Stmt::Once'] );
    isa_ok( $once->expr, ['Brocken::Katsuro::AST::Expr::Var'] );
    is( $once->expr->name, 'o', 'once expression names the handle' );
    isa_ok( $once->body, ['Brocken::Katsuro::AST::Stmt::Block'] );
    is( $once->body->statements->@*, 1, 'initialized block keeps its statements' );
    my $type_err = dies { $c->parse("my once \$o;\n") };
    like( $type_err, qr/Expected variable name after 'my'/, 'once is not a type without the shared-thread feature' );
    my $scope_err = dies { $c->parse("once (\$o) { }\n") };
    like( $scope_err, qr/once requires use feature 'brocken_shared_threads'/, 'once is feature-gated' );
};
subtest 'semaphore declarations, intrinsics, and permit scopes parse as feature-gated constructs' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse(<<'BROCKEN');
use feature 'brocken_shared_threads';
my semaphore $s = Brocken::semaphore_create(1);
Brocken::semaphore_wait($s);
Brocken::semaphore_post($s);
permit ($s) {
    my i64 $x = 1;
}
BROCKEN
    my ( $decl, $wait, $post, $permit ) = $prog->statements->@*;
    isa_ok( $decl, ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    is( $decl->type, 'semaphore', 'declaration keeps the semaphore source type' );
    isa_ok( $decl->init, ['Brocken::Katsuro::AST::Expr::IntrinsicCall'] );
    is( $decl->init->name,     'semaphore_create', 'initializer names the semaphore intrinsic' );
    is( ref $decl->init->args, 'ARRAY',            'create keeps its count argument list' );
    is( $decl->init->args->@*, 1,                  'create keeps its count argument' );
    isa_ok( $wait, ['Brocken::Katsuro::AST::Expr::IntrinsicCall'] );
    is( $wait->name, 'semaphore_wait', 'wait stays an intrinsic call statement' );
    isa_ok( $post, ['Brocken::Katsuro::AST::Expr::IntrinsicCall'] );
    is( $post->name, 'semaphore_post', 'post stays an intrinsic call statement' );
    isa_ok( $permit,       ['Brocken::Katsuro::AST::Stmt::Permit'] );
    isa_ok( $permit->expr, ['Brocken::Katsuro::AST::Expr::Var'] );
    is( $permit->expr->name, 's', 'permit expression names the semaphore' );
    isa_ok( $permit->body, ['Brocken::Katsuro::AST::Stmt::Block'] );
    is( $permit->body->statements->@*, 1, 'permit block keeps its statements' );
    my $type_err = dies { $c->parse("my semaphore \$s;\n") };
    like( $type_err, qr/Expected variable name after 'my'/, 'semaphore is not a type without the shared-thread feature' );
    my $scope_err = dies { $c->parse("permit (\$s) { }\n") };
    like( $scope_err, qr/permit requires use feature 'brocken_shared_threads'/, 'permit is feature-gated' );
};
done_testing;
