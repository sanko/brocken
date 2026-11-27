use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Directly exercises the `str_cmp` runtime helper (lib/Brocken/Runtime/core.brocken) and the string comparison operators that
# lower to it. `str_cmp` replaced the libc `strcmp` call the lowerer used to emit: a Wasm module emits no import
# section, so the old form died in the linker with "undefined function 'strcmp'". Running these snippets on every
# executable target (native and Wasm) pins that the managed helper links and behaves like `strcmp` everywhere.
sub answers ( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [ executable_targets() ] );
}
subtest 'str_cmp orders bytes like strcmp' => sub {
    answers( <<'BROCKEN', 0, 'less, equal, greater, and the prefix rule' );
my ptr $a = "abc";
my ptr $b = "abd";
my ptr $c = "abc";
my ptr $d = "ab";
my ptr $e = "";
if (Brocken::Runtime::str_cmp($a, $b) >= 0) { exit 1; }
if (Brocken::Runtime::str_cmp($a, $c) != 0) { exit 2; }
if (Brocken::Runtime::str_cmp($b, $a) <= 0) { exit 3; }
if (Brocken::Runtime::str_cmp($d, $a) >= 0) { exit 4; }
if (Brocken::Runtime::str_cmp($a, $d) <= 0) { exit 5; }
if (Brocken::Runtime::str_cmp($e, $e) != 0) { exit 6; }
exit 0;
BROCKEN
};
subtest 'a null pointer compares as the empty string' => sub {
    answers( <<'BROCKEN', 0, 'null is never dereferenced' );
my ptr $n = 0;
my ptr $e = "";
my ptr $x = "x";
if (Brocken::Runtime::str_cmp($n, $e) != 0) { exit 1; }
if (Brocken::Runtime::str_cmp($e, $n) != 0) { exit 2; }
if (Brocken::Runtime::str_cmp($n, $x) >= 0) { exit 3; }
if (Brocken::Runtime::str_cmp($x, $n) <= 0) { exit 4; }
exit 0;
BROCKEN
};
subtest 'the comparison operators read str_cmp on every target' => sub {
    answers( <<'BROCKEN', 255, 'all seven operators agree' );
my String $a = "aaa";
my String $b = "zzz";
my i64 $r = 0;
if ($a eq $a) { $r = $r + 1; }
if ($a ne $b) { $r = $r + 2; }
if ($a lt $b) { $r = $r + 4; }
if ($b gt $a) { $r = $r + 8; }
if ($a le $a) { $r = $r + 16; }
if ($b ge $b) { $r = $r + 32; }
if (($a cmp $b) == -1) { $r = $r + 64; }
if (($a cmp $a) == 0) { $r = $r + 128; }
exit $r;
BROCKEN
};
done_testing;
