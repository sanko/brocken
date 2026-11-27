use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[answers];

# `Brocken::shl` / `Brocken::shr` are the runtime's low-level shift intrinsics. They used to pass the count straight to
# the backend, where x86 masks it to six bits: a count of 32 became an identity shift, so load_unaligned_i64 assembled
# only the low four bytes of an eight-byte read. Counts outside the operand width must zero (or sign-fill for a signed
# arithmetic `>>`) instead, matching the language-level `<<` / `>>` operators.
subtest 'shift intrinsics range-check variable and constant counts' => sub {
    answers( <<'BROCKEN', 0, 'shift range semantics', basename => 'shift_range' );
my ptr $raw = "01234567";
my i64 $i = 4;
my i64 $n = Brocken::shl($i, 3);
if (Brocken::shl(52, $n) != 223338299392) { exit 1; }
if (Brocken::shl(Brocken::load_u8($raw), 32) != 0) { exit 2; }
if (Brocken::shl(Brocken::load_u8($raw), $n) != 0) { exit 3; }
if (Brocken::shl(52, 64) != 0) { exit 4; }
if (Brocken::shl(52, -1) != 0) { exit 5; }
if (Brocken::shr(256, 64) != 0) { exit 6; }
if (Brocken::shr(256, $n) != 0) { exit 7; }
if (Brocken::shr(-1, 64) != 0) { exit 8; }
if (Brocken::Runtime::load_unaligned_i64($raw) != 3978425819141910832) { exit 9; }
exit 0;
BROCKEN
};

done_testing;
