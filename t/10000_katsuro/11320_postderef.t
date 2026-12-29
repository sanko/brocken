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
    answers( 'my i64 $x = 5; my ptr $r = \$x; exit $r->$*;',                 5, 'dereferences the scalar' );
    answers( 'my i64 $x = 5; my ptr $r = \$x; $r->$* = 9; exit $x;',         9, 'stores through the scalar' );
    answers( 'my i64 $x = 5; my ptr $r = \$x; $r->$* += 3; exit $x;',        8, 'compound assignment works' );
    answers( 'my i64 $x = 5; my ptr $r = \$x; my ptr $s = $r; exit $s->$*;', 5, 'a copied reference keeps its shape' );
};
subtest 'an array reference slices through ->@[...]' => sub {
    my $setup = 'my [i64; 4] @a; @a[0]=1; @a[1]=2; @a[2]=3; @a[3]=4; my ptr $r = \@a; ';
    answers( $setup . 'exit $r->@[2];',                                                 3,  'one index reads one element' );
    answers( $setup . 'exit $r->@[3,0];',                                               1,  'scalar context yields the last element' );
    answers( $setup . 'my i64 $t=0; for my $v ($r->@[1,3]) { $t=$t*10+$v; } exit $t;',  24, 'list context follows the subscripts' );
    answers( $setup . 'my i64 $t=0; for my $v ($r->@[1..2]) { $t=$t*10+$v; } exit $t;', 23, 'a constant range works' );
    answers( $setup . '$r->[1] = 9; exit @a[1];',                                       9,  'the arrow bracket form stores' );
    answers( $setup . 'exit $r->[3];',                                                  4,  'the arrow bracket form reads' );
};
subtest 'an array reference reports its length with ->@*' => sub {
    answers( 'my [i64; 3] @a; my ptr $r = \@a; exit $r->@*;',                                              3, 'a compile-time-sized array' );
    answers( 'my [i64] @a; push @a, 1; push @a, 2; push @a, 3; push @a, 4; my ptr $r = \@a; exit $r->@*;', 4, 'a growable array' );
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
    answers( $setup . 'exit $r->{"a"};',                                                   3,  'the arrow brace form reads an element' );
    answers( $setup . '$r->{"a"} = 7; exit $r->{"a"};',                                    7,  'the arrow brace form stores an element' );
    answers( $setup . 'exit $r->@{"a","b"};',                                              4,  'scalar context yields the last value' );
    answers( $setup . 'my i64 $t=0; for my $v ($r->@{"a","b"}) { $t=$t*10+$v; } exit $t;', 34, 'list context yields every value' );
    answers( $setup . 'my i64 $t=0; for my $k (keys $r->%*) { $t=$t+1; } exit $t;',        2,  'keys walks a hash reference' );
    answers( $setup . 'exit exists $r->{"b"};',                                            1,  'exists works through a reference' );
};
subtest 'anonymous scalar and hash references' => sub {
    answers( 'my ptr $r = \"hi"; exit Brocken::load_i8($r->$*);',             104, 'a string literal dereferences through ->$*' );
    answers( 'my ptr $r = \"hello"; my String $s = $r->$*; exit length($s);', 5,   'the string value is preserved' );
    answers( 'my ptr $r = \(a => 3); exit $r->{"a"};',                        3,   'a hash literal dereferences by key' );
    answers( 'my ptr $r = \(a => 3, b => 4); $r->{"a"} = 9; exit $r->{"a"};', 9,   'a hash literal can be written through' );
    answers( 'my ptr $r = \(a => 3, b => 4); my i64 $t = 0; for my $k (keys $r->%*) { $t = $t + 1; } exit $t;',
        2, 'keys walks an anonymous hash reference' );
};
subtest 'list operators walk an array reference postderef' => sub {
    my $setup = 'my [i64] @a; push @a, 1; push @a, 2; push @a, 3; my ptr $r = \@a; ';
    native_answers( $setup . 'my (Any $x, Any $y, Any $z) = map { $_ * 2 } $r->@*; exit $x + $y + $z;', 12, 'map walks the elements of $r->@*' );
    native_answers( $setup . 'my (Any $x, Any $y) = grep { $_ > 1 } $r->@*; exit $x * 10 + $y;',        23, 'grep walks the elements of $r->@*' );
    native_answers( $setup . 'my (Any $x, Any $y, Any $z) = sort { $a <=> $b } $r->@*; exit $x * 100 + $y * 10 + $z;',
        123, 'sort walks the elements of $r->@*' );
};
subtest 'anonymous list and code references' => sub {
    native_answers( 'my ptr $r = \(1,2,3); exit $r->[1];',                                            2, 'a list literal dereferences by index' );
    native_answers( 'my ptr $r = \(1,2,3); exit $r->@*;',                                             3, 'a list literal reports its length' );
    native_answers( 'my ptr $r = \(1,2,3); my i64 $t = 0; for my $v ($r->@*) { $t += $v; } exit $t;', 6, 'a list literal expands through ->@*' );
    native_answers( 'my ptr $r = \(1,2,3); exit $r->@[2];',                                           3, 'a list literal slices through ->@[...]' );
    native_answers( 'my ptr $r = \(sub { return 7; }); exit $r->();',                                 7, 'a code reference is callable with ->()' );
    native_answers( 'my ptr $r = \(sub { return 7; }); my $c = $r->$*; exit $c();', 7, 'a code reference dereferences to the closure box' );
    native_answers( 'sub call_code(ptr $r :ref_scalar(Any)) :returns(i64) { return $r->(); } exit call_code(\(sub { return 8; }));',
        8, 'a code reference passes through an annotated parameter' );
};
subtest 'a scalar reference passes through sub parameters' => sub {
    answers( 'sub read_scalar(ptr $r :ref_scalar(i64)) :returns(i64) { return $r->$*; } my i64 $x = 7; exit read_scalar(\$x);',
        7, 'a scalar reference is read through an annotated parameter' );
    answers( 'sub write_scalar(ptr $r :ref_scalar(i64)) { $r->$* = 9; } my i64 $x = 1; write_scalar(\$x); exit $x;',
        9, 'a scalar reference is written through an annotated parameter' );
    answers( 'sub relay(ptr $r :ref_scalar(i64)) :returns(i64) { my ptr $p = $r; return $p->$*; } my i64 $x = 6; exit relay(\$x);',
        6, 'the shape follows a local copy of the parameter' );
    answers( 'sub read_any(Any $r :ref_scalar(i64)) :returns(i64) { return $r->$*; } my i64 $x = 8; exit read_any(\$x);',
        8, 'an annotated Any parameter still carries a raw pointer' );
    answers( 'sub read_named( :ptr $r :ref_scalar(i64) ) :returns(i64) { return $r->$*; } my i64 $x = 13; exit read_named(r => \$x);',
        13, 'a named reference parameter receives its argument' );
};
subtest 'an array reference passes through sub parameters' => sub {
    answers( 'sub read_fixed(ptr $r :ref_array(i64,3)) :returns(i64) { return $r->@[2]; } my [i64;3] @a; @a[2]=7; exit read_fixed(\@a);',
        7, 'a fixed array reference keeps its element type and count' );
    native_answers(
        'sub sum_grow(ptr $r :ref_array(i64)) :returns(i64) { my i64 $t=0; for my $v ($r->@*) { $t += $v; } return $t; } ' .
            'my [i64] @a; push @a, 2; push @a, 4; push @a, 6; exit sum_grow(\@a);',
        12,
        'a growable array reference expands in list context'
    );
    answers( 'sub write_elem(ptr $r :ref_array(i64)) { $r->[1] = 5; } my [i64] @a; push @a, 0; push @a, 0; write_elem(\@a); exit @a[1];',
        5, 'an array reference parameter is writable' );
};
subtest 'a hash reference passes through sub parameters' => sub {
    my $setup = 'my %h; %h{"a"}=3; ';
    answers( 'sub read_key(ptr $r :ref_hash) :returns(i64) { return $r->{"a"}; } ' . $setup . 'exit read_key(\%h);',
        3, 'a hash reference reads through an annotated parameter' );
    answers( 'sub set_key(ptr $r :ref_hash) { $r->{"b"} = 6; } ' . $setup . 'set_key(\%h); exit %h{"b"};',
        6, 'a hash reference writes through an annotated parameter' );
    answers(
        'sub key_count(ptr $r :ref_hash) :returns(i64) { my i64 $n=0; for my $k (keys $r->%*) { $n += 1; } return $n; } ' .
            $setup .
            '%h{"b"}=4; exit key_count(\%h);',
        2,
        'keys walks a hash reference parameter'
    );
    answers( 'sub has_key(ptr $r :ref_hash) :returns(i64) { return exists $r->{"a"}; } ' . $setup . 'exit has_key(\%h);',
        1, 'exists works through a hash reference parameter' );
};
subtest 'anonymous references pass through sub parameters' => sub {
    answers( 'sub string_head(ptr $r :ref_scalar(ptr)) :returns(i64) { return Brocken::load_i8($r->$*); } exit string_head(\"hi");',
        104, 'an anonymous string reference reaches the callee' );
    answers( 'sub anon_key(ptr $r :ref_hash) :returns(i64) { return $r->{"a"}; } exit anon_key(\(a => 3));',
        3, 'an anonymous hash reference reaches the callee' );
};
subtest 'a reference passes through a method parameter' => sub {
    my $class
        = 'class RefUser { ' .
        'method read(ptr $r :ref_scalar(i64)) :returns(i64) { return $r->$*; } ' .
        'method write(ptr $r :ref_scalar(i64)) { $r->$* = 11; } ' .
        'method read_hash(ptr $r :ref_hash) :returns(i64) { return $r->{"a"}; } } ';
    answers( $class . 'my i64 $x = 4; my $u = RefUser->new(); $u->write(\$x); exit $x;', 11, 'a method writes through a scalar reference parameter' );
    answers( $class . 'my i64 $x = 4; my $u = RefUser->new(); exit $u->read(\$x);',      4,  'a method reads through a scalar reference parameter' );
    answers( $class . 'my %h; %h{"a"}=5; my $u = RefUser->new(); exit $u->read_hash(\%h);', 5, 'a method reads through a hash reference parameter' );
};
subtest 'the parser records reference parameter annotations' => sub {
    my $c      = Brocken->new;
    my $params = $c->parse('sub f(ptr $r :ref_scalar(i64), ptr $a :ref_array(f64,3), ptr $h :ref_hash) { return $r->$*; }')->statements->[0]->params;
    is( $params->[0]{ref}{sigil},     '$',   'a scalar annotation records its sigil' );
    is( $params->[0]{ref}{type},      'i64', 'a scalar annotation records its pointee type' );
    is( $params->[1]{ref}{sigil},     '@',   'an array annotation records its sigil' );
    is( $params->[1]{ref}{elem_type}, 'f64', 'an array annotation records its element type' );
    is( $params->[1]{ref}{count},     3,     'an array annotation records its count' );
    is( $params->[2]{ref}{sigil},     '%',   'a hash annotation records its sigil' );
};
subtest 'a reference argument must match its parameter annotation' => sub {
    my $c = Brocken->new;
    eval { $c->compile('sub need_scalar(ptr $r :ref_scalar(i64)) :returns(i64) { return $r->$*; } my i64 $x = 1; need_scalar($x);') };
    like( $@, qr/must be a reference/, 'a plain value is rejected' );
    eval { $c->compile('sub need_heap(ptr $r :ref_array(i64)) :returns(i64) { return $r->@*; } my [i64;2] @a; need_heap(\@a);'); };
    like( $@, qr/wrong shape/, 'a fixed array is rejected where a growable array is declared' );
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
    is( $slice->form,                     '@[]', 'a bracket postderef is a slice' );
    is( scalar( $slice->subscripts->@* ), 2,     'both subscripts are captured' );
};
subtest 'unsupported reference forms are rejected' => sub {
    my $c = Brocken->new;
    eval { $c->compile('my ptr $r = \42;') };
    like( $@, qr/A reference needs a variable, string literal/, 'a numeric literal cannot be referenced yet' );
    eval { $c->compile('my i64 $x = 1; my i64 $y = $x->$*;') };
    like( $@, qr/does not hold a reference/, 'a plain scalar is not a reference' );
};
done_testing;
