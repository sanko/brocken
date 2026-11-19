use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Postfix dereference over references created with `\`: `$r->$*`, `$r->@*`, `$r->%*`, `$r->@[...]`, `$r->@{...}`.
# The arrow forms `$r->[i]` and `$r->{key}` share the same lowering. `builtin::reftype` sees the pointee's container
# shape for array/hash references, while a scalar reference is a plain pointer to the variable's slot.
my @targets        = executable_targets();
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } @targets;
sub answers        ( $source, $want, $label ) { Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@targets] ) }
sub native_answers ( $source, $want, $label ) { Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] ) }

subtest 'a scalar reference reads and writes through ->$*' => sub {
    answers( 'my i64 $x = 5; my ptr $r = \$x; exit $r->$*;', 5, 'dereferences the scalar' );
    answers( 'my i64 $x = 5; my ptr $r = \$x; $r->$* = 9; exit $x;', 9, 'stores through the scalar' );
    answers( 'my i64 $x = 5; my ptr $r = \$x; $r->$* += 3; exit $x;', 8, 'compound assignment works' );
    answers( 'my i64 $x = 5; my ptr $r = \$x; my ptr $s = $r; exit $s->$*;', 5, 'a copied reference keeps its shape' );
};

subtest 'an array reference slices through ->@[...]' => sub {
    my $setup = 'my [i64; 4] @a; @a[0]=1; @a[1]=2; @a[2]=3; @a[3]=4; my ptr $r = \@a; ';
    answers( $setup . 'exit $r->@[2];', 3, 'one index reads one element' );
    answers( $setup . 'exit $r->@[3,0];', 1, 'scalar context yields the last element' );
    answers( $setup . 'my i64 $t=0; for my $v ($r->@[1,3]) { $t=$t*10+$v; } exit $t;', 24, 'list context follows the subscripts' );
    answers( $setup . 'my i64 $t=0; for my $v ($r->@[1..2]) { $t=$t*10+$v; } exit $t;', 23, 'a constant range works' );
    answers( $setup . '$r->[1] = 9; exit @a[1];', 9, 'the arrow bracket form stores' );
    answers( $setup . 'exit $r->[3];', 4, 'the arrow bracket form reads' );
};

subtest 'an array reference reports its length with ->@*' => sub {
    answers( 'my [i64; 3] @a; my ptr $r = \@a; exit $r->@*;', 3, 'a compile-time-sized array' );
    answers( 'my [i64] @a; push @a, 1; push @a, 2; push @a, 3; push @a, 4; my ptr $r = \@a; exit $r->@*;', 4,
        'a growable array' );
    answers( 'my [i64; 3] @a; @a[0]=2; @a[1]=4; @a[2]=6; my ptr $r = \@a; my i64 $t=0; for my $v ($r->@*) { $t=$t*10+$v; } exit $t;',
        246, 'list context iterates every element' );
    native_answers( 'my [i64] @a; push @a, 2; push @a, 4; push @a, 6; my ptr $r = \@a; my i64 $t=0; for my $v ($r->@*) { $t=$t*10+$v; } exit $t;',
        246, 'list context iterates a growable array' );
    native_answers( 'my [i64] @a; push @a, 3; push @a, 5; push @a, 7; my ptr $r = \@a; my (Any $x, Any $y, Any $z) = $r->@*; exit $x + $y + $z;',
        15, 'a growable array destructures through ->@*' );
    native_answers( 'my [i64] @a; my ptr $r = \@a; my i64 $n = 0; for my $v ($r->@*) { $n = $n + 1; } exit $n;',
        0, 'an empty growable array yields no elements' );
    native_answers( 'my [Any] @a; push @a, 3; push @a, 4; my ptr $r = \@a; my (Any $x, Any $y) = $r->@*; exit $x + $y;',
        7, 'a growable Any array yields its boxes' );
    native_answers( 'my [f64] @a; my ptr $r = \@a; my i64 $n = 0; for my $v ($r->@*) { $n = $n + 1; } exit $n;',
        0, 'an empty growable f64 array yields no elements' );
};

subtest 'a hash reference dereferences with ->%* and ->@{}' => sub {
    my $setup = 'my %h; %h{"a"}=3; %h{"b"}=4; my ptr $r = \%h; ';
    answers( $setup . 'exit $r->{"a"};', 3, 'the arrow brace form reads an element' );
    answers( $setup . '$r->{"a"} = 7; exit $r->{"a"};', 7, 'the arrow brace form stores an element' );
    answers( $setup . 'exit $r->@{"a","b"};', 4, 'scalar context yields the last value' );
    answers( $setup . 'my i64 $t=0; for my $v ($r->@{"a","b"}) { $t=$t*10+$v; } exit $t;', 34, 'list context yields every value' );
    answers( $setup . 'my i64 $t=0; for my $k (keys $r->%*) { $t=$t+1; } exit $t;', 2, 'keys walks a hash reference' );
    answers( $setup . 'exit exists $r->{"b"};', 1, 'exists works through a reference' );
};

subtest 'anonymous scalar and hash references' => sub {
    answers( 'my ptr $r = \"hi"; exit Brocken::load_i8($r->$*);', 104, 'a string literal dereferences through ->$*' );
    answers( 'my ptr $r = \"hello"; my String $s = $r->$*; exit length($s);', 5, 'the string value is preserved' );
    answers( 'my ptr $r = \(a => 3); exit $r->{"a"};', 3, 'a hash literal dereferences by key' );
    answers( 'my ptr $r = \(a => 3, b => 4); $r->{"a"} = 9; exit $r->{"a"};', 9, 'a hash literal can be written through' );
    answers( 'my ptr $r = \(a => 3, b => 4); my i64 $t = 0; for my $k (keys $r->%*) { $t = $t + 1; } exit $t;', 2,
        'keys walks an anonymous hash reference' );
};

subtest 'the parser records reference and postderef nodes' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my i64 $x = 1; my ptr $r = \$x; my i64 $y = $r->$*;');
    isa_ok( $prog->statements->[1]->init, ['Brocken::Katsuro::AST::Expr::Ref'], 'the initializer is a reference' );
    is( $prog->statements->[1]->init->operand->name, 'x', 'the pointee is recorded' );
    my $deref = $prog->statements->[2]->init;
    isa_ok( $deref, ['Brocken::Katsuro::AST::Expr::PostDeref'], 'the deref is a postderef node' );
    is( $deref->form, '$*', 'the form is preserved' );

    my $slice = $c->parse('my [i64; 2] @a; my ptr $r = \@a; my i64 $x = $r->@[0,1];')->statements->[2]->init;
    is( $slice->form, '@[]', 'a bracket postderef is a slice' );
    is( scalar( $slice->subscripts->@* ), 2, 'both subscripts are captured' );
};

subtest 'unsupported reference forms are rejected' => sub {
    my $c = Brocken->new;
    eval { $c->compile('my ptr $r = \42;') };
    like( $@, qr/A reference needs a variable, string literal, or hash literal/, 'a numeric literal cannot be referenced yet' );
    eval { $c->compile('my i64 $x = 1; my i64 $y = $x->$*;') };
    like( $@, qr/does not hold a reference/, 'a plain scalar is not a reference' );
};

done_testing;
