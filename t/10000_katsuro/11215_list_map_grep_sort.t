use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# `map`/`grep`/`sort` over a tag-7 list -- `keys %h`, `values %h`, an array slice, a list literal, or a nested list
# operator over one of those. The runtime walks the boxes directly (list_map/list_grep/list_sort), so unlike the i64-array
# operators the result is itself a tag-7 list and reads back through destructuring or a `for`. Wasm is excluded because
# its backend has no `call_indirect` and string-literal keys need rodata.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub answers ( $source, $want, $label ) { Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] ) }

subtest 'map transforms every value in a hash' => sub {
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; %h{"c"}=3; my (Any $x, Any $y, Any $z) = map { $_ * 2 } values %h; exit $x*100 + $y*10 + $z;',
        246, 'doubles each value in insertion order' );
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; my i64 $k=10; my (Any $x, Any $y) = map { $_ + $k } values %h; exit $x*10 + $y;',
        122, 'the block closes over an outer variable' );
};

subtest 'grep keeps the values the block accepts' => sub {
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; %h{"c"}=3; %h{"d"}=4; my (Any $x, Any $y) = grep { $_ % 2 } values %h; exit $x*10 + $y;',
        13, 'keeps the odd values in order' );
    answers( 'my %h; %h{"a"}=2; %h{"b"}=4; my (Any $x) = grep { $_ % 2 } values %h; exit 9;',
        9, 'a fully filtered list is empty and destructures to nothing' );
};

subtest 'sort orders the values with the comparison block' => sub {
    answers( 'my %h; %h{"a"}=3; %h{"b"}=1; %h{"c"}=2; my (Any $x, Any $y, Any $z) = sort { $a <=> $b } values %h; exit $x*100 + $y*10 + $z;',
        123, 'sorts the values ascending' );
    answers( 'my %h; %h{"a"}=1; %h{"b"}=3; %h{"c"}=2; my (Any $x, Any $y, Any $z) = sort { $b <=> $a } values %h; exit $x*10 + $y;',
        32, 'a reversed comparison sorts descending' );
};

subtest 'the same operators run over keys' => sub {
    answers( 'my %h; %h{"hi"}=1; my (String $k) = map { $_ } keys %h; exit Brocken::load_i8($k);',
        104, 'map passes the key box through' );
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; %h{"c"}=3; my i64 $n=0; for my $v (grep { 1 } keys %h) { $n=$n+1; } exit $n;',
        3, 'grep over keys keeps every key when the block is true' );
};

subtest 'list operators compose and nest' => sub {
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; %h{"c"}=3; %h{"d"}=4; my (Any $x, Any $y) = grep { $_ > 4 } map { $_ * 2 } values %h; exit $x*10 + $y;',
        68, 'grep over the result of map' );
};

subtest 'a list literal and an array slice are list operands' => sub {
    answers( 'my (Any $x, Any $y, Any $z) = map { $_ + 1 } (10, 20, 30); exit $x + $y + $z;',
        63, 'map over a parenthesised list literal' );
    answers( 'my [i64] @a; push @a, 1; push @a, 2; push @a, 3; push @a, 4; my (Any $x, Any $y) = map { $_ * 10 } @a[1 .. 2]; exit $x + $y;',
        50, 'map over an array slice' );
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; my (Any $x, Any $y) = map { $_ * 10 } @h{"a", "b"}; exit $x + $y;',
        30, 'map over a hash slice' );
};

subtest 'a bare list operator is a statement' => sub {
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; map { $_ * 2 } keys %h; my i64 $t=0; for my $k (keys %h) { $t = $t + %h{$k}; } exit $t;',
        3, 'discarding the mapped list is harmless' );
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; grep { $_ % 2 } values %h; sort { $a <=> $b } values %h; exit 7;',
        7, 'grep and sort as statements are harmless' );
};

done_testing;
