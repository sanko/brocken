use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Directly exercises the tag-8 `hash_slice` / `hash_slice_set` runtime helpers (lib/Brocken/Runtime/core.brocken). The
# language-level tests in 11190_hash_slice.t observe them only through `@h{@keys}`; these snippets call them themselves,
# pinning the contract the lowerer relies on: the keys list is a tag-7 list of raw key pointers, the read answers a
# tag-7 list of the values in key order (null box for a missing key, one fresh reference per present value), and the
# store pairs keys with values (a key past the end of the values becomes undef, an extra value is ignored) and returns
# the possibly-reallocated table. Wasm is excluded because string-literal keys need rodata, which the Wasm backend does
# not emit yet.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

# A two-key list of raw key pointers ("a", "b"), as the lowerer builds it. It is spliced into a snippet by `snippet`,
# because the snippets use a non-interpolating heredoc so their own `$` variables stay literal.
my $TWO_KEYS = <<'BROCKEN';
my ptr $keys = Brocken::Runtime::bump_alloc($hb, 32);
Brocken::store_i64($keys, Brocken::shl(7, 24));
Brocken::store_i64(Brocken::ptr_add($keys, 8), 2);
Brocken::store_i64(Brocken::ptr_add($keys, 16), "a");
Brocken::store_i64(Brocken::ptr_add($keys, 24), "b");
BROCKEN

sub snippet ($src) {
    $src =~ s/__KEYS__/$TWO_KEYS/;
    return $src;
}

sub answers ( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( snippet($source), $want, $label, targets => [@native_targets] );
}
subtest 'a slice reads the values in key order' => sub {
    answers( <<'BROCKEN', 12, 'a then b reads 1 then 2' );
my ptr $hb = Brocken::heap_base();
my ptr $h  = Brocken::Runtime::hash_new($hb);
my ptr $x  = Brocken::Runtime::make_box_i64($hb, 1);
Brocken::Runtime::incref($x);
$h = Brocken::Runtime::hash_set($hb, $h, "a", $x);
my ptr $y = Brocken::Runtime::make_box_i64($hb, 2);
Brocken::Runtime::incref($y);
$h = Brocken::Runtime::hash_set($hb, $h, "b", $y);
__KEYS__
my ptr $vals = Brocken::Runtime::hash_slice($hb, $h, $keys);
if (Brocken::load_i64(Brocken::ptr_add($vals, 8)) != 2) { exit 1; }
exit Brocken::Runtime::unbox_i64(Brocken::load_i64(Brocken::ptr_add($vals, 16))) * 10 + Brocken::Runtime::unbox_i64(Brocken::load_i64(Brocken::ptr_add($vals, 24)));
BROCKEN
};
subtest 'a missing key yields the null box' => sub {
    answers( <<'BROCKEN', 0, 'the absent key reads as 0' );
my ptr $hb = Brocken::heap_base();
my ptr $h  = Brocken::Runtime::hash_new($hb);
my ptr $x  = Brocken::Runtime::make_box_i64($hb, 1);
Brocken::Runtime::incref($x);
$h = Brocken::Runtime::hash_set($hb, $h, "a", $x);
__KEYS__
my ptr $vals = Brocken::Runtime::hash_slice($hb, $h, $keys);
if (Brocken::load_i64(Brocken::ptr_add($vals, 8)) != 2) { exit 1; }
if (Brocken::Runtime::unbox_i64(Brocken::load_i64(Brocken::ptr_add($vals, 16))) != 1) { exit 2; }
if (Brocken::load_i64(Brocken::ptr_add($vals, 24)) != 0) { exit 3; }
exit 0;
BROCKEN
};
subtest 'a present value takes a fresh reference' => sub {
    answers( <<'BROCKEN', 0, 'the box is referenced by the table and the slice' );
my ptr $hb = Brocken::heap_base();
my ptr $h  = Brocken::Runtime::hash_new($hb);
my ptr $x  = Brocken::Runtime::make_box_i64($hb, 7);
Brocken::Runtime::incref($x);
$h = Brocken::Runtime::hash_set($hb, $h, "a", $x);
__KEYS__
my ptr $vals = Brocken::Runtime::hash_slice($hb, $h, $keys);
if (Brocken::load_u16($x) != 2) { exit 1; }
exit 0;
BROCKEN
};
subtest 'a store writes each key and returns the table' => sub {
    answers( <<'BROCKEN', 0, 'both values read back' );
my ptr $hb = Brocken::heap_base();
my ptr $h  = Brocken::Runtime::hash_new($hb);
__KEYS__
my ptr $vals = Brocken::Runtime::bump_alloc($hb, 32);
Brocken::store_i64($vals, Brocken::shl(7, 24));
Brocken::store_i64(Brocken::ptr_add($vals, 8), 2);
Brocken::store_i64(Brocken::ptr_add($vals, 16), Brocken::Runtime::make_box_i64($hb, 7));
Brocken::store_i64(Brocken::ptr_add($vals, 24), Brocken::Runtime::make_box_i64($hb, 8));
$h = Brocken::Runtime::hash_slice_set($hb, $h, $keys, $vals);
if (Brocken::Runtime::hash_len($h) != 2) { exit 1; }
if (Brocken::Runtime::unbox_i64(Brocken::Runtime::hash_get($h, "a")) != 7) { exit 2; }
if (Brocken::Runtime::unbox_i64(Brocken::Runtime::hash_get($h, "b")) != 8) { exit 3; }
exit 0;
BROCKEN
};
subtest 'a key past the end of the values becomes undef' => sub {
    answers( <<'BROCKEN', 0, 'the extra key exists with a null value' );
my ptr $hb = Brocken::heap_base();
my ptr $h  = Brocken::Runtime::hash_new($hb);
__KEYS__
my ptr $vals = Brocken::Runtime::bump_alloc($hb, 24);
Brocken::store_i64($vals, Brocken::shl(7, 24));
Brocken::store_i64(Brocken::ptr_add($vals, 8), 1);
Brocken::store_i64(Brocken::ptr_add($vals, 16), Brocken::Runtime::make_box_i64($hb, 7));
$h = Brocken::Runtime::hash_slice_set($hb, $h, $keys, $vals);
if (Brocken::Runtime::hash_len($h) != 2) { exit 1; }
if (Brocken::Runtime::unbox_i64(Brocken::Runtime::hash_get($h, "a")) != 7) { exit 2; }
if (Brocken::Runtime::hash_has($h, "b") != 1) { exit 3; }
if (Brocken::Runtime::hash_get($h, "b") != 0) { exit 4; }
exit 0;
BROCKEN
};
subtest 'an extra value is ignored' => sub {
    answers( <<'BROCKEN', 0, 'only the first value lands' );
my ptr $hb = Brocken::heap_base();
my ptr $h  = Brocken::Runtime::hash_new($hb);
my ptr $vals = Brocken::Runtime::bump_alloc($hb, 32);
Brocken::store_i64($vals, Brocken::shl(7, 24));
Brocken::store_i64(Brocken::ptr_add($vals, 8), 2);
Brocken::store_i64(Brocken::ptr_add($vals, 16), Brocken::Runtime::make_box_i64($hb, 7));
Brocken::store_i64(Brocken::ptr_add($vals, 24), Brocken::Runtime::make_box_i64($hb, 8));
my ptr $key_a = Brocken::Runtime::bump_alloc($hb, 24);
Brocken::store_i64($key_a, Brocken::shl(7, 24));
Brocken::store_i64(Brocken::ptr_add($key_a, 8), 1);
Brocken::store_i64(Brocken::ptr_add($key_a, 16), "a");
$h = Brocken::Runtime::hash_slice_set($hb, $h, $key_a, $vals);
if (Brocken::Runtime::hash_len($h) != 1) { exit 1; }
if (Brocken::Runtime::unbox_i64(Brocken::Runtime::hash_get($h, "a")) != 7) { exit 2; }
exit 0;
BROCKEN
};
subtest 'a store grows the table without losing entries' => sub {
    answers( <<'BROCKEN', 30, 'the last entry survived the rehashes' );
my ptr $hb = Brocken::heap_base();
my ptr $h  = Brocken::Runtime::hash_new($hb);
my ptr $keys = Brocken::Runtime::bump_alloc($hb, 16 + 30 * 8);
Brocken::store_i64($keys, Brocken::shl(7, 24));
Brocken::store_i64(Brocken::ptr_add($keys, 8), 30);
my ptr $vals = Brocken::Runtime::bump_alloc($hb, 16 + 30 * 8);
Brocken::store_i64($vals, Brocken::shl(7, 24));
Brocken::store_i64(Brocken::ptr_add($vals, 8), 30);
my i64 $i = 0;
while ($i < 30) {
    Brocken::store_i64(Brocken::ptr_add($keys, 16 + $i * 8), Brocken::Runtime::i64_to_str($hb, $i));
    Brocken::store_i64(Brocken::ptr_add($vals, 16 + $i * 8), Brocken::Runtime::make_box_i64($hb, $i + 1));
    $i = $i + 1;
}
$h = Brocken::Runtime::hash_slice_set($hb, $h, $keys, $vals);
if (Brocken::Runtime::hash_len($h) != 30) { exit 1; }
exit Brocken::Runtime::unbox_i64(Brocken::Runtime::hash_get($h, "29"));
BROCKEN
};
done_testing;
