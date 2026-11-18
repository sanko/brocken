use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Hash iteration (spec 6.2): `each %h` yields the next (key, value) pair in insertion order as a two-element list, and
# an empty list once the walk is done. The idiomatic loop is `for my ($k, $v) (each %h) { ... }`, which the lowerer
# special-cases into a cursor walk rather than a list snapshot. Wasm is excluded because string-literal keys need rodata,
# which the Wasm backend does not emit yet.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub answers ( $source, $want, $label ) { Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] ) }
subtest 'the walk visits every pair in insertion order' => sub {
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; %h{"c"}=3; my i64 $t=0; for my ($k,$v) (each %h) { $t=$t*10+$v; } exit $t;',
        123, 'values follow the insertion order of the keys' );
    answers( 'my %h; %h{"c"}=3; %h{"a"}=1; %h{"b"}=2; my i64 $t=0; for my ($k,$v) (each %h) { $t=$t*4+$v; } exit $t;',
        54, 'the order is insertion, not sorted' );
    answers( 'my %h; %h{"x"}=7; my i64 $t=0; for my ($k,$v) (each %h) { if ($k eq "x") { $t=$v; } } exit $t;',
        7, 'the key comes back alongside its value' );
};
subtest 'an empty hash runs the loop zero times' => sub {
    answers( 'my %h; my i64 $n=0; for my ($k,$v) (each %h) { $n=$n+1; } exit $n;', 0, 'no pairs, no passes' );
};
subtest 'the value keeps its declared type' => sub {
    answers( 'my %h; %h{"a"}="hi"; my String $got=""; for my ($k,$v) (each %h) { $got=$v; } exit $got eq "hi" ? 9 : 8;',
        9, 'a String value is unboxed to its payload' );
    answers( 'my %h; %h{"a"}=42; my i64 $got=0; for my ($k,$v) (each %h) { $got=$v; } exit $got;',
        42, 'an i64 value is converted back' );
};
subtest 'last and next work inside the walk' => sub {
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; %h{"c"}=3; my i64 $n=0; for my ($k,$v) (each %h) { $n=$n+1; last if $n==2; } exit $n;',
        2, 'last stops the walk' );
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; %h{"c"}=3; my i64 $n=0; for my ($k,$v) (each %h) { next if $v==2; $n=$n+1; } exit $n;',
        2, 'next skips a pair' );
};
subtest 'the walk restarts after it is exhausted' => sub {
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; my i64 $n=0; for my ($k,$v) (each %h) { $n=$n+1; } for my ($k,$v) (each %h) { $n=$n+1; } exit $n;',
        4, 'a second loop sees both pairs again' );
};
subtest 'keys resets the cursor' => sub {
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; my ($k,$v)=each %h; keys %h; my ($k2,$v2)=each %h; exit $k2 eq "a" ? 3 : 4;',
        3, 'keys restarts the walk from the head' );
};
subtest 'each also works as a one-shot expression' => sub {
    answers( 'my %h; %h{"a"}=5; my ($k,$v)=each %h; exit $v;',              5, 'the pair binds through a list declaration' );
    answers( 'my %h; my ($k,$v)=each %h; exit defined $v ? 1 : 0;',        0, 'an empty table yields undef slots' );
};
subtest 'the walk survives table growth' => sub {
    answers(
        'my %h; my i64 $i=0; while ($i<20) { %h{$i}=$i+1; $i=$i+1; } my i64 $n=0; my i64 $sum=0; my i64 $first=0;'
            . ' for my ($k,$v) (each %h) { if ($n==0) { $first=$v; } $sum=$sum+$v; $n=$n+1; } if ($n != 20) { exit 1; }'
            . ' if ($first != 1) { exit 2; } exit $sum;',
        210, 'all twenty pairs are visited in order after the rehashes'
    );
};
subtest 'each parses to an Expr::Each' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('sub foo() :returns(i64) { my %h; my i64 $n=0; for my ($k, $v) (each %h) { $n=$n+1; } return $n; }');
    my $body = $prog->statements->[0]->body->statements;
    my $loop = $body->[2];
    isa_ok( $loop, ['Brocken::Katsuro::AST::Stmt::For'] );
    isa_ok( $loop->expr, ['Brocken::Katsuro::AST::Expr::Each'] );
    is( $loop->expr->expr->sigil, '%', 'the operand keeps the % sigil' );
    is( scalar( $loop->targets->@* ), 2, 'the loop declares a key and a value' );
};
subtest 'a malformed walk is rejected at compile time' => sub {
    my $c = Brocken->new;
    eval { $c->compile('my %h; for my ($k) (each %h) { }') };
    like( $@, qr/takes exactly two loop variables/, 'one target is too few' );
    eval { $c->compile('my %h; for my ($a,$b,$c) (each %h) { }') };
    like( $@, qr/takes exactly two loop variables/, 'three targets is too many' );
    eval { $c->compile('my @a; for my ($k,$v) (each @a) { }') };
    like( $@, qr/each expects a hash variable/, 'the operand must be a hash' );
};
done_testing;
