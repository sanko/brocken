use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Lindsay::IR;
use Brocken::Katsuro::Platform;
use Test2::Tools::Brocken qw[run_exec temp_path];

sub find_function {
    my ( $mod, $name ) = @_;
    for my $f ( $mod->functions->@* ) {
        return $f if $f->name eq $name;
    }
    return undef;
}
sub find_struct_type {
    my ( $mod, $name ) = @_;
    for my $f ( $mod->functions->@* ) {
        for my $b ( $f->blocks->@* ) {
            for my $i ( $b->instructions->@* ) {
                next unless $i->isa('Brocken::Lindsay::IR::Instruction::GetElementPtr');
                my $bt = $i->base_type;
                next unless $bt->kind eq 'struct' && $bt->struct_name eq $name;
                return $bt;
            }
        }
    }
    return undef;
}
subtest 'Empty program produces empty module' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile('');
    isa_ok( $mod, ['Brocken::Lindsay::IR::Module'] );
    is( $mod->name, 'main' );
};
subtest 'Function with no body becomes declare' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile('sub foo() :returns(i64);');
    my $f   = find_function( $mod, 'foo' );
    ok( $f, 'found function foo' );
    is( $f->name,                   'foo' );
    is( $f->return_type->as_string, 'i64' );
    is( $f->params->@*,             2 );
    is( $f->params->[0]->name,      '%__heap_base' );
    is( $f->params->[1]->name,      '%__want' );
};
subtest 'Function with parameters' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
sub add(i64 $a, i64 $b) :returns(i64) {
    return 0;
}
BROCKEN
    my $f = find_function( $mod, 'add' );
    ok( $f, 'found function add' );
    is( $f->name,                         'add' );
    is( $f->return_type->as_string,       'i64' );
    is( $f->params->@*,                   4 );
    is( $f->params->[0]->type->as_string, 'ptr' );
    is( $f->params->[0]->name,            '%__heap_base' );
    is( $f->params->[1]->type->as_string, 'i64' );
    is( $f->params->[1]->name,            '%__want' );
    is( $f->params->[2]->type->as_string, 'i64' );
    is( $f->params->[2]->name,            '%a' );
    is( $f->params->[3]->type->as_string, 'i64' );
    is( $f->params->[3]->name,            '%b' );
};
subtest 'Return constant' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
sub f() :returns(i64) {
    return 42;
}
BROCKEN
    my $f = find_function( $mod, 'f' );
    ok( $f, 'found function f' );
    my $text = $f->as_string();
    like( $text, qr/ret\s+i64\s+42/, 'returns constant 42' );
};
subtest 'Variable declaration and assignment' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i64 $x = 10;
my i64 $y;
$y = 20;
exit $x;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/alloca\s+i64/,     'alloca for i64' );
    like( $text, qr/store\s+i64\s+10/, 'store initializer 10' );
    like( $text, qr/store\s+i64\s+20/, 'store assignment 20' );
    like( $text, qr/load\s+i64/,       'load before return' );
};
subtest 'Binary arithmetic with precedence' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i64 $r = 1 + 2 * 3;
exit $r;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/mul\s+i64\s+2,\s+3/, 'multiply first' );
    like( $text, qr/add\s+i64\s+1,/,     'then add' );
};
subtest 'If/else control flow' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i64 $x = 0;
if ($x) {
    $x = 1;
} else {
    $x = 2;
}
exit $x;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/br\s+i1/,     'conditional branch' );
    like( $text, qr/then_\d+:/,   'then label' );
    like( $text, qr/if_end_\d+:/, 'merge label' );
};
subtest 'While loop' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i64 $i = 0;
while ($i < 10) {
    $i = $i + 1;
}
exit $i;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/while_header_\d+:/, 'header label' );
    like( $text, qr/while_body_\d+:/,   'body label' );
    like( $text, qr/while_end_\d+:/,    'exit label' );
};
subtest 'Comparison operators' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i64 $a = 10;
my i64 $b = 20;
if ($a == $b) { exit 1; }
if ($a != $b) { exit 2; }
if ($a < $b)  { exit 3; }
if ($a > $b)  { exit 4; }
exit 0;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/icmp\s+eq/,  'icmp eq' );
    like( $text, qr/icmp\s+ne/,  'icmp ne' );
    like( $text, qr/icmp\s+slt/, 'icmp slt' );
    like( $text, qr/icmp\s+sgt/, 'icmp sgt' );
};
subtest 'Unary negation and logical not' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i64 $a = -5;
if (! $a) { exit 1; }
exit 0;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/neg\s+i64/, 'neg for negation' );
};
subtest 'Intrinsic calls' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my ptr $p = 0;
my ptr $q = Brocken::ptr_add($p, 16);
exit 0;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/add\s+ptr/, 'ptr_add lowered to add' );
};
subtest 'Bitwise intrinsics' => sub {
    for my $tc (
        [ band => 'and',  q{Brocken::band(3, 6)} ],
        [ bor  => 'or',   q{Brocken::bor(3, 6)} ],
        [ bxor => 'xor',  q{Brocken::bxor(3, 6)} ],
        [ shl  => 'shl',  q{Brocken::shl(3, 1)} ],
        [ shr  => 'lshr', q{Brocken::shr(6, 1)} ]
    ) {
        my ( $name, $op, $src ) = @$tc;
        my $c   = Brocken->new;
        my $mod = $c->compile("my i64 \$x = $src;\nexit \$x;\n");
        my $f   = find_function( $mod, '_BROCKEN_ENTRY' );
        ok( $f, "found entry function for $name" );
        my $text = $f->as_string();
        like( $text, qr/$op\s+/i, "$name lowered to $op" );
    }
};
subtest 'Syscall intrinsic' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i64 $ret = Brocken::syscall(0, 0, 0, 0);
exit 0;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/syscall\(/, 'syscall lowered to syscall IR' );
};
subtest 'Class field access via $self->field in method' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Point {
    field i64 $x;
    method get_x() :returns(i64) { return $self->x; }
}
BROCKEN
    my $f = find_function( $mod, 'Point::get_x' );
    ok( $f, 'found method Point::get_x' );
    is( $f->params->@*,                   3,     'three params (__heap_base, __want, $self)' );
    is( $f->params->[2]->type->as_string, 'ptr', '$self is ptr' );
    my $text = $f->as_string();
    like( $text, qr/getelementptr/, 'GEP for field access' );
    like( $text, qr/load\s+i64/,    'load i64 from field' );
};
subtest 'Auto-generated :reader method' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Point {
    field i64 $x :reader;
}
BROCKEN
    my $f = find_function( $mod, 'Point::x' );
    ok( $f, 'found auto-generated reader Point::x' );
    is( $f->return_type->as_string, 'i64', 'returns i64' );
    is( $f->params->@*,             3,     'three params (__heap_base, __want, $self)' );
};
subtest 'Auto-generated :writer method' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Point {
    field i64 $x :writer;
}
BROCKEN
    my $f = find_function( $mod, 'Point::set_x' );
    ok( $f, 'found auto-generated writer Point::set_x' );
    is( $f->return_type->as_string, 'ptr', 'returns ptr so writer calls can be chained' );
    is( $f->params->@*,             4,     'four params (__heap_base, __want, $self, $value)' );
    like( $f->as_string, qr/ret\s+ptr\s+%/, 'returns $self' );
};
subtest 'Field :accessor generates reader and writer' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Point {
    field i64 $x :accessor;
}
BROCKEN
    my $r = find_function( $mod, 'Point::x' );
    ok( $r, 'found generated reader Point::x' );
    is( $r->return_type->as_string, 'i64', 'reader returns i64' );
    my $w = find_function( $mod, 'Point::set_x' );
    ok( $w, 'found generated writer Point::set_x' );
    is( $w->return_type->as_string, 'ptr', 'writer returns ptr' );
};
subtest 'Custom accessor and param names' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Point {
    field i64 $_x :param(amount) :reader(get_x) :writer(write_x);
}
my ptr $p = Point->new(amount => 3);
exit $p->get_x();
BROCKEN
    ok( find_function( $mod,  'Point::get_x' ),   'reader is named get_x, not x' );
    ok( find_function( $mod,  'Point::write_x' ), 'writer is named write_x, not set__x' );
    ok( !find_function( $mod, 'Point::_x' ),      'no reader under the raw field name' );
    ok( !find_function( $mod, 'Point::set__x' ),  'no writer under the derived set_ name' );
    my $entry = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $entry, 'found entry function' );
};
subtest 'Underscore-stripped default names' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Point {
    field i64 $_coordinate :param :reader :writer;
}
my ptr $p = Point->new(coordinate => 5);
exit $p->coordinate();
BROCKEN
    ok( find_function( $mod,  'Point::coordinate' ),     'reader name has the leading underscore stripped' );
    ok( find_function( $mod,  'Point::set_coordinate' ), 'writer name is set_ plus the stripped name' );
    ok( !find_function( $mod, 'Point::_coordinate' ),    'no raw-name reader' );
    my $entry = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $entry, 'found entry function' );
};
subtest 'Field ||= default lowers to a false-check select' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Counter {
    field i64 $count :param ||= 3;
}
my ptr $a = Counter->new(count => 0);
exit 1;
BROCKEN
    my $f    = find_function( $mod, '_BROCKEN_ENTRY' );
    my $text = $f->as_string();
    like( $text, qr/icmp\s+eq\s+i64/,              'compares the supplied value to zero' );
    like( $text, qr/select\s+i1\s+%[^,]+, i64 3,/, 'selects between the default and the supplied value' );
};
subtest '//= on a ptr lowers to a null-check select' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my ptr $p;
my ptr $b = 100;
$p //= $b;
exit 0;
BROCKEN
    my $f    = find_function( $mod, '_BROCKEN_ENTRY' );
    my $text = $f->as_string();
    like( $text, qr/icmp\s+eq\s+ptr/,             'compares the pointer to null' );
    like( $text, qr/select\s+i1\s+%[^,]+, ptr %/, 'selects between the RHS pointer and the existing pointer' );
};
subtest '//= on a native scalar is a plain store' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i64 $x = 0;
$x //= 42;
exit $x;
BROCKEN
    my $f    = find_function( $mod, '_BROCKEN_ENTRY' );
    my $text = $f->as_string();
    like( $text, qr/store\s+i64\s+42/, 'stores the RHS' );
    unlike( $text, qr/select\s+i1\s+%[^,]+, i64 42/, 'the RHS never appears in a select' );
};
subtest '||= on a native scalar lowers to a zero-check select' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i64 $x = 0;
$x ||= 5;
exit $x;
BROCKEN
    my $f    = find_function( $mod, '_BROCKEN_ENTRY' );
    my $text = $f->as_string();
    like( $text, qr/icmp\s+eq\s+i64/,              'compares the scalar to zero' );
    like( $text, qr/select\s+i1\s+%[^,]+, i64 5,/, 'selects between the RHS and the existing scalar' );
};
subtest '//= on a dynamic slot lowers to a conditional owned store' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my Any $a;
my Any $b = 100;
$a //= $b;
exit 0;
BROCKEN
    my $f    = find_function( $mod, '_BROCKEN_ENTRY' );
    my $text = $f->as_string();

    # A box needs a conditional incref, which a select cannot express: the store is guarded by a branch instead.
    like( $text, qr/br\s+i1\s+%[^,]+,\s+label/, 'branches on whether the slot is absent' );
    unlike( $text, qr/select\s+i1\s+%[^,]+, dynamic/, 'never selects a dynamic replacement into the slot' );
    like( $text, qr/incref\s+dynamic/, 'takes a reference to the replacement' );
    like( $text, qr/decref\s+dynamic/, 'releases the displaced value' );
};
subtest '||= on a dynamic slot also lowers to a conditional owned store' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my Any $a = 1;
my Any $b = 2;
$a ||= $b;
exit 0;
BROCKEN
    my $f    = find_function( $mod, '_BROCKEN_ENTRY' );
    my $text = $f->as_string();
    like( $text, qr/br\s+i1\s+%[^,]+,\s+label/, 'a dynamic ||= also branches' );
    unlike( $text, qr/select\s+i1\s+%[^,]+, dynamic/, 'a dynamic ||= never selects a box' );
};
subtest '// in expression position lowers to a defined-check select' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my ptr $a;
my ptr $b;
my ptr $c = $a // $b;
exit 0;
BROCKEN
    my $f    = find_function( $mod, '_BROCKEN_ENTRY' );
    my $text = $f->as_string();
    like $text, qr/icmp\s+eq\s+ptr/, 'compares the left operand to null';
    like $text, qr/select\s+i1/,     'selects the right operand when it is null';
};
subtest 'Multiple ADJUST blocks lower in declaration order' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Counter {
    field i64 $count;
    ADJUST { if ($count < 1) { $count = 1; } }
    ADJUST { if ($count > 100) { $count = 100; } }
}
BROCKEN
    my $f = find_function( $mod, 'Counter::ADJUST' );
    ok( $f, 'found ADJUST function' );
    my $text = $f->as_string();
    my $i_lo = index( $text, 'store i64 1, ptr' );
    my $i_hi = index( $text, 'store i64 100, ptr' );
    ok( $i_lo >= 0,    'first ADJUST stores its clamp' );
    ok( $i_hi > $i_lo, 'second ADJUST stores after the first (declaration order)' );
    like( $text, qr/icmp\s+slt\s+i64/, 'first ADJUST comparison present' );
    like( $text, qr/icmp\s+sgt\s+i64/, 'second ADJUST comparison present' );
};
subtest 'DESTROY lowers to a Class::DESTROY that chains to the ancestor' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Base {
    field i64 $n;
    DESTROY { $n = 1; }
}
class Leaf :isa(Base) {
    DESTROY { }
}
BROCKEN
    my $base = find_function( $mod, 'Base::DESTROY' );
    ok( $base, 'found Base::DESTROY' );
    my $leaf = find_function( $mod, 'Leaf::DESTROY' );
    ok( $leaf, 'found Leaf::DESTROY' );
    like( $leaf->as_string(), qr/call.*Base::DESTROY/, 'the derived destructor calls the ancestor destructor' );
};
subtest 'Named constructor with fields' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Point {
    field i64 $x;
}
my ptr $p = Point->new(x => 42);
exit $p->x;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/bump_alloc/,    'allocates object via bump_alloc' );
    like( $text, qr/getelementptr/, 'GEP for field access' );
    like( $text, qr/store/,         'stores field value' );
};
subtest 'ADJUST block' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Point {
    field i64 $x;
    ADJUST {
        if ($x < 0) { $x = 0; }
    }
}
BROCKEN
    my $f = find_function( $mod, 'Point::ADJUST' );
    ok( $f, 'found ADJUST function' );
    is( $f->params->@*,                   3,     'three params (__heap_base, __want, $self)' );
    is( $f->params->[2]->type->as_string, 'ptr', '$self is ptr' );
    my $text = $f->as_string();
    like( $text, qr/icmp/, 'comparison in ADJUST' );
};
subtest 'Method declaration with params and return type' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Counter {
    field i64 $count;
    method add(i64 $n) :returns(i64) { $count = $count + $n; return $count; }
}
BROCKEN
    my $f = find_function( $mod, 'Counter::add' );
    ok( $f, 'found method Counter::add' );
    is( $f->return_type->as_string,       'i64', 'returns i64' );
    is( $f->params->@*,                   4,     'four params (__heap_base, __want, $self, $n)' );
    is( $f->params->[2]->type->as_string, 'ptr', '$self is ptr' );
    is( $f->params->[3]->type->as_string, 'i64', '$n is i64' );
    my $text = $f->as_string();
    like( $text, qr/alloca/,    'has alloca for $n' );
    like( $text, qr/add\s+i64/, 'arithmetic on $count' );
};
subtest 'Function calls' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
sub helper() :returns(i64) {
    return 42;
}
exit helper();
BROCKEN
    is( $mod->functions->@*, 352,
        '352 functions (338 Brocken::Runtime helpers -- including GC/RC/alloc, 18 array, 3 list, 21 hash, 26 string, 1 byte-program regex matcher, 1 compiled-regex matcher, 1 match-variable reader, 1 regex substitution helper, 1 compiled-regex substitution helper, 3 wide-integer stringifiers, 1 wide-box constructor, 1 dynamic neg helper, 1 wide-unbox helper, 1 wide-shift helper, 10 sprintf, 11 caller/backtrace, 6 SJLJ exception helpers, 19 native unwind helpers, 14 native SEH helpers, 3 closure helpers, 12 process-state helpers, 18 channel helpers, 3 shared-heap accessors, 10 shared-heap lock/attach/seed helpers, 3 shared-thread state/release helpers, 1 diagnostic thread-tag helper, 8 guarded mutation wrappers and 10 Pod6 runtime-table helpers -- + 12 Affix declarations + helper + _BROCKEN_ENTRY)'
    );
    my $text = $mod->as_string();
    like( $text, qr/call\s+i64\s+\@helper/, 'call to helper' );
};
subtest 'Omitted trailing parameters are filled with their defaults at the call site' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
sub add(i64 $a = 3, i64 $b = 4) :returns(i64) {
    return $a + $b;
}
exit add();
BROCKEN
    my $text = $mod->as_string();
    like( $text, qr/call\s+i64\s+\@add\s*\([^)]*i64\s+3[^)]*i64\s+4/, 'both defaults materialised as literal i64 args' );
};
subtest 'Full pipeline: lex -> parse -> lower' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
sub factorial(i64 $n) :returns(i64) {
    my i64 $result = 1;
    my i64 $i = 1;
    while ($i <= $n) {
        $result = $result * $i;
        $i = $i + 1;
    }
    return $result;
}
BROCKEN
    my $f = find_function( $mod, 'factorial' );
    ok( $f, 'found function factorial' );
    is( $f->name,                         'factorial' );
    is( $f->params->@*,                   3 );
    is( $f->params->[0]->type->as_string, 'ptr' );
    is( $f->params->[0]->name,            '%__heap_base' );
    is( $f->params->[1]->type->as_string, 'i64' );
    is( $f->params->[1]->name,            '%__want' );
    is( $f->params->[2]->type->as_string, 'i64' );
    is( $f->params->[2]->name,            '%n' );
    my $text = $f->as_string();
    like( $text, qr/define\s+i64\s+\@factorial/, 'define factorial' );
    like( $text, qr/alloca/,                     'has allocas' );
    like( $text, qr/while_header_\d+:/,          'loop header' );
    like( $text, qr/icmp\s+sle/,                 '<= comparison' );
    like( $text, qr/mul\s+i64/,                  'multiply' );
};
subtest 'Standalone field access as expression statement' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Point {
    field i64 $x :param;
}
my ptr $p = Point->new(x => 42);
$p->x;
exit $p->x;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/getelementptr/, 'GEP for field access' );
    like( $text, qr/load\s+i64/,    'load i64 from field' );
};
subtest 'Complex expression field access (function returning class)' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class Point {
    field i64 $x :param;
}
sub make() :returns(Point) {
    return Point->new(x => 42);
}
exit make()->x;
BROCKEN
    my $make = find_function( $mod, 'make' );
    ok( $make, 'found function make' );
    is( $make->params->@*,             2,     'make takes two params (__heap_base, __want)' );
    is( $make->return_type->as_string, 'ptr', 'make returns ptr' );
    my $entry = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $entry, 'found entry function' );
    my $text = $entry->as_string();
    like( $text, qr/call\s+ptr\s+\@make/, 'call to make' );
    like( $text, qr/getelementptr/,       'GEP for field access' );
    like( $text, qr/load\s+i64/,          'load i64 from field' );
};

# Subtest: Array declaration and element read
subtest 'Array declaration and element read' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my [i64; 10] @arr;
exit @arr[3];
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/alloca\s+i64,\s+i64\s+10/, 'alloca with count 10' );
    like( $text, qr/getelementptr\s+i64/,      'GEP with i64 base type' );
    like( $text, qr/load\s+i64/,               'load i64 from element' );
};

# Subtest: Array element write
subtest 'Array element write' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my [i64; 5] @arr;
@arr[2] = 42;
exit @arr[2];
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/alloca\s+i64,\s+i64\s+5/, 'alloca with count 5' );
    like( $text, qr/store\s+i64\s+42/,        'store to array element' );
    like( $text, qr/getelementptr\s+i64/,     'GEP for array access' );
};
subtest 'Top-level code becomes entry function' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i64 $x = 10;
my i64 $y = 20;
exit $x + $y;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'entry function created from top-level code' );
    is( $f->return_type->as_string, 'i64', 'entry returns i64' );
    ok( $f->params->@* > 0, 'entry has heap_base param' );
    my $text = $f->as_string();
    like( $text, qr/alloca\s+i64/,     'alloca in entry' );
    like( $text, qr/store\s+i64\s+10/, 'store 10 in entry' );
    like( $text, qr/store\s+i64\s+20/, 'store 20 in entry' );
    like( $text, qr/add\s+i64/,        'add in entry' );
    like( $text, qr/ret\s+i64/,        'return in entry' );
};
subtest 'Top-level code with array' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my [i64; 3] @arr;
@arr[0] = 10;
@arr[1] = 20;
exit @arr[0] + @arr[1];
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'entry function with array' );
    my $text = $f->as_string();
    like( $text, qr/alloca\s+i64,\s+i64\s+3/, 'alloca with count 3' );
    like( $text, qr/getelementptr\s+i64/,     'GEP for array access' );
    like( $text, qr/ret\s+i64/,               'return in entry' );
};
subtest 'int type lowers to i64' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my int $x = 42;
exit $x;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry' );
    my $text = $f->as_string();
    like( $text, qr/alloca\s+i64/,     'int variable is i64 alloca' );
    like( $text, qr/store\s+i64\s+42/, 'int store as i64' );
    like( $text, qr/load\s+i64/,       'load i64' );
    like( $text, qr/ret\s+i64/,        'return i64' );
};
subtest 'bool type lowers to i1' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my bool $flag = 1;
exit 0;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry' );
    my $text = $f->as_string();
    like( $text, qr/alloca\s+i1/, 'bool variable is i1 alloca' );
};
subtest 'u64 type variable' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
sub f() :returns(u64) {
    my u64 $x = 100;
    return $x;
}
BROCKEN
    my $f = find_function( $mod, 'f' );
    ok( $f, 'found function f' );
    my $text = $f->as_string();
    like( $text, qr/alloca\s+u64/,      'u64 variable is u64 alloca' );
    like( $text, qr/store\s+i64\s+100/, 'u64 store as i64 (literal)' );
    like( $text, qr/load\s+u64/,        'load u64' );
    like( $text, qr/ret\s+u64/,         'return u64' );
};
subtest 'u8 and u16 type variables' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my u8 $a = 10;
my u16 $b = 20;
exit 0;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry' );
    my $text = $f->as_string();
    like( $text, qr/alloca\s+u8/,  'u8 variable is u8 alloca' );
    like( $text, qr/alloca\s+u16/, 'u16 variable is u16 alloca' );
};
subtest 'u32 type variable' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my u32 $x = 50;
exit 0;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry' );
    my $text = $f->as_string();
    like( $text, qr/alloca\s+u32/, 'u32 variable is u32 alloca' );
};
subtest 'Int alias (capital I) lowers to i64' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my Int $x = 7;
exit $x;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry' );
    my $text = $f->as_string();
    like( $text, qr/alloca\s+i64/, 'Int variable is i64 alloca' );
};
subtest 'Bool alias (capital B) lowers to i1' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my Bool $flag = 1;
exit 0;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry' );
    my $text = $f->as_string();
    like( $text, qr/alloca\s+i1/, 'Bool variable is i1 alloca' );
};
subtest 'unsigned widening emits zext' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my u8 $small = 200;
my i64 $big = $small;
exit $big;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry' );
    my $text = $f->as_string();
    like( $text, qr/zext\s+u8/, 'unsigned widening uses zext' );
};
subtest 'bool widening emits zext (not sext)' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my bool $flag = 1;
exit $flag;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry' );
    my $text = $f->as_string();
    like( $text, qr/zext\s+i1/, 'bool widening uses zext (not sext)' );
    unlike( $text, qr/sext\s+i1/, 'bool widening does NOT use sext' );
};
subtest 'Shift operators << and >>' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i64 $a = 1 << 3;
my i64 $b = 8 >> 1;
my u32 $c = 16;
my u32 $d = 32 >> 2;
my u64 $e = $c >> 1;
exit $a + $b + $d + $e;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/shl\s+i64/,  '1 << 3 emits shl' );
    like( $text, qr/ashr\s+i64/, 'signed >> emits ashr' );
    like( $text, qr/lshr\s+u32/, 'unsigned >> emits lshr' );
};
subtest 'signed widening emits sext' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i8 $small = -5;
my i64 $big = $small;
exit $big;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry' );
    my $text = $f->as_string();
    like( $text, qr/sext\s+i8/, 'signed widening uses sext' );
};

# === Error message position tests ===
subtest 'Undefined variable error includes position' => sub {
    my $c = Brocken->new;
    eval { $c->compile( 'my i64 $x = $undefined;', 'test.br' ) };
    ok( $@, 'undefined variable error thrown' );
    like( $@, qr/test\.br/,  'error mentions filename' );
    like( $@, qr/line 1/,    'error mentions line' );
    like( $@, qr/undefined/, 'error mentions variable name' );
};
subtest 'Undefined function error includes position' => sub {
    my $c = Brocken->new;
    eval { $c->compile( 'my i64 $x = nonexistent();', 'test.br' ) };
    ok( $@, 'undefined function error thrown' );
    like( $@, qr/test\.br/,    'error mentions filename' );
    like( $@, qr/line 1/,      'error mentions line' );
    like( $@, qr/nonexistent/, 'error mentions function name' );
};
subtest 'Undefined array variable error includes position' => sub {
    my $c = Brocken->new;
    eval { $c->compile( 'my i64 $x = $bad[0];', 'test.br' ) };
    ok( $@, 'undefined array variable error thrown' );
    like( $@, qr/test\.br/, 'error mentions filename' );
    like( $@, qr/line 1/,   'error mentions line' );
};
subtest 'Unknown class error includes position' => sub {
    my $c = Brocken->new;
    eval { $c->compile( 'my ptr $p = Nonexistent->new();', 'test.br' ) };
    ok( $@, 'unknown class error thrown' );
    like( $@, qr/test\.br/,    'error mentions filename' );
    like( $@, qr/line 1/,      'error mentions line' );
    like( $@, qr/Nonexistent/, 'error mentions class name' );
};
subtest 'syscall_by_name resolves to correct syscall number' => sub {
    my $platform = Brocken::Katsuro::Platform::parse();
    my $exit_num = $platform->syscall('exit');
    skip 'Platform does not resolve syscall names', 3 unless defined $exit_num;
    my $c   = Brocken->new;
    my $mod = $c->compile( <<'BROCKEN', 'test.br', $platform );
sub foo() :returns(i64) {
    return Brocken::syscall_by_name("exit", 42);
}
BROCKEN
    my $f = find_function( $mod, 'foo' );
    ok( $f, 'found function foo' );
    my $ir = $f->as_string;
    like( $ir, qr/syscall\(i64 \Q$exit_num\E/, "syscall_by_name(\"exit\") resolves to $exit_num" );
    like( $ir, qr/i64 42/,                     'syscall arguments are preserved' );
};
subtest 'syscall_by_name errors without platform' => sub {
    my $c = Brocken->new;
    eval { $c->compile( 'exit Brocken::syscall_by_name("exit", 0);', 'test.br' ) };
    ok( $@, 'error thrown without platform' );
    like( $@, qr/platform/, 'error mentions platform' );
};
subtest 'syscall_by_name errors on unknown syscall name' => sub {
    my $platform = Brocken::Katsuro::Platform::parse();
    my $c        = Brocken->new;
    eval { $c->compile( 'exit Brocken::syscall_by_name("nonexistent", 0);', 'test.br', $platform ) };
    ok( $@, 'error thrown for unknown syscall name' );
    like( $@, qr/nonexistent/, 'error mentions unknown name' );
};
subtest 'syscall_by_name errors on non-string first argument' => sub {
    my $platform = Brocken::Katsuro::Platform::parse();
    my $c        = Brocken->new;
    eval { $c->compile( 'exit Brocken::syscall_by_name(42, 0);', 'test.br', $platform ) };
    ok( $@, 'error thrown for non-string argument' );
    like( $@, qr/string/, 'error mentions string literal requirement' );
};
subtest 'Affix declaration produces call to the foreign symbol' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
sub write(i64 $fd, i64 $buffer, i64 $length) :returns(i64) :affix(libc());
sub foo() :returns(i64) {
    return write(1, 0, 6);
}
BROCKEN
    my $f = find_function( $mod, 'foo' );
    ok( $f, 'found function foo' );
    my $ir = $f->as_string;
    like( $ir, qr/call\s+i64\s+\@write/, 'typed declaration produces call to @write' );
    like( $ir, qr/i64\s+1/,              'first arg (fd=1) preserved' );
    like( $ir, qr/i64\s+6/,              'third arg (count=6) preserved' );
    like( $ir, qr/cap_violation/,        'foreign call site enforces CAP_FFI' );

    my $extern = find_function( $mod, 'write' );
    ok( $extern->is_foreign, 'declaration is marked foreign' );
    is( $extern->foreign_library, 'libc', 'library travels into the IR' );
    is( scalar $extern->params->@*, 3, 'foreign ABI has no hidden Brocken parameters' );
    is( $extern->params->[0]->name, '%fd', 'first foreign parameter is the declared one' );
};
subtest 'Affix declaration can rename the foreign symbol' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
sub absolute(i64 $value) :returns(i64) :affix(libc(), 'abs');
sub foo() :returns(i64) {
    return absolute(0 - 42);
}
BROCKEN
    my $ir = find_function( $mod, 'foo' )->as_string;
    like( $ir, qr/call\s+i64\s+\@abs/, 'renamed declaration calls the C symbol' );
    unlike( $ir, qr/\@absolute/,       'source name is not emitted as a symbol' );

    my $extern = find_function( $mod, 'abs' );
    ok( $extern, 'IR function carries the foreign symbol' );
    is( $extern->foreign_library, 'libc', 'renamed binding keeps its library' );
    ok( !find_function( $mod, 'absolute' ), 'source name is not a separate IR symbol' );
};
subtest 'Affix declaration keeps the f64 ABI' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
sub power(f64 $base, f64 $exponent) :returns(f64) :affix(libm(), 'pow');
sub foo() :returns(f64) {
    return power(2.0, 8.0);
}
BROCKEN
    my $ir = find_function( $mod, 'foo' )->as_string;
    like( $ir, qr/call\s+f64\s+\@pow/, 'libm binding keeps an f64 return' );
    like( $ir, qr/f64\s+2(?:\.0+)?\b/,  'f64 argument preserved' );
    is( find_function( $mod, 'pow' )->foreign_library, 'libm', 'libm library recorded on the IR function' );
};
subtest 'Brocken::libc is removed' => sub {
    my $c = Brocken->new;
    eval { $c->compile( 'exit Brocken::libc("abs", 1);', 'test.br' ) };
    ok( $@, 'error thrown for the removed intrinsic' );
    like( $@, qr/replaced by an Affix-style declaration/, 'diagnostic points at the replacement' );
};
subtest 'Affix declaration validation' => sub {
    my $c = Brocken->new;
    eval { $c->compile( 'sub abs(i64 $v) :returns(i64) :affix(libc()) { return $v; }', 'test.br' ) };
    like( $@, qr/cannot have a body/, 'a foreign declaration cannot also define a body' );

    eval { $c->compile( 'sub abs(i64 $v) :affix(libc());', 'test.br' ) };
    like( $@, qr/explicit :returns type/, 'a foreign declaration needs an explicit return type' );

    eval { $c->compile( 'sub abs(i64 $v) :returns(i64, i64) :affix(libc());', 'test.br' ) };
    like( $@, qr/explicit :returns type/, 'tuple returns are rejected on foreign declarations' );

    eval { $c->compile( 'sub abs :returns(i64) :affix(libc());', 'test.br' ) };
    like( $@, qr/cannot be variadic/, 'a foreign declaration needs a fixed signature' );

    eval {
        $c->compile(
            'sub abs(i64 $v) :returns(i64) :affix(libc()); sub abs(i64 $v) :returns(i64) :affix(libc());',
            'test.br'
        );
    };
    like( $@, qr/declared more than once/, 'duplicate foreign declarations are rejected' );

    eval { $c->compile( 'sub abs(i64 $v) :returns(i64) :affix(libc()) :affix(libc());', 'test.br' ) };
    like( $@, qr/must appear exactly once/, 'exactly one affix annotation is required' );
};
subtest 'Mixed-signedness comparison widens operands (u8 vs i8)' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
use feature 'brocken_native_types';
my u8 $a = 227;
my i8 $b = -73;
if ($a > $b) {
    exit 1;
}
exit 0;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/zext\s+i8\s+.*\s+to\s+u32/, 'LHS (u8) zero-extended to u32' );
    like( $text, qr/zext\s+i8\s+.*\s+to\s+u32/, 'RHS (i8) zero-extended to u32 (both zext for unsigned LHS)' );
    like( $text, qr/icmp\s+ugt\s+u32/,          'icmp uses u32 type' );
};
subtest 'Mixed-signedness comparison widens operands (i8 vs u8, signed LHS)' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
use feature 'brocken_native_types';
my i8 $a = -1;
my u8 $b = 0;
if ($a < $b) {
    exit 1;
}
exit 0;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/sext\s+i8\s+.*\s+to\s+i32/, 'LHS (i8) sign-extended to i32' );
    like( $text, qr/sext\s+i8\s+.*\s+to\s+i32/, 'RHS (u8) sign-extended to i32' );
    like( $text, qr/icmp\s+slt\s+i32/,          'icmp uses i32 type with signed predicate' );
};
subtest 'Mixed-width signed/unsigned promotion lands at the target width' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
use feature 'brocken_native_types';
my i8 $a = -61;
my u16 $b = 65509;
exit $a >= $b ? 1 : 0;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();

    # The two subtests above are the equal-width case. When the widths differ the promotion runs first and picks sext
    # from the *source* signedness, so the narrower signed operand used to be sign-extended straight into an unsigned
    # type. The backends size an extension from its source operand and sign-extend all the way out to 32 bits, so the
    # sign survived into an unsigned comparison and 0xFFFFFFC3 was compared against 65509. Reaching the target width as
    # a signed value and then zero-extending it is the value the unsigned type holds.
    like( $text, qr/sext\s+i8\s+\S+\s+to\s+i16/,  'narrower signed operand reaches the target width as a signed value' );
    like( $text, qr/zext\s+i16\s+\S+\s+to\s+u16/, 'then lands in the unsigned type with the bits above it cleared' );
    like( $text, qr/icmp\s+uge\s+u16/,            'comparison is unsigned at u16' );
};

# The assertions above cannot tell whether the register ends up holding 0x0000FFC3 or 0xFFFFFFC3, so every case is also
# executed. The narrower signed operand is reinterpreted at the wider unsigned width before the compare.
subtest 'Mixed-width signed/unsigned comparisons agree with the widened values' => sub {
    my $host = Brocken->new;

    # [ lhs type, lhs value, rhs type, rhs value, operator, expected exit ]
    my @cases = (
        [ 'i8',  -61, 'u16', 65509,                '>=', 0 ],
        [ 'i8',  -61, 'u16', 65509,                '<',  1 ],
        [ 'i8',  -61, 'u16', 65475,                '==', 1 ],
        [ 'i8',  -1,  'u16', 65535,                '>=', 1 ],
        [ 'i8',  100, 'u16', 100,                  '==', 1 ],
        [ 'i8',  127, 'u16', 32767,                '<',  1 ],
        [ 'i16', -1,  'u32', 4294967295,           '==', 1 ],
        [ 'i16', -2,  'u32', 4294967294,           '<',  0 ],
        [ 'i8',  -61, 'u32', 4294967235,           '==', 1 ],
        [ 'i32', -1,  'u64', 18446744073709551615, '>=', 1 ],
        [ 'i8',  -1,  'u8',  255,                  '>=', 1 ]
    );
    for my $case (@cases) {
        my ( $lt, $lv, $rt, $rv, $op, $want ) = @$case;
        my $label = "$lt $lv $op $rt $rv";
        my $src   = "my $lt \$a = $lv; my $rt \$b = $rv; exit \$a $op \$b ? 1 : 0;";
        my $mod   = eval { $host->compile($src) };
        if ($@) { fail("$label: compile died: $@"); next }
        my $file = temp_path('mixedwidth') . $host->ext;
        $host->linker->write_executable( $file, $host->codegen->emit_functions( $mod->functions ), $host->platform );
        run_exec( $file, expected_exit => $want, platform => $host->platform, name => "$label exits $want" );
    }
};
subtest 'Bool negation promotes i1 to i8' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my bool $b = true;
my i64 $v = -$b;
exit $v;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/zext\s+i1\s+.*\s+to\s+i8/, 'bool promoted from i1 to i8 before neg' );
    like( $text, qr/neg\s+i8/,                 'neg operates on i8, not i1' );
};
subtest 'i1 negation double-negate preserves value' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
my i1 $b = true;
$b = -$b;
$b = -$b;
exit $b;
BROCKEN
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/neg\s+i8/,           'first neg on i8' );
    like( $text, qr/and\s+i8\s+.*,\s+1/, 'result masked to 1-bit for i1 storage' );
};
subtest 'bool handed a non-boolean value is promoted to Any and warns' => sub {
    my $c = Brocken->new;
    my @warnings;
    my $mod;
    {
        local $SIG{__WARN__} = sub { push @warnings, $_[0] };
        $mod = $c->compile(<<'BROCKEN');
my bool $b = false;
$b = $b || -26;
exit $b;
BROCKEN
    }
    my $f = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found entry function' );
    my $text = $f->as_string();
    like( $text, qr/alloca dynamic/, 'a promoted bool is stored in a dynamic slot' );
    ok( scalar( grep {/promoting it to Any/} @warnings ), 'the promotion is reported to the user' ) or diag "warnings: @warnings";
};
subtest 'Role members flatten into the consuming class' => sub {
    my $mod = Brocken->new->compile(<<'BROCKEN');
role Counter {
    field i64 $start :param :reader;
    method base_value() :returns(i64) { return $start; }
}
class Widget {
    field i64 $own :param :reader;
    adjoin Counter;
    method total() :returns(i64) { return $own + $start; }
}
BROCKEN
    ok( find_function( $mod, 'Widget::base_value' ), 'the role method is now a class method' );
    ok( find_function( $mod, 'Widget::total' ),      'the class method is still present' );
    ok( find_function( $mod, 'Widget::start' ),      'the role field generated its reader on the class' );
    ok( !( grep { $_->name =~ /^Counter::/ } $mod->functions->@* ), 'no Role::method symbol is emitted' );

    my $st = find_struct_type( $mod, 'Widget' );
    ok( $st, 'found the flattened Widget struct' );
    is( [$st->field_names->@*], [qw[own start]], 'class field comes before role field' );
    is( $st->field_offset(0), 8,  'class field starts after the header' );
    is( $st->field_offset(1), 16, 'role field follows it' );
    ok( !find_struct_type( $mod, 'Counter' ), 'a role has no struct layout' );
};
subtest 'One role can flatten into several classes' => sub {
    my $mod = Brocken->new->compile(<<'BROCKEN');
role Shared {
    method ping() :returns(i64) { return 1; }
}
class A { adjoin Shared; }
class B { adjoin Shared; }
BROCKEN
    ok( find_function( $mod, 'A::ping' ), 'A got the role method' );
    ok( find_function( $mod, 'B::ping' ), 'B got the same role method' );
    ok( !( grep { $_->name =~ /^Shared::/ } $mod->functions->@* ), 'the role still has no symbol of its own' );
};
subtest 'Requirements accept generated and inherited methods' => sub {
    my $gen = Brocken->new->compile(<<'BROCKEN');
role Named {
    requires label() :returns(i64);
}
class Tagged {
    adjoin Named;
    field i64 $label :reader = 9;
}
BROCKEN
    ok( find_function( $gen, 'Tagged::label' ), 'the generated reader satisfies the requirement' );

    my $inherited = Brocken->new->compile(<<'BROCKEN');
role Named {
    requires label() :returns(i64);
}
class Base {
    method label() :returns(i64) { return 5; }
}
class Derived :isa(Base) {
    adjoin Named;
}
BROCKEN
    ok( find_function( $inherited, 'Base::label' ), 'the inherited method remains on the parent' );
};
subtest 'A forward role does not clobber its definition' => sub {
    my $mod = Brocken->new->compile(<<'BROCKEN');
role Later;
role Later { method here() :returns(i64) { return 1; } }
class C { adjoin Later; }
BROCKEN
    ok( find_function( $mod, 'C::here' ), 'the definition after the forward declaration is flattened' );
};
subtest 'A forward class declaration does not clobber a definition' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
class P;
class P { field i64 $x :param :reader; }
my ptr $p = P->new(7);
exit $p->x();
BROCKEN
    ok( find_function( $mod, 'P::x' ), 'the definition after the forward declaration registers its reader' );
    my $c2   = Brocken->new;
    my $mod2 = $c2->compile(<<'BROCKEN');
class Q { field i64 $y :param :reader; }
class Q;
my ptr $q = Q->new(8);
exit $q->y();
BROCKEN
    ok( find_function( $mod2, 'Q::y' ), 'a forward declaration after the definition keeps the field' );
};
subtest 'A float assigned to a 128-bit slot builds both words' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
use feature 'brocken_native_types';
my f64 $f = 18446744073709551616.0;
my u128 $v = $f;
say($v);
BROCKEN
    my $f    = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $f, 'found the top-level entry function' );
    my $text = $f->as_string;
    like( $text, qr/build_i128/, 'nonconstant float-to-u128 rebuilds a wide pair' );
    like( $text, qr/fptosi/,     'the pair is built from truncated float words' );
};
subtest 'once and permit lower to distinct intrinsics with hidden cleanup' => sub {
    my $c   = Brocken->new;
    my $mod = $c->compile(<<'BROCKEN');
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my once $o = Brocken::once_create();
my semaphore $s = Brocken::semaphore_create(1);
once ($o) {
    say('initialized');
}
permit ($s) {
    say('permitted');
}
BROCKEN
    my $entry = find_function( $mod, '_BROCKEN_ENTRY' );
    ok( $entry, 'found the top-level entry function' );
    my $text = $entry->as_string;
    like( $text, qr/alloca ptr[^\n]*type="once"/,      'once variable keeps its source type' );
    like( $text, qr/alloca ptr[^\n]*type="semaphore"/, 'semaphore variable keeps its source type' );
    like( $text, qr/\bonce_create\b/,                  'once has a distinct create opcode' );
    like( $text, qr/once_enter ptr /,                  'once enter carries the typed handle' );
    like( $text, qr/once_finish ptr /,                 'once finish publishes through the typed handle' );
    like( $text, qr/\bsemaphore_create\b/,             'semaphore has a distinct create opcode' );
    like( $text, qr/semaphore_wait ptr /,              'semaphore wait carries the typed handle' );
    like( $text, qr/semaphore_post ptr /,              'semaphore post carries the typed handle' );
    like( $text, qr/__bkn_once_status_0/,              'once claim token is a hidden local' );
    like( $text, qr/__bkn_once_failed_0/,              'once failure flag is a hidden local' );
    like( $text, qr/__bkn_once_error_0/,               'once saved exception is a hidden local' );
    like( $text, qr/try_body_\d+:/,                    'both scopes install hidden try bodies' );
    like( $text, qr/catch_\d+:/,                       'once installs a hidden catch path' );
    like( $text, qr/finally_\d+:/,                     'both scopes install hidden finalizers' );
    my $caps = () = $text =~ /and i64 %\d+, 32/g;
    cmp_ok( $caps, '>=', 5, 'once and every semaphore operation check CAP_SHARED_THREADS' );
};
done_testing;
