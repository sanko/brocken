use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Directly exercises the tag-9 growable-array runtime (lib/Brocken/Runtime/core.brocken). The capacity field at +16 is the
# block's true allocation size, so push/unshift/splice only move the block when the capacity is exhausted and then
# double it; that is what makes a run of appends amortized O(1). These snippets call the runtime helpers themselves
# (as 40500_mem_guard.t does with bump_alloc) and read the header back, pinning the policy that the language-level
# mutator tests only observe through results. Wasm is excluded because its backend does not model class-runtime array
# memory the same way.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

sub answers( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] );
}
subtest 'a fresh array starts empty with no capacity' => sub {
    answers( <<'BROCKEN', 0, 'count and capacity are both zero' );
my ptr $hb = Brocken::heap_base();
my ptr $a  = Brocken::Runtime::alloc_array($hb, 0, 8);
my i64 $count = Brocken::load_i64(Brocken::ptr_add($a, 8));
my i64 $cap   = Brocken::load_i64(Brocken::ptr_add($a, 16));
if ($count != 0 || $cap != 0) { exit 1; }
exit 0;
BROCKEN
};
subtest 'push doubles the capacity and keeps every element' => sub {
    answers( <<'BROCKEN', 0, 'three pushes reach a capacity of four elements' );
my ptr $hb = Brocken::heap_base();
my ptr $a  = Brocken::Runtime::alloc_array($hb, 0, 8);
$a = Brocken::Runtime::array_push_i64($hb, $a, 1);
$a = Brocken::Runtime::array_push_i64($hb, $a, 2);
$a = Brocken::Runtime::array_push_i64($hb, $a, 3);
if (Brocken::load_i64(Brocken::ptr_add($a, 8))  != 3)  { exit 1; }
if (Brocken::load_i64(Brocken::ptr_add($a, 16)) != 32) { exit 2; }
if (Brocken::Runtime::array_get_i64($a, 2) != 3)       { exit 3; }
exit 0;
BROCKEN
};
subtest 'a push that still fits the capacity does not move the block' => sub {
    answers( <<'BROCKEN', 0, 'the fourth push reuses the same block' );
my ptr $hb = Brocken::heap_base();
my ptr $a  = Brocken::Runtime::alloc_array($hb, 0, 8);
$a = Brocken::Runtime::array_push_i64($hb, $a, 10);
$a = Brocken::Runtime::array_push_i64($hb, $a, 20);
$a = Brocken::Runtime::array_push_i64($hb, $a, 30);
my ptr $before = $a;
$a = Brocken::Runtime::array_push_i64($hb, $a, 40);
if (Brocken::ptr_cmp_eq($a, $before) == 0)             { exit 1; }
if (Brocken::load_i64(Brocken::ptr_add($a, 16)) != 32) { exit 2; }
if (Brocken::Runtime::array_get_i64($a, 3) != 40)      { exit 3; }
exit 0;
BROCKEN
};
subtest 'capacity keeps slack, so a run of appends is amortized' => sub {
    answers( <<'BROCKEN', 0, 'five pushes leave a capacity of eight elements' );
my ptr $hb = Brocken::heap_base();
my ptr $a  = Brocken::Runtime::alloc_array($hb, 0, 8);
my i64 $i  = 0;
while ($i < 5) { $a = Brocken::Runtime::array_push_i64($hb, $a, $i); $i = $i + 1; }
my i64 $cap = Brocken::load_i64(Brocken::ptr_add($a, 16));
if ($cap != 64)      { exit 1; }
if ($cap <= 5 * 8)   { exit 2; }
exit 0;
BROCKEN
};
subtest 'unshift grows through the same policy' => sub {
    answers( <<'BROCKEN', 0, 'prepends keep order and double the capacity' );
my ptr $hb = Brocken::heap_base();
my ptr $a  = Brocken::Runtime::alloc_array($hb, 0, 8);
$a = Brocken::Runtime::array_unshift_i64($hb, $a, 1);
$a = Brocken::Runtime::array_unshift_i64($hb, $a, 2);
$a = Brocken::Runtime::array_unshift_i64($hb, $a, 3);
if (Brocken::Runtime::array_get_i64($a, 0) != 3)       { exit 1; }
if (Brocken::Runtime::array_get_i64($a, 2) != 1)       { exit 2; }
if (Brocken::load_i64(Brocken::ptr_add($a, 16)) != 32) { exit 3; }
exit 0;
BROCKEN
};
subtest 'array_reserve honours a need larger than double' => sub {
    answers( <<'BROCKEN', 0, 'the reserved capacity covers the requested need' );
my ptr $hb = Brocken::heap_base();
my ptr $a  = Brocken::Runtime::alloc_array($hb, 2, 8);
$a = Brocken::Runtime::array_reserve($hb, $a, 2, 100);
if (Brocken::load_i64(Brocken::ptr_add($a, 16)) < 800) { exit 1; }
if (Brocken::load_i64(Brocken::ptr_add($a, 8))  != 2)   { exit 2; }
exit 0;
BROCKEN
};
subtest 'array_reserve is a no-op when the capacity already suffices' => sub {
    answers( <<'BROCKEN', 0, 'the same block is returned untouched' );
my ptr $hb = Brocken::heap_base();
my ptr $a  = Brocken::Runtime::alloc_array($hb, 4, 8);
my ptr $same = Brocken::Runtime::array_reserve($hb, $a, 4, 4);
if (Brocken::ptr_cmp_eq($a, $same) == 0) { exit 1; }
exit 0;
BROCKEN
};
done_testing;
