use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Directly exercises the tag-8 `hash_merge` runtime helper (lib/Brocken/Runtime/core.brocken). The language-level tests in
# 11180_hash_merge.t observe it only through `%h = (%a, %b)`; these snippets call it themselves and read the table back,
# pinning the contract the lowerer relies on: every live entry of the source is copied into the destination in the
# source's insertion order, a duplicate key takes the source's value, the destination grows as needed, and each copied
# value takes a fresh reference. Wasm is excluded because string-literal keys need rodata, which the Wasm backend does
# not emit yet.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

sub answers( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] );
}
subtest 'merging an empty source leaves the destination unchanged' => sub {
    answers( <<'BROCKEN', 0, 'the destination still holds only its own entry' );
my ptr $hb  = Brocken::heap_base();
my ptr $dst = Brocken::Runtime::hash_new($hb);
my ptr $b   = Brocken::Runtime::make_box_i64($hb, 1);
Brocken::Runtime::incref($b);
$dst = Brocken::Runtime::hash_set($hb, $dst, "own", $b);
my ptr $src = Brocken::Runtime::hash_new($hb);
$dst = Brocken::Runtime::hash_merge($hb, $dst, $src);
if (Brocken::Runtime::hash_len($dst) != 1)                  { exit 1; }
if (Brocken::Runtime::unbox_i64( Brocken::Runtime::hash_get($dst, "own") ) != 1) { exit 2; }
exit 0;
BROCKEN
};
subtest 'a merge copies every entry into an empty destination' => sub {
    answers( <<'BROCKEN', 0, 'both copied entries read back' );
my ptr $hb  = Brocken::heap_base();
my ptr $src = Brocken::Runtime::hash_new($hb);
my ptr $a   = Brocken::Runtime::make_box_i64($hb, 11);
Brocken::Runtime::incref($a);
$src = Brocken::Runtime::hash_set($hb, $src, "a", $a);
my ptr $b = Brocken::Runtime::make_box_i64($hb, 22);
Brocken::Runtime::incref($b);
$src = Brocken::Runtime::hash_set($hb, $src, "b", $b);
my ptr $dst = Brocken::Runtime::hash_new($hb);
$dst = Brocken::Runtime::hash_merge($hb, $dst, $src);
if (Brocken::Runtime::hash_len($dst) != 2) { exit 1; }
if (Brocken::Runtime::unbox_i64( Brocken::Runtime::hash_get($dst, "a") ) != 11) { exit 2; }
if (Brocken::Runtime::unbox_i64( Brocken::Runtime::hash_get($dst, "b") ) != 22) { exit 3; }
exit 0;
BROCKEN
};
subtest 'a duplicate key takes the source value' => sub {
    answers( <<'BROCKEN', 0, 'the merged value wins over the destination value' );
my ptr $hb  = Brocken::heap_base();
my ptr $dst = Brocken::Runtime::hash_new($hb);
my ptr $d   = Brocken::Runtime::make_box_i64($hb, 5);
Brocken::Runtime::incref($d);
$dst = Brocken::Runtime::hash_set($hb, $dst, "k", $d);
my ptr $src = Brocken::Runtime::hash_new($hb);
my ptr $s   = Brocken::Runtime::make_box_i64($hb, 9);
Brocken::Runtime::incref($s);
$src = Brocken::Runtime::hash_set($hb, $src, "k", $s);
$dst = Brocken::Runtime::hash_merge($hb, $dst, $src);
if (Brocken::Runtime::hash_len($dst) != 1) { exit 1; }
if (Brocken::Runtime::unbox_i64( Brocken::Runtime::hash_get($dst, "k") ) != 9) { exit 2; }
exit 0;
BROCKEN
};
subtest 'a copied value takes a fresh reference' => sub {
    answers( <<'BROCKEN', 0, 'the box is referenced by both tables' );
my ptr $hb  = Brocken::heap_base();
my ptr $src = Brocken::Runtime::hash_new($hb);
my ptr $b   = Brocken::Runtime::make_box_i64($hb, 7);
Brocken::Runtime::incref($b);
$src = Brocken::Runtime::hash_set($hb, $src, "a", $b);
my ptr $dst = Brocken::Runtime::hash_new($hb);
$dst = Brocken::Runtime::hash_merge($hb, $dst, $src);
if (Brocken::load_u16($b) != 2) { exit 1; }
exit 0;
BROCKEN
};
subtest 'the destination grows to hold a large source' => sub {
    answers( <<'BROCKEN', 0, 'every entry survives the rehashes' );
my ptr $hb  = Brocken::heap_base();
my ptr $src = Brocken::Runtime::hash_new($hb);
my i64 $i   = 0;
while ($i < 24) {
    my ptr $b = Brocken::Runtime::make_box_i64($hb, $i);
    Brocken::Runtime::incref($b);
    $src = Brocken::Runtime::hash_set($hb, $src, Brocken::Runtime::i64_to_str($hb, $i), $b);
    $i = $i + 1;
}
my ptr $dst = Brocken::Runtime::hash_new($hb);
$dst = Brocken::Runtime::hash_merge($hb, $dst, $src);
if (Brocken::Runtime::hash_len($dst) != 24) { exit 1; }
if (Brocken::Runtime::unbox_i64( Brocken::Runtime::hash_get($dst, "23") ) != 23) { exit 2; }
exit 0;
BROCKEN
};
subtest 'the copy preserves the source insertion order' => sub {
    answers( <<'BROCKEN', 0, 'the first copied key is the source head' );
my ptr $hb  = Brocken::heap_base();
my ptr $src = Brocken::Runtime::hash_new($hb);
my ptr $x   = Brocken::Runtime::make_box_i64($hb, 1);
Brocken::Runtime::incref($x);
$src = Brocken::Runtime::hash_set($hb, $src, "x", $x);
my ptr $y = Brocken::Runtime::make_box_i64($hb, 2);
Brocken::Runtime::incref($y);
$src = Brocken::Runtime::hash_set($hb, $src, "y", $y);
my ptr $z = Brocken::Runtime::make_box_i64($hb, 3);
Brocken::Runtime::incref($z);
$src = Brocken::Runtime::hash_set($hb, $src, "z", $z);
my ptr $dst  = Brocken::Runtime::hash_new($hb);
$dst = Brocken::Runtime::hash_merge($hb, $dst, $src);
my ptr $keys = Brocken::Runtime::hash_keys($hb, $dst);
my ptr $k0   = Brocken::load_i64(Brocken::ptr_add($keys, 16));
if (Brocken::load_i8( Brocken::Runtime::unbox_ptr($k0) ) != 120) { exit 1; }
exit 0;
BROCKEN
};
done_testing;
