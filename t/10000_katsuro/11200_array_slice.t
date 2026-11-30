use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Array slices (spec 6.1): `@a[LIST]` reads and `@a[LIST] = @values` writes. The subscript list is a comma list of
# indices, a `from .. to` range, or a single local array of indices. In list context the read is a tag-7 list of the
# selected elements in subscript order; in scalar context it is the slice's last element, exactly as Perl yields it.
my @targets = executable_targets();
sub answers ( $source, $want, $label ) { Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@targets] ) }
subtest 'a slice reads its elements in subscript order' => sub {
    answers( 'my [i64; 4] @a; @a[0]=1; @a[1]=2; @a[2]=3; @a[3]=4; my i64 $t=0; for my $v (@a[1..2]) { $t=$t*10+$v; } exit $t;',
        23, 'a range picks consecutive elements' );
    answers( 'my [i64; 4] @a; @a[0]=1; @a[1]=2; @a[2]=3; @a[3]=4; my i64 $t=0; for my $v (@a[3,0]) { $t=$t*10+$v; } exit $t;',
        41, 'a comma list follows the subscripts, not the array order' );
    answers( 'my [i64; 4] @a; @a[0]=1; @a[1]=2; @a[2]=3; @a[3]=4; my i64 $t=0; for my $v (@a[2..2]) { $t=$t+$v; } exit $t;',
        3, 'a one-element range reads one element' );
};
subtest 'a slice accepts an array of indices' => sub {
    answers(
        'my [i64; 4] @a; @a[0]=1; @a[1]=2; @a[2]=3; @a[3]=4; my [i64; 2] @i; @i[0]=3; @i[1]=0; my i64 $t=0; for my $v (@a[@i]) { $t=$t*10+$v; } exit $t;',
        41,
        'the index array supplies the order'
    );
    answers(
        'my [i64; 4] @a; @a[0]=1; @a[1]=2; @a[2]=3; @a[3]=4; my [Any; 2] @i; @i[0]=2; @i[1]=1; my i64 $t=0; for my $v (@a[@i]) { $t=$t*10+$v; } exit $t;',
        32,
        'boxed indices are unboxed'
    );
};
subtest 'a slice in scalar context yields its last element' => sub {
    answers( 'my [i64; 4] @a; @a[0]=1; @a[1]=2; @a[2]=3; @a[3]=4; exit @a[1..2];',                3, 'the last element of the range' );
    answers( 'my [i64; 4] @a; @a[0]=1; @a[1]=2; @a[2]=3; @a[3]=4; my i64 $x = @a[3,0]; exit $x;', 1, 'the last subscript decides' );
};
subtest 'a slice can initialise a list of variables' => sub {
    answers( 'my [i64; 4] @a; @a[0]=1; @a[1]=2; @a[2]=3; @a[3]=4; my ($x, $y) = @a[3,1]; exit $x*10+$y;', 42, 'the elements land in order' );
};
subtest 'a slice store writes each element' => sub {
    answers( 'my [i64; 4] @a; @a[0,1] = (20,10); exit @a[0]*10+@a[1];', 210, 'both elements take their values' );
    answers( 'my [i64; 4] @a; @a[2] = 5; @a[0,1] = (7,8); exit @a[2];', 5,   'a slice store does not touch other elements' );
    answers( 'my [i64; 4] @a; @a[0]=1; @a[1]=2; @a[2]=3; @a[3]=4; @a[0,1] = @a[1,0]; exit @a[0]*10+@a[1];',
        21, 'the right side is read before any store' );
};
subtest 'a slice store takes its values from an array' => sub {
    answers( 'my [i64; 4] @a; my [i64; 2] @v; @v[0]=7; @v[1]=8; @a[0,1] = @v; exit @a[0]*10+@a[1];', 78, 'the values follow the array order' );
};
subtest 'a short value list leaves later elements undef' => sub {
    answers( 'my [Any; 4] @a; @a[0]=9; @a[1]=9; @a[0,1] = (7); exit defined @a[1];', 0, 'the extra element becomes undef' );
};
subtest 'an extra value is ignored' => sub {
    answers( 'my [i64; 4] @a; @a[0,1] = (1,2,3); exit @a[0]*10+@a[1];', 12, 'only the first two land' );
};
subtest 'a slice works on a growable array' => sub {
    answers( 'my [i64] @a; push @a, 1; push @a, 2; push @a, 3; my i64 $t=0; for my $v (@a[0..1]) { $t=$t*10+$v; } exit $t;',
        12, 'a runtime-sized array can be sliced' );
};
subtest 'an Any slice reads and writes boxes' => sub {
    answers( 'my [Any; 3] @a; @a[0,1] = (10,20); exit @a[0]+@a[1];',                                       30, 'boxed elements unbox on read' );
    answers( 'my [Any; 3] @a; @a[0,1] = (10,20); my i64 $t=0; for my $v (@a[0,1]) { $t=$t+$v; } exit $t;', 30, 'a boxed slice iterates' );
};
subtest 'a slice store is an owning copy' => sub {
    answers( 'my [Any; 2] @a; { my Any $x = 20; @a[0,1] = ($x, 0); } exit @a[0];', 20, 'a stored box outlives the local it came from' );
};
subtest 'a slice parses as an array slice' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('my [i64; 4] @a; my i64 $x = @a[1, 2];');
    my $init = $prog->statements->[1]->init;
    isa_ok( $init, ['Brocken::Katsuro::AST::Expr::ArraySlice'] );
    is( scalar( $init->indices->@* ), 2, 'both indices are captured' );
    isa_ok( $init->indices->[0], ['Brocken::Katsuro::AST::Expr::Const'] );
    my $range = $c->parse('my [i64; 4] @a; my i64 $x = @a[1..3];')->statements->[1]->init;
    isa_ok( $range,               ['Brocken::Katsuro::AST::Expr::ArraySlice'] );
    isa_ok( $range->indices->[0], ['Brocken::Katsuro::AST::Expr::Range'] );
    my $single = $c->parse('my [i64; 4] @a; my i64 $x = @a[3];')->statements->[1]->init;
    isa_ok( $single, ['Brocken::Katsuro::AST::Expr::ArrayIndex'], 'a lone index stays element access' );
};
subtest 'a compound slice assignment is rejected at compile time' => sub {
    my $c = Brocken->new;
    eval { $c->compile('my [i64; 4] @a; @a[0,1] += 1;') };
    like( $@, qr/array slice supports only plain assignment/, 'a compound op is not a slice store' );
};
subtest 'a runtime-length range is rejected at compile time' => sub {
    my $c = Brocken->new;
    eval { $c->compile('my [i64; 4] @a; my i64 $n = 2; my i64 $x = @a[1..$n];') };
    like( $@, qr/array slice range needs constant integer bounds/, 'the range must fold to constants' );
};
subtest 'a multi-index subscript under the scalar sigil is rejected' => sub {
    my $c = Brocken->new;
    eval { $c->compile('my [i64; 4] @a; my i64 $x = $a[0,1];') };
    like( $@, qr/an array element takes one index/, 'use @ for a slice' );
};
done_testing;
