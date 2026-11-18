use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# `map { BODY } @a` / `grep { BODY } @a` (block form with `$_`). The parser wraps BODY in an anonymous sub whose one
# parameter is `$_`, so the closure machinery hoists and captures exactly as for a hand-written `sub`. Wasm is excluded
# because its backend has no `call_indirect`.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

sub answers( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] );
}

subtest 'map transforms every element' => sub {
    answers( <<'BROCKEN', 246, 'doubles each element into a fresh array' );
my [i64] @a;
push @a, 1;
push @a, 2;
push @a, 3;
my [i64] @b;
@b = map { $_ * 2 } @a;
exit @b[0] * 100 + @b[1] * 10 + @b[2];
BROCKEN
    answers( <<'BROCKEN', 122, 'the block closes over an outer variable' );
my [i64] @a;
push @a, 1;
push @a, 2;
my i64 $k = 10;
my [i64] @b;
@b = map { $_ + $k } @a;
exit @b[0] * 10 + @b[1];
BROCKEN
};

subtest 'grep keeps the elements the block accepts' => sub {
    answers( <<'BROCKEN', 135, 'keeps the odd elements in order' );
my [i64] @a;
push @a, 1;
push @a, 2;
push @a, 3;
push @a, 4;
push @a, 5;
my [i64] @b;
@b = grep { $_ % 2 } @a;
exit @b[0] * 100 + @b[1] * 10 + @b[2];
BROCKEN
    answers( <<'BROCKEN', 7, 'a fully filtered array is empty (a push lands at index 0)' );
my [i64] @a;
push @a, 2;
push @a, 4;
my [i64] @b;
@b = grep { $_ % 2 } @a;
push @b, 7;
exit @b[0];
BROCKEN
};

subtest 'map and grep compose' => sub {
    answers( <<'BROCKEN', 46, 'grep over the result of map' );
my [i64] @a;
push @a, 1;
push @a, 2;
push @a, 3;
my [i64] @b;
@b = grep { $_ > 3 } map { $_ * 2 } @a;
exit @b[0] * 10 + @b[1];
BROCKEN
};

done_testing;
