use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Directly exercises the map/grep runtime helpers (lib/Brocken/Runtime/core.brocken). A closure value is a tag-10 box whose
# payload is the environment pointer; the helper calls it once per element through the uniform `Any` ABI and collects
# the answers in a fresh i64 array. Wasm is excluded because it has no `call_indirect`.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

sub answers( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] );
}

subtest 'array_map applies a closure to every element' => sub {
    answers( <<'BROCKEN', 136, 'doubles each element and adds a captured value' );
my ptr $hb = Brocken::heap_base();
my ptr $a  = Brocken::Runtime::alloc_array($hb, 0, 8);
$a = Brocken::Runtime::array_push_i64($hb, $a, 1);
$a = Brocken::Runtime::array_push_i64($hb, $a, 2);
$a = Brocken::Runtime::array_push_i64($hb, $a, 3);
my i64 $k = 10;
my $f = sub (i64 $x) :returns(i64) { return $x * 2 + $k; };
my ptr $out = Brocken::Runtime::array_map($hb, $a, $f);
exit Brocken::Runtime::array_get_i64($out, 0) * 10 + Brocken::Runtime::array_get_i64($out, 2);
BROCKEN
    answers( <<'BROCKEN', 4, 'a non-capturing closure keeps the element count' );
my ptr $hb = Brocken::heap_base();
my ptr $a  = Brocken::Runtime::alloc_array($hb, 0, 8);
$a = Brocken::Runtime::array_push_i64($hb, $a, 7);
$a = Brocken::Runtime::array_push_i64($hb, $a, 8);
$a = Brocken::Runtime::array_push_i64($hb, $a, 9);
$a = Brocken::Runtime::array_push_i64($hb, $a, 10);
my $f = sub (i64 $x) :returns(i64) { return $x; };
my ptr $out = Brocken::Runtime::array_map($hb, $a, $f);
exit Brocken::load_i64(Brocken::ptr_add($out, 8));
BROCKEN
};

subtest 'array_grep keeps the elements whose closure answer is true' => sub {
    answers( <<'BROCKEN', 13, 'keeps the odd elements in order' );
my ptr $hb = Brocken::heap_base();
my ptr $a  = Brocken::Runtime::alloc_array($hb, 0, 8);
$a = Brocken::Runtime::array_push_i64($hb, $a, 1);
$a = Brocken::Runtime::array_push_i64($hb, $a, 2);
$a = Brocken::Runtime::array_push_i64($hb, $a, 3);
$a = Brocken::Runtime::array_push_i64($hb, $a, 4);
my $f = sub (i64 $x) :returns(i64) { return $x % 2; };
my ptr $out = Brocken::Runtime::array_grep($hb, $a, $f);
exit Brocken::Runtime::array_get_i64($out, 0) * 10 + Brocken::Runtime::array_get_i64($out, 1);
BROCKEN
    answers( <<'BROCKEN', 0, 'an empty answer array has count zero' );
my ptr $hb = Brocken::heap_base();
my ptr $a  = Brocken::Runtime::alloc_array($hb, 0, 8);
$a = Brocken::Runtime::array_push_i64($hb, $a, 2);
$a = Brocken::Runtime::array_push_i64($hb, $a, 4);
my $f = sub (i64 $x) :returns(i64) { return $x % 2; };
my ptr $out = Brocken::Runtime::array_grep($hb, $a, $f);
exit Brocken::load_i64(Brocken::ptr_add($out, 8));
BROCKEN
};

done_testing;
