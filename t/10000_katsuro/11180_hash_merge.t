use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Whole-hash assignment (spec 6.2): `%h = %g`, `%h = (%h1, %h2)` and `%h = (%g, key => value)`. The right-hand sources
# are copied, in order, into a fresh table that replaces the slot's old one; later sources overwrite an earlier
# duplicate key while the key keeps the position of its first insertion. This is a copy, not an alias, and the sources
# are merged rather than flattened -- the old store-the-list-pointer path walked a tag-7 list as a tag-8 table. Wasm is
# excluded because string-literal keys need rodata, which the Wasm backend does not emit yet.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub answers ( $source, $want, $label ) { Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] ) }
subtest 'assigning a hash variable copies rather than aliases' => sub {
    answers( 'my %g; my %h; %g{"x"}=5; %h = %g; %g{"x"}=9; exit %h{"x"};',        5, 'writing the source afterwards leaves the copy alone' );
    answers( 'my %g; my %h; %g{"x"}=5; %h = %g; %h{"y"}=1; exit exists %g{"y"};', 0, 'writing the copy does not touch the source' );
    answers( 'my %g; my %h; %g{"x"}=5; %h = %g; exit %h{"x"};',                   5, 'the copied entry reads back' );
};
subtest 'merging two hashes keeps every entry in order' => sub {
    answers( 'my %a; my %b; my %h; %a{"x"}=1; %a{"y"}=2; %b{"z"}=3; %h = (%a, %b); my i64 $t=0; for my $k (keys %h) { $t=$t*10+%h{$k}; } exit $t;',
        123, 'the entries follow the source order a then b' );
    answers( 'my %a; my %b; my %h; %b{"q"}=2; %a{"p"}=1; %h = (%a, %b); my i64 $t=0; for my $k (keys %h) { $t=$t*10+%h{$k}; } exit $t;',
        12, 'the argument order decides the merged order, not the insertion order of the sources' );
    answers( 'my %a; my %b; my %h; %a{"p"}=1; %b{"q"}=2; %h = (%a, %b); exit %h{"p"}*10+%h{"q"};', 12, 'both keys are addressable' );
};
subtest 'a duplicate key takes the later value but keeps its first position' => sub {
    answers( 'my %a; my %b; my %h; %a{"k"}=1; %b{"k"}=9; %h = (%a, %b); exit %h{"k"};', 9, 'the later source wins' );
    answers( 'my %a; my %b; my %h; %a{"k"}=1; %a{"m"}=5; %b{"k"}=9; %h = (%a, %b); my i64 $t=0; for my $k (keys %h) { $t=$t*10+%h{$k}; } exit $t;',
        95, 'k stays first with b\'s value, m follows' );
};
subtest 'a source may be the target itself' => sub {
    answers( 'my %h; my %g; %h{"a"}=1; %g{"b"}=2; %h = (%h, %g); my i64 $t=0; for my $k (keys %h) { $t=$t*10+%h{$k}; } exit $t;',
        12, 'merging the target with another hash keeps the target entries first' );
    answers( 'my %h; my %g; %h{"a"}=1; %g{"b"}=2; %h = (%g, %h); exit %h{"a"}*10+%h{"b"};', 12, 'the target can appear anywhere in the list' );
    answers( 'my %h; %h{"a"}=1; %h = (%h); exit %h{"a"};',                                  1,  'copying a hash onto itself keeps it' );
};
subtest 'a hash literal can be a source' => sub {
    answers( 'my %g; my %h; %g{"a"}=1; %h = (%g, b => 2); exit %h{"a"}*10+%h{"b"};', 12, 'a literal merges after a variable' );
    answers( 'my %g; my %h; %g{"a"}=1; %h = (b => 2, %g); exit %h{"a"}*10+%h{"b"};', 12, 'a literal merges before a variable' );
};
subtest 'assigning a literal still builds a fresh table' => sub {
    answers( 'my %h; %h = (a => 1, b => 2); exit %h{"b"};',           2, 'a lone literal assignment works' );
    answers( 'my %h; %h{"z"}=9; %h = (a => 1); exit exists %h{"z"};', 0, 'the old entries are dropped' );
    answers( 'my %h; %h{"z"}=9; %h = (a => 1); exit %h{"a"};',        1, 'the new entry is present' );
};
subtest 'an empty source contributes nothing' => sub {
    answers( 'my %g; my %h; %h{"a"}=1; %h = (%h, %g); exit %h{"a"};', 1, 'merging an empty hash keeps the target' );
    answers( 'my %g; my %h; %h = (%g); exit 0;',                      0, 'copying an empty hash is harmless' );
};
subtest 'the merged values are an owning copy' => sub {
    answers( 'my %g; my %h; %g{"a"}=42; %h = (%g); %g{"a"}=7; exit %h{"a"};',
        42, 'the copy keeps the original value after the source is overwritten' );
};
subtest 'a large merge grows the destination without losing entries' => sub {

    # 30 keys force the fresh destination through several rehashes during the merge. The order-sensitive answer would
    # change if a rehash reshuffled the insertion-order list.
    my $src
        = 'my %g; my %h;' .
        join( '', map {qq{ %g{"k$_"} = $_ + 1;}} 0 .. 29 ) .
        ' %h = (%g); my i64 $t = 0; for my $k (keys %h) { $t = ($t*2 + %h{$k}) % 256; } exit $t;';
    my $t = 0;
    $t = ( $t * 2 + ( $_ + 1 ) ) % 256 for 0 .. 29;
    answers( $src, $t, "the order answerssum is $t after the destination grows" );
    answers( 'my %g; my %h;' . join( '', map {qq{ %g{"k$_"} = $_ + 1;}} 0 .. 29 ) . ' %h = (%g); exit %h{"k29"};',
        30, 'the last entry survived the growth' );
};
subtest 'a whole-hash assignment parses as an ordinary assignment' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('sub foo() :returns(i64) { my %a; my %b; my %h; %h = (%a, %b); return 0; }');
    my $body = $prog->statements->[0]->body->statements;
    my $stmt = $body->[3];
    isa_ok( $stmt,         ['Brocken::Katsuro::AST::Stmt::Assign'] );
    isa_ok( $stmt->target, ['Brocken::Katsuro::AST::Expr::Var'] );
    is( $stmt->target->sigil, '%', 'the target keeps the % sigil' );
    isa_ok( $stmt->expr, ['Brocken::Katsuro::AST::Expr::List'] );
    is scalar( $stmt->expr->elements->@* ), 2, 'both sources are list elements';
};
subtest 'a list of non-hash elements is rejected at compile time' => sub {
    my $c = Brocken->new;
    eval { $c->compile('my %h; %h = ("a", 1, "b", 2);') };
    like( $@, qr/hash assignment list may hold only hash variables or hash literals/, 'flat key/value lists are rejected' );
    eval { $c->compile('my %h; my i64 $x; my %g; %h = ($x, %g);') };
    like( $@, qr/hash assignment list may hold only hash variables or hash literals/, 'a scalar element is rejected' );
};
done_testing;
