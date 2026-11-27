use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Directly exercises the tag-8 `hash_each` runtime helper (lib/Brocken/Runtime/core.brocken). The language-level tests in
# 11195_hash_each.t observe it only through `for my ($k, $v) (each %h)`; these snippets call it themselves, pinning the
# contract the lowerer relies on: each call answers a tag-7 list of two boxes (the key as a String box borrowing the
# table's bytes, the value box with one fresh reference), an empty list once the walk is done, a per-table cursor at
# +48 that `keys`/`values` reset, and a restart once the walk has been exhausted. Wasm is excluded because
# string-literal keys need rodata, which the Wasm backend does not emit yet.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

sub answers ( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] );
}
subtest 'an empty table yields an empty list' => sub {
    answers( <<'BROCKEN', 0, 'no pair, count zero' );
my ptr $hb = Brocken::heap_base();
my ptr $h  = Brocken::Runtime::hash_new($hb);
my ptr $pair = Brocken::Runtime::hash_each($hb, $h);
exit Brocken::load_i64(Brocken::ptr_add($pair, 8));
BROCKEN
};
subtest 'pairs come back in insertion order, then the list empties' => sub {
    answers( <<'BROCKEN', 0, 'c, a, b then nothing' );
my ptr $hb = Brocken::heap_base();
my ptr $h  = Brocken::Runtime::hash_new($hb);
$h = Brocken::Runtime::hash_set($hb, $h, "c", Brocken::Runtime::make_box_i64($hb, 3));
$h = Brocken::Runtime::hash_set($hb, $h, "a", Brocken::Runtime::make_box_i64($hb, 1));
$h = Brocken::Runtime::hash_set($hb, $h, "b", Brocken::Runtime::make_box_i64($hb, 2));
my ptr $p1 = Brocken::Runtime::hash_each($hb, $h);
if (Brocken::load_i64(Brocken::ptr_add($p1, 8)) != 2) { exit 1; }
if (Brocken::Runtime::str_eq(Brocken::Runtime::unbox_ptr(Brocken::load_i64(Brocken::ptr_add($p1, 16))), "c") == 0) { exit 2; }
if (Brocken::Runtime::unbox_i64(Brocken::load_i64(Brocken::ptr_add($p1, 24))) != 3) { exit 3; }
my ptr $p2 = Brocken::Runtime::hash_each($hb, $h);
if (Brocken::Runtime::str_eq(Brocken::Runtime::unbox_ptr(Brocken::load_i64(Brocken::ptr_add($p2, 16))), "a") == 0) { exit 4; }
if (Brocken::Runtime::unbox_i64(Brocken::load_i64(Brocken::ptr_add($p2, 24))) != 1) { exit 5; }
my ptr $p3 = Brocken::Runtime::hash_each($hb, $h);
if (Brocken::Runtime::str_eq(Brocken::Runtime::unbox_ptr(Brocken::load_i64(Brocken::ptr_add($p3, 16))), "b") == 0) { exit 6; }
if (Brocken::Runtime::unbox_i64(Brocken::load_i64(Brocken::ptr_add($p3, 24))) != 2) { exit 7; }
my ptr $p4 = Brocken::Runtime::hash_each($hb, $h);
if (Brocken::load_i64(Brocken::ptr_add($p4, 8)) != 0) { exit 8; }
exit 0;
BROCKEN
};
subtest 'the value box takes a fresh reference' => sub {
    answers( <<'BROCKEN', 0, 'the box is referenced by the table and the pair' );
my ptr $hb = Brocken::heap_base();
my ptr $h  = Brocken::Runtime::hash_new($hb);
my ptr $x  = Brocken::Runtime::make_box_i64($hb, 7);
Brocken::Runtime::incref($x);
$h = Brocken::Runtime::hash_set($hb, $h, "a", $x);
Brocken::Runtime::hash_each($hb, $h);
if (Brocken::load_u16($x) != 2) { exit 1; }
exit 0;
BROCKEN
};
subtest 'keys resets the cursor' => sub {
    answers( <<'BROCKEN', 0, 'the walk restarts from the head' );
my ptr $hb = Brocken::heap_base();
my ptr $h  = Brocken::Runtime::hash_new($hb);
$h = Brocken::Runtime::hash_set($hb, $h, "a", Brocken::Runtime::make_box_i64($hb, 1));
$h = Brocken::Runtime::hash_set($hb, $h, "b", Brocken::Runtime::make_box_i64($hb, 2));
Brocken::Runtime::hash_each($hb, $h);
Brocken::Runtime::hash_keys($hb, $h);
my ptr $pair = Brocken::Runtime::hash_each($hb, $h);
if (Brocken::Runtime::str_eq(Brocken::Runtime::unbox_ptr(Brocken::load_i64(Brocken::ptr_add($pair, 16))), "a") == 0) { exit 1; }
exit 0;
BROCKEN
};
subtest 'the walk restarts after it is exhausted' => sub {
    answers( <<'BROCKEN', 0, 'a second walk sees both pairs again' );
my ptr $hb = Brocken::heap_base();
my ptr $h  = Brocken::Runtime::hash_new($hb);
$h = Brocken::Runtime::hash_set($hb, $h, "a", Brocken::Runtime::make_box_i64($hb, 1));
$h = Brocken::Runtime::hash_set($hb, $h, "b", Brocken::Runtime::make_box_i64($hb, 2));
if (Brocken::load_i64(Brocken::ptr_add(Brocken::Runtime::hash_each($hb, $h), 8)) != 2) { exit 1; }
if (Brocken::load_i64(Brocken::ptr_add(Brocken::Runtime::hash_each($hb, $h), 8)) != 2) { exit 2; }
if (Brocken::load_i64(Brocken::ptr_add(Brocken::Runtime::hash_each($hb, $h), 8)) != 0) { exit 3; }
if (Brocken::load_i64(Brocken::ptr_add(Brocken::Runtime::hash_each($hb, $h), 8)) != 2) { exit 4; }
exit 0;
BROCKEN
};
done_testing;
