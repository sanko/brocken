use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[answers executable_targets];

# Flattened roles use the ordinary class layout and constructor, which are native-only in the same way as the
# inheritance suite.
my @native = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

subtest 'role fields and methods behave like class members' => sub {
    answers(
        <<'BROCKEN',
role Counter {
    field i64 $start :param :reader;
    method plus() :returns(i64) { return $start + 5; }
}
class Widget {
    field i64 $own :param :reader;
    adjoin Counter;
    method total() :returns(i64) { return $own + $start; }
}
my ptr $w = Widget->new(own => 10, start => 1);
exit $w->total() + $w->plus();
BROCKEN
        17,
        'role field and role method are available on the consumer',
        targets => [@native]
    );
};
subtest 'nested roles are flattened once in a diamond' => sub {
    answers(
        <<'BROCKEN',
role Base {
    field i64 $n :param :reader;
}
role Left {
    adjoin Base;
    method left() :returns(i64) { return $n + 1; }
}
role Right {
    adjoin Base;
    method right() :returns(i64) { return $n + 2; }
}
class Both {
    adjoin Left;
    adjoin Right;
}
my ptr $b = Both->new(n => 10);
exit $b->left() * 10 + $b->right();
BROCKEN
        122,
        'the shared base role contributes its field once',
        targets => [@native]
    );
};
subtest 'a generated accessor satisfies requires' => sub {
    answers(
        <<'BROCKEN',
role Sized {
    requires size() :returns(i64);
}
class Box {
    adjoin Sized;
    field i64 $size :reader = 7;
}
my ptr $b = Box->new();
exit $b->size();
BROCKEN
        7,
        'requirement checking happens after accessors are generated',
        targets => [@native]
    );
};
subtest 'an inherited method satisfies requires' => sub {
    answers(
        <<'BROCKEN',
role Greeter {
    requires greet() :returns(i64);
}
class Base {
    method greet() :returns(i64) { return 4; }
}
class Child :isa(Base) {
    adjoin Greeter;
}
my ptr $c = Child->new();
exit $c->greet();
BROCKEN
        4,
        'requirement checking walks the ancestor chain',
        targets => [@native]
    );
};
subtest 'a pinned role requirement checks the signature' => sub {
    my $ok = eval {
        Brocken->new->compile(<<'BROCKEN');
role Comparable {
    requires compare(i64 $other) :returns(i64);
}
class Number {
    adjoin Comparable;
    method compare(i64 $other) :returns(i64) { return $other + 1; }
}
BROCKEN
        1;
    };
    ok( $ok, 'a matching signature compiles' ) or diag $@;

    my $bad = eval {
        Brocken->new->compile(<<'BROCKEN');
role Comparable {
    requires compare(i64 $other) :returns(i64);
}
class Number {
    adjoin Comparable;
    method compare(i64 $a, i64 $b) :returns(i64) { return $a + $b; }
}
BROCKEN
        1;
    };
    ok( !$bad, 'a wrong arity is rejected' );
    like( $@, qr/expects 1 argument\(s\), got 2/, 'the diagnostic names both arities' );
};
subtest 'role composition errors' => sub {
    my @cases = (
        [
            'unknown role',
            'class C { adjoin Nope; }',
            qr/Unknown role 'Nope'/
        ],
        [
            'duplicate field',
            'role R { field i64 $x; } class C { adjoin R; field i64 $x; }',
            qr/duplicate field 'x'/
        ],
        [
            'duplicate method',
            'role R { method m() :returns(i64) { return 1; } } class C { adjoin R; method m() :returns(i64) { return 2; } }',
            qr/duplicate method 'm'/
        ],
        [
            'generated accessor conflict',
            'role R { field i64 $x :reader; } class C { adjoin R; method x() :returns(i64) { return 1; } }',
            qr/conflicting method 'x'/
        ],
        [
            'missing requirement',
            'role R { requires missing(); } class C { adjoin R; }',
            qr/required method 'missing' is missing/
        ],
        [
            'role cycle',
            'role A { adjoin B; } role B { adjoin A; } class C { adjoin A; }',
            qr/Cyclic role composition/
        ],
        [
            'anonymous sub in a role body',
            'role R { method m() :returns(i64) { my $f = sub () :returns(i64) { return 1; }; return $f(); } } class C { adjoin R; }',
            qr/Anonymous subs are not supported in role bodies/
        ],
        [
            'state in a role body',
            'role R { method m() :returns(i64) { state i64 $s = 0; return $s; } } class C { adjoin R; }',
            qr/Persistent state is not supported in role bodies/
        ],
        [
            'cross-package role',
            'package P { role R { method m() :returns(i64) { return 1; } } } class C { adjoin P::R; }',
            qr/cannot be adjoined by 'C'/
        ],
    );

    for my $case (@cases) {
        my ( $name, $source, $pattern ) = @$case;
        my $ok = eval { Brocken->new->compile($source); 1 };
        ok( !$ok, "$name is rejected" );
        like( $@, $pattern, "$name has a useful diagnostic" ) or diag $@;
    }
};
done_testing;
