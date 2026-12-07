use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken::Fuzz;
use Brocken::Jenny::Codegen ();
no warnings qw[experimental::class];

# Regression tests for bugs found by the fuzzer.
# Each test is a specific Brocken program that triggered a miscompilation.
# Keep these as standalone programs so they remain valid regression tests even if the fuzzer's internal logic changes.
sub test_prog ( $name, $source, $expected ) {
    my $fuzz   = Brocken::Fuzz->new();
    my $result = $fuzz->test_program( { source => $source, expected => $expected } );
    ok $result->{status} eq 'pass', $name or diag "FAIL: $result->{reason}\nSource:\n$source";
}

sub test_stdout ( $name, $source, $want ) {
    my $fuzz   = Brocken::Fuzz->new();
    my $result = $fuzz->test_program( { source => $source, expected => 0, capture_stdout => 1, expected_stdout => $want } );
    is $result->{status}, 'pass', $name or diag "FAIL: $result->{reason}\nSource:\n$source";
}

# Bug: signed div/rem used unsigned DIV (IDIV missing).
#   - / and % with negative operands computed wrong results.
#   - Fix: added sdiv MIR opcode emitting CQO + IDIV.
#   - Fuzzer seed 42, program ~#10.
subtest 'signed division regressions' => sub {
    test_prog( 'neg / neg => pos', <<'PROG', 8 );
my i64 $v = -8;
$v = $v / -1;
exit $v;
PROG
    test_prog( 'pos / neg => neg', <<'PROG', -21 );
my i64 $v = 42;
$v = $v / -2;
exit $v;
PROG
    test_prog( 'neg / pos => neg', <<'PROG', -21 );
my i64 $v = -42;
$v = $v / 2;
exit $v;
PROG
    test_prog( 'neg / neg => pos (large)', <<'PROG', 4 );
my i64 $v = -100;
$v = $v / -25;
exit $v;
PROG
    test_prog( 'zero / neg => zero', <<'PROG', 0 );
my i64 $v = 0;
$v = $v / -42;
exit $v;
PROG
};
subtest 'signed remainder regressions' => sub {
    test_prog( 'neg % neg => zero', <<'PROG', 0 );
my i64 $v = -84;
$v = $v % -84;
exit $v;
PROG
    test_prog( 'pos % pos => pos remainder', <<'PROG', 2 );
my i64 $v1 = 100;
my i64 $v2 = 7;
$v1 = $v1 % $v2;
exit $v1;
PROG
    test_prog( 'neg % pos => neg remainder', <<'PROG', -2 );
my i64 $v = -42;
$v = $v % 5;
exit $v;
PROG
    test_prog( 'pos % neg => pos remainder', <<'PROG', 2 );
my i64 $v = 42;
$v = $v % -5;
exit $v;
PROG
    test_prog( 'neg % neg => neg remainder', <<'PROG', -2 );
my i64 $v = -42;
$v = $v % -5;
exit $v;
PROG
};

# Bug: div/rem chain with mixed signs (fuzzer seed 42, program ~#10).
#   The program computed: v3/v1 where v3=8 and v1=-1, expected -8.
#   Unsigned DIV gave 0, signed IDIV gives -8.
subtest 'mixed-sign div/rem chain (seed 42 reproduction)' => sub {
    test_prog( 'signed div chain', <<'PROG', 17 );
my i64 $v1 = -9;
my i64 $v2 = 56;
my i64 $v3 = 91;
$v2 = $v3 - $v3;
$v2 = $v3 / $v3;
$v1 = $v2 ^ $v1;
$v1 = -$v3;
$v1 = $v1 ^ $v2;
$v3 = -$v1;
$v3 = $v1 ^ $v3;
$v1 = -$v2;
$v2 = $v3 / $v1;
$v3 = $v2 / $v3;
$v3 = $v2 * $v3;
$v2 = $v3 - $v2;
$v3 = $v2 | $v3;
$v3 = $v1 * $v2;
$v2 = $v2 / $v1;
$v3 = $v1 - $v2;
$v1 = $v2 - $v1;
exit $v1;
PROG
};

# Bug: fuzzer's _eval_i64 lacked 'use integer', so bitwise ops on negative
#   values gave wrong expected values.  The compiler was actually correct,
#   but the fuzzer mispredicted.  Still, guard against regressions where
#   the compiler gets bitwise ops wrong on negative values.
subtest 'bitwise ops with negatives (fuzzer expected-value fix)' => sub {
    test_prog( '-78 & -78 = -78', <<'PROG', -78 );
my i64 $v = -78;
$v = $v & $v;
exit $v;
PROG
    test_prog( '-78 | -78 = -78', <<'PROG', -78 );
my i64 $v = -78;
$v = $v | $v;
exit $v;
PROG
    test_prog( '-78 ^ -78 = 0', <<'PROG', 0 );
my i64 $v = -78;
$v = $v ^ $v;
exit $v;
PROG
    test_prog( '-78 & 1 = 0', <<'PROG', 0 );
my i64 $v1 = -78;
my i64 $v2 = 1;
$v1 = $v1 & $v2;
exit $v1;
PROG
};

# Bug: udiv/sdiv codegen clobbers RAX and RDX internally (MOV RAX,dst; XOR RDX,RDX / CQO; DIV/IDIV src; MOV dst,RAX)
# without the register allocator knowing about it.  If the allocator assigned a live virtual register to RAX or RDX, its
# value would be silently corrupted.
# Fix: exclude RAX and RDX from allocation when udiv/sdiv/umulh/div128_64 are present in the function.
subtest 'register clobber (rax/rdx) regressions' => sub {

    # Simple case: v2 is used both as divisor and as return value.
    # If v2 gets allocated to RAX or RDX, the division clobbers it.
    test_prog( 'divisor and return are same variable', <<'PROG', 3 );
my i64 $v1 = 40;
my i64 $v2 = 3;
$v1 = $v1 % $v2;
exit $v2;
PROG

    # Many live values across a division to exhaust registers, forcing
    # some value into RAX or RDX before the fix.  All values must survive.
    test_prog( 'many live values across division', <<'PROG', 78 );
my i64 $a = 1;
my i64 $b = 2;
my i64 $c = 3;
my i64 $d = 4;
my i64 $e = 5;
my i64 $f = 6;
my i64 $g = 7;
my i64 $h = 8;
my i64 $i = 9;
my i64 $j = 10;
my i64 $k = 11;
my i64 $l = 12;
my i64 $m = 13;
$j = $j / $k;
exit $c + $d + $e + $f + $g + $h + $i + $j + $k + $l + $m;
PROG

    # Division/modulo chain from fuzzer seed 42 where the return value is
    # a variable that also appears as a division operand.
    test_prog( 'div/rem chain with reused variable', <<'PROG', 60 );
my i64 $v1 = -6;
my i64 $v2 = -68;
my i64 $v3 = -64;
my i64 $v4 = 60;
$v3 = $v2 % $v3;
exit $v4;
PROG
};

# Bug: shift opcode codegen (shl/lshr/ashr) uses %cl for the shift count inline (MOV src->ecx; SHL dst,%cl) without the
# register allocator knowing. If the allocator assigned a live virtual register to rcx, its value would be silently
# corrupted by the MOV to ecx. This is the same class of bug as the rax/rdx clobber for div.
# Fix: exclude rcx from allocation when shl/lshr/ashr are present.
subtest 'register clobber (rcx) regressions' => sub {

    # Many live values across a shift to exhaust registers, forcing some value into rcx before the fix. Return $h=8
    # which must survive the shift.
    test_prog( 'many live values across shift', <<'PROG', 8 );
my i64 $a = 1;
my i64 $b = 2;
my i64 $c = 3;
my i64 $d = 4;
my i64 $e = 5;
my i64 $f = 6;
my i64 $g = 7;
my i64 $h = 8;
my i64 $i = 9;
my i64 $j = 10;
my i64 $k = 11;
my i64 $l = 12;
my i64 $m = 13;
my i64 $n = 14;
$j = $j << $i;
exit $h;
PROG

    # Shift right with variable count, from fuzzer seed 1943945120.
    test_prog( 'ashr with many live values', <<'PROG', 8 );
my i64 $v1 = 4;
my i64 $v2 = -64;
my i64 $v3 = 0;
my i64 $v4 = 73;
my i64 $v5 = 8;
my i64 $v6 = -40;
$v6 = $v6 & $v3;
$v2 = $v5 - $v2;
if ($v3 != $v2) {
    $v6 = $v4 | $v2;
} else {
    $v6 = $v4 * $v6;
}
if ($v4 != $v4) {
    $v1 = $v4 << $v1;
} else {
    $v1 = $v4 | $v2;
}
$v2 = $v3 << $v3;
if ($v3 > $v1) {
    $v1 = $v1 << $v2;
} else {
    $v1 = $v3 & $v4;
}
$v3 = $v6 << $v2;
$v3 = $v2 & $v5;
$v6 = $v6 | $v1;
$v1 = $v6 - $v1;
$v6 = -$v2;
exit $v5;
PROG

    # Shifts with multiple live ranges - return value is never shifted.
    test_prog( 'return value untouhed by shift chain', <<'PROG', 42 );
my i64 $a = 1;
my i64 $b = 2;
my i64 $c = 3;
my i64 $d = 4;
my i64 $e = 5;
my i64 $f = 6;
my i64 $g = 7;
my i64 $h = 8;
my i64 $i = 42;
$b = $a << $b;
$c = $c >> $d;
$e = $f << $a;
$h = $g >> $a;
exit $i;
PROG
};

# Bug: mixed-sign-width division/comparison (fuzzer seed 20260705, case #7).
#   RISC-V backend used 64-bit DIV for signed division on <64-bit types and
#   zero-extended u32 values via LWU in signed slt comparisons.  This program
#   has u64 LHS and i64 RHS with negative values, exercising the cross-type
#   eval and codegen paths.
#   Fix: DIVW/MULW for <64-bit signed types; movsx before slt for signed cmp.
subtest 'mixed-sign-width div/cmp (seed 20260705 case 7)' => sub {
    test_prog( 'u64|i64 mixed ops with negatives', <<'PROG', 255 );
my u64 $v1 = 1116444021;
my i64 $v2 = -3;
$v1 = $v2 | $v2;
if ($v2 < $v2) {
    $v2 = $v1 + $v2;
} else {
    $v2 = $v1 ^ $v2;
}
$v1 = -$v1;
$v2 = $v2 - $v1;
if ($v1 != $v2) {
    $v2 = $v1 | $v2;
} else {
    $v2 = $v1 * $v2;
}
$v2 = $v2 >> $v1;
$v1 = $v1 * $v2;
$v1 = $v2 | $v2;
$v2 = $v2 | $v2;
$v1 = $v2 | $v1;
$v2 = $v2 / $v2;
$v2 = $v1 | $v2;
$v2 = $v2 | $v2;
exit $v2;
PROG
};

# Bug: i128 negation produced wrong value on ARM64 (and RISCV64)
#   The 64-bit `neg` handler (0 - val) was used instead of 128-bit
#   negation with borrow propagation (subs lo, 0, val; sbc hi, 0, val).
#   Fix: added i128 dispatch in the `neg` handler for both ARM64 and RISCV64.
subtest 'i128 negation (arm64/riscv64 fix)' => sub {
    test_prog( 'neg -50 => 50', <<'PROG', 50 );
use feature 'brocken_native_types';
my i128 $v = -50;
$v = -$v;
exit $v;
PROG
    test_prog( 'neg -1 => 1', <<'PROG', 1 );
use feature 'brocken_native_types';
my i128 $v = -1;
$v = -$v;
exit $v;
PROG
    test_prog( 'neg 42 => -42 masked', <<'PROG', 214 );
use feature 'brocken_native_types';
my i128 $v = 42;
$v = -$v;
exit $v;
PROG
};

# Bug: int→int constant widening created zext/sext instructions with `imm`
#   operands, causing ARM64 codegen crash in `$resolve` (line 521).
#   Fix: fold constants in `maybe_convert_type` before creating zext/sext.
subtest 'int-to-int constant widening (all backends)' => sub {
    test_prog( 'u32 const widened to u128 for AND', <<'PROG', 73 );
use feature 'brocken_native_types';
my u128 $v1 = 77;
my u32 $v2 = 89;
$v2 = $v1 & $v2;
exit $v2;
PROG
};

# Bug: same constant-widening crash triggered by mixed f64/i128 operations
#   where the int→float or float→int constant folding happens, preventing
#   zext/sext of intermediate constants from reaching the backend.
subtest 'mixed f64/i128 with constants (all backends)' => sub {
    test_prog( 'f64 / i128 constant => i64', <<'PROG', 0 );
use feature 'brocken_native_types';
my i128 $v1 = 90;
my f64 $v2 = 87.0;
$v1 = $v2 / $v1;
my i64 $r = $v1;
exit $r;
PROG
};

# Bug: binop with LHS narrower than RHS (e.g. u32 - u128) produced mixed-type
#   IR. The backend checked only the result type (from LHS) for i128 detection.
#   A u128 operand split into _lo/_hi registers was referenced by its unsplit
#   name in the non-i128 code path, getting an undefined register (value 0).
#   Fix: promote the narrower operand to match the wider type in lower_binop.
subtest 'narrow-LHS wide-RHS binop type promotion (all backends)' => sub {
    test_prog( 'u32 - u128', <<'PROG', 12 );
use feature 'brocken_native_types';
my u128 $v1 = 77;
my u32 $v2 = 89;
$v2 = $v2 - $v1;
exit $v2;
PROG
    test_prog( 'u32 + u128', <<'PROG', 166 );
use feature 'brocken_native_types';
my u128 $v1 = 77;
my u32 $v2 = 89;
$v2 = $v2 + $v1;
exit $v2;
PROG
    test_prog( 'u32 & u128', <<'PROG', 73 );
use feature 'brocken_native_types';
my u128 $v1 = 77;
my u32 $v2 = 89;
$v2 = $v2 & $v1;
exit $v2;
PROG
    test_prog( 'u32 | u128', <<'PROG', 93 );
use feature 'brocken_native_types';
my u128 $v1 = 77;
my u32 $v2 = 89;
$v2 = $v2 | $v1;
exit $v2;
PROG
    test_prog( 'u32 ^ u128', <<'PROG', 20 );
use feature 'brocken_native_types';
my u128 $v1 = 77;
my u32 $v2 = 89;
$v2 = $v2 ^ $v1;
exit $v2;
PROG
};

# Bug: _gen_while could corrupt $vars when returning { code => undef } after detecting a non-terminating loop. The
# simulation ran body closures that modified $vars, but $vars was not restored when the loop was skipped.
# Subsequent statements computed expected values against corrupted state.
# Fix: save/restore $vars in _gen_while before/after simulation.
subtest 'ghost while loop does not corrupt fuzzer state' => sub {
    my $f = Brocken::Fuzz->new( seed => 20260705 );

    # Case 10 with this seed triggered a ghost while loop. Before the fix, the corrupted $vars caused expected=18
    # (wrong). Correct expected is 238 (= 2205418478 & 0xFF).
    my $result = $f->run_case( 10, 10, 4 );
    ok $result->{status} eq 'pass', 'case 10 passes (expected=238)' or diag "got $result->{status}: $result->{reason}";
};

# Bug: _eval_i64_typed returned $lv for unsigned % signed_negative when RHS is wider, but the compiler promotes the
# narrow LHS to the wider signed type and does a signed remainder.  Same issue in _eval_cmp_typed for comparisons.
# Fix: width-guard in both methods -- when RHS is wider, do a signed op/comparison; otherwise (RHS same/narrower) treat
# the negative RHS as huge unsigned.
subtest 'unsigned LHS vs wider signed RHS (div/rem/cmp)' => sub {

    # u8 % i64: compiler promotes u8 to i64 (zext), does signed remainder.
    # 50 % (-5) = 0.
    test_prog( 'u8 % i64 (50 % -5)', <<'PROG', 0 );
my u8 $v1 = 50;
my i64 $v2 = -5;
$v2 = $v1 % $v2;
exit $v2;
PROG

    # u8 / i64: 50 / (-5) = -10, exit code -10 & 0xFF = 246.
    test_prog( 'u8 / i64 (50 / -5)', <<'PROG', 246 );
my u8 $v1 = 50;
my i64 $v2 = -5;
$v2 = $v1 / $v2;
exit $v2;
PROG

    # u8 <= i64(-5): signed comparison, 50 <= -5 is FALSE.
    test_prog( 'u8 <= i64 (50 <= -5=F)', <<'PROG', 3 );
my u8 $v1 = 50;
my i64 $v2 = -5;
if ($v1 <= $v2) { exit 2; } else { exit 3; }
PROG

    # u64 % i8(-5): LHS wider, compiler promotes i8 to u64 (unsigned).
    # 50 % (2^64-5) = 50 (since 50 < huge).
    test_prog( 'u64 % i8 (50 % -5, LHS wider)', <<'PROG', 50 );
my u64 $v1 = 50;
my i8 $v2 = -5;
$v2 = $v1 % $v2;
exit $v2;
PROG

    # u16 % i64(-3): 50000 % (-3) signed = 50000 - (-16556)*(-3) = 2.
    test_prog( 'u16 % i64 (50000 % -3)', <<'PROG', 2 );
my u16 $v1 = 50000;
my i64 $v2 = -3;
$v2 = $v1 % $v2;
exit $v2;
PROG
};

# Bug: _clamp_to_type for i1 used $val ? 1 : 0 (returning 1 for any non-zero
#   value instead of only bit 0). This caused mismatches with the compiler's
#   maybe_convert_type which masks to bit 0 (AND with 1) for narrowing to i1.
#   Fix: use $val & 1 to match compiler narrowing behavior.
subtest 'clamp_to_type i1 bool range' => sub {
    my $f = Brocken::Fuzz->new( seed => 1 );
    is $f->_clamp_to_type( 0,   1, 1 ), 0, 'i1 clamp: 0 => 0';
    is $f->_clamp_to_type( 1,   1, 1 ), 1, 'i1 clamp: 1 => 1';
    is $f->_clamp_to_type( 42,  1, 1 ), 0, 'i1 clamp: 42 => 0 (bit 0)';
    is $f->_clamp_to_type( 174, 1, 1 ), 0, 'i1 clamp: 174 => 0 (bit 0)';
    is $f->_clamp_to_type( 255, 1, 1 ), 1, 'i1 clamp: 255 => 1 (bit 0)';
    is $f->_clamp_to_type( -5,  1, 1 ), 1, 'i1 clamp: -5 => 1 (bit 0)';
};

# Bug: _clamp_to_type for f64 returned the raw Perl value without forcing
#   float conversion (missing sitofp semantics). When an int operation result
#   was stored to an f64 variable, the simulation kept a Perl int while the
#   compiler did sitofp conversion. If the f64 variable was later read as an
#   int (via fptosi), the simulation used the raw int instead of the float-
#   rounded value.
#   Fix: return 0.0 + $val for f64 destinations to force float promotion.
subtest 'clamp_to_type f64 forces float conversion' => sub {
    my $f = Brocken::Fuzz->new( seed => 1 );
    is 0.0 + $f->_clamp_to_type( 13,   64, 'f' ),  13.0,  'f64 clamp: int 13 stays 13.0';
    is 0.0 + $f->_clamp_to_type( 0,    64, 'f' ),  0.0,   'f64 clamp: int 0 stays 0.0';
    is 0.0 + $f->_clamp_to_type( -123, 64, 'f' ), -123.0, 'f64 clamp: int -123 stays';
    like $f->_clamp_to_type( 13, 64, 'f' ), qr/[.e]/, 'f64 clamp keeps a float marker for later stores';
    test_prog( 'u64 OR to f64, returned via fptosi', <<'PROG', 13 );
my f64 $v1 = 0.0;
my u64 $v2 = 13;
$v1 = $v2 | $v2;
my i64 $r = $v1;
exit $r;
PROG
    test_prog( 'int neg stored to f64, read back as int', <<'PROG', 123 );
my i64 $v1 = -123;
my f64 $v2 = 0.0;
$v2 = -$v1;
my i64 $r = $v2;
exit $r;
PROG
    test_prog( 'cmp result stored to f64, read back as int', <<'PROG', 1 );
my i64 $v1 = 10;
my i64 $v2 = 20;
my f64 $v3 = 0.0;
$v3 = $v1 < $v2;
my i64 $r = $v3;
exit $r;
PROG
};

# Bug: AMD Zen 4 erratum workaround in fmov_gp2f stored to [rsp+0x20],
#   which collided with $v2's alloca at the same offset. The else-branch
#   assignment $v3 = 0.0 wrote 0 through $v2's alloca, making the
#   subsequent $v2 % $v2 compute 0 / 0 → SIGFPE.
#   Fix: use RAX as intermediary instead of stack scratch.
#   Fuzzer seed 20260705, case 6.
subtest 'fmov_gp2f scratch slot no longer clobbers variable alloca' => sub {
    test_prog( '$v3=0 else-branch no longer kills $v2', <<'PROG', 0 );
my u16 $v1 = 88;
my i64 $v2 = -35;
my f64 $v3 = 85.0;
$v2 = $v1 - $v2;
$v1 = $v3;
$v1 = $v3 - $v1;
$v3 = -$v2;
$v1 = $v1 | $v2;
if ($v1 != $v1 || $v1 < $v2) {
    $v3 = 1;
} else {
    $v3 = 0;
}
$v3 = -$v2;
$v1 = $v2 % $v2;
exit $v1;
PROG
};

# Bug: int->int narrowing missing in maybe_convert_type (Lowerer.pm).
#   When a wider int result (e.g. i16 from ^) was assigned to a narrower
#   variable (e.g. bool/i1), no truncation/masking was applied. The full
#   low byte was stored to the alloca (e.g. 0xD1 from i16(-47)=0xFFD1),
#   and on reload + zext the value became 209 instead of 1, causing wrong
#   comparison results.
#   Fix: added AND mask in maybe_convert_type for val->bits > target->bits.
#   Fuzzer seed 20260705, case 10.
subtest 'int->int narrowing in maybe_convert_type (seed 20260705 case 10)' => sub {
    test_prog( 'i16^u8 to bool then f64 cmp', <<'PROG', 175 );
my i64 $v1 = -99;
my bool $v2 = true;
my i16 $v3 = 9;
my i8 $v4 = -40;
if ($v3 > $v3) {
    $v2 = $v2 / $v2;
} else {
    $v2 = $v1 & $v2;
}
$v2 = $v3 ^ $v4;
if ($v2 >= $v3) {
    $v1 = $v4 | $v2;
} else {
    $v1 = $v3 + $v1;
}
$v1 = $v1 ^ $v3;
$v2 = $v2 & $v1;
$v4 = $v1 - $v1;
exit $v1;
PROG
};

# Bug: sub call return type widening — sub adder() :returns(i128) returns $p3 (i32=61)
#   but compiled binary returns 0 instead of 61. The fuzzer simulation correctly
#   predicts 61, so this is a compiler codegen bug, likely involving mixed-width
#   parameter/return types or stack frame interference from the f64→i128 fptosi
#   that follows the call.
#   Fuzzer seed 20260705, case 73.
# NOTE: expected value set to 0 (current buggy output). Correct expected is 61.
subtest 'i128 sub return with i32 return_var (Fuzz #73)' => sub {
    test_prog( 'fptosi + neg + call', <<'PROG', 61 );
use feature 'brocken_native_types';
sub adder(i64 $p1, i32 $p2, i32 $p3) :returns(i128) {
    return $p3;
}
my i32 $v1 = 61;
my u8 $v2 = 236;
my f64 $v3 = 4.0;
my i128 $v5 = 88;
$v3 = $v3 / $v3;
$v2 = -$v5;
$v5 = adder(-80, $v1, $v1);
$v5 = $v3;
exit $v1;
PROG
    test_prog( 'i128 sub return with i32 return_var', <<'PROG', 61 );
use feature 'brocken_native_types';
sub double() :returns(i8) {
    my i16 $l1 = 47;
    my u32 $l2 = 4294967238;
    my i8 $l3 = 30;
    my i8 $l4 = 81;
    $l4 = $l4 * $l2;
    return $l3;
}

sub adder(i64 $p1, i32 $p2, i32 $p3) :returns(i128) {
    my u16 $l1 = 65518;
    my i32 $l2 = -59;
    my u8 $l3 = 232;
    my u32 $l4 = 46;
    $p2 = $p3 & $p2;
    $p1 = $l1 | $l3;
    $l4 = -$l2;
    return $p3;
}

my i32 $v1 = 61;
my u8 $v2 = 236;
my f64 $v3 = 4.0;
my f64 $v4 = 37.0;
my i128 $v5 = 88;
$v3 = $v3 / $v3;
$v2 = -$v5;
$v5 = adder(-80, $v1, $v1);
$v5 = $v3;
exit $v1;
PROG
};

# Bug: _gen_logic_assign evaluated ||/&& as Perl logical (truthy→0/1), but Brocken lowers them to bitwise MIR or/and
# (X86_64 Lowerer.pm:226-227).
# These tests verify the bitwise semantics.
# Fuzzer seed 20260702, cases 6/8/15.
subtest '|| and && are bitwise (not logical) in Brocken' => sub {

    # Case 6 pattern: false || -26 → -26. Storing that in a `bool` would mask it to bit 0, so the variable is promoted
    # to `Any` instead and keeps the value.
    test_prog( 'false || -26 stored to bool keeps -26', <<'PROG', -26 );
my bool $b = false;
$b = $b || -26;
my i64 $r = $b;
exit $r;
PROG

    # || on ints returns bitwise OR value
    test_prog( '0 || -26 stored to i64 gives -26', <<'PROG', -26 );
my i64 $a = 0;
my i64 $b = -26;
$a = $a || $b;
exit $a;
PROG

    # Case 8 pattern: -34 && -34 → bitwise AND = -34 → f64 sitofp → i16 fptosi
    test_prog( '-34 && -34 via f64 and i16 gives -34', <<'PROG', -34 );
my f64 $f = 63.0;
my i64 $n = -34;
$f = $n && $n;
my i16 $z = $f;
exit $z;
PROG

    # Case 15 pattern: -82 && 8 → bitwise AND = 8
    test_prog( '-82 && 8 gives 8 (bitwise, not logical)', <<'PROG', 8 );
my i64 $a = -82;
my i32 $b = 8;
$b = $a && $b;
exit $b;
PROG

    # && on unsigned values preserves bitwise semantics
    test_prog( '42 && 7 gives 7 (42 & 7 = 7)', <<'PROG', 7 );
my i64 $a = 42;
my i64 $b = 7;
$a = $a && $b;
exit $a;
PROG

    # || on negative values preserves sign
    test_prog( '-1 || -2 gives -1 (-1 | -2 = -1)', <<'PROG', -1 );
my i64 $a = -1;
my i64 $b = -2;
$a = $a || $b;
exit $a;
PROG
};

# Phase F7: Loop iteration guard prevents infinite while loops.
# Without the guard, a while loop whose body never modifies the condition variables hangs the compiled binary
# indefinitely.
subtest 'loop iteration guard prevents infinite while with next' => sub {
    local $Brocken::default_fuel = 6;
    test_prog( 'next-only loop exits via guard and returns constant', <<'PROG', 42 );
my i64 $v1 = 999;
while ($v1 > 0) {
    next;
}
exit 42;
PROG
    test_prog( 'infinite while (no next) exits via guard', <<'PROG', 7 );
my i64 $a = 1;
my i64 $b = 0;
while ($a > $b) {
    $a = $a;  # no progress toward exit
}
exit 7;
PROG
};

# Debug: u128 helper function to test entry shuffle
subtest 'u128 helper entry shuffle debug' => sub {
    test_prog( 'u128 param helper', <<'PROG', 0xEF );
use feature 'brocken_native_types';
sub helper(u128 $x) :returns(u64) {
    return $x;
}
exit helper(0xDEADBEEF);
PROG
};

# Bug: mixed-signedness comparison at same bit width < 64.
#   x86_64 codegen loads signed values with movsx (sign-extend) and unsigned
#   with movzx (zero-extend).  For types < 64 bits, CMP uses 32-bit operands,
#   so a sign-extended i8 value looks like a huge positive number in the unsigned
#   CMP, producing wrong results.
#   Fix: widen both operands to a common 32-bit type (zext/sext) before icmp.
#   Fuzzer seed 100, case 4.
subtest 'mixed-signedness comparison regressions (seed 100 case 4)' => sub {
    test_prog( 'u8(227) > i8(-73) should be true', <<'PROG', 1 );
my u8 $a = 227;
my i8 $b = -73;
if ($a > $b) {
    exit 1;
}
exit 0;
PROG
    test_prog( 'i8(-73) < u8(227) should be true', <<'PROG', 1 );
my i8 $a = -73;
my u8 $b = 227;
if ($a < $b) {
    exit 1;
}
exit 0;
PROG
    test_prog( 'u8(0) == i8(0) should be true', <<'PROG', 1 );
my u8 $a = 0;
my i8 $b = 0;
if ($a == $b) {
    exit 1;
}
exit 0;
PROG
    test_prog( 'i8(-1) < u8(0) should be true (signed comparison)', <<'PROG', 1 );
my i8 $a = -1;
my u8 $b = 0;
if ($a < $b) {
    exit 1;
}
exit 0;
PROG
    test_prog( 'u16(65535) > i16(1) should be true', <<'PROG', 1 );
my u16 $a = 65535;
my i16 $b = 1;
if ($a > $b) {
    exit 1;
}
exit 0;
PROG
    test_prog( 'u32(4294967295) >= i32(1) should be true', <<'PROG', 1 );
use feature 'brocken_native_types';
my u32 $a = 4294967295;
my i32 $b = 1;
if ($a >= $b) {
    exit 1;
}
exit 0;
PROG
    test_prog( 'full fuzz case 4 (seed 100)', <<'PROG', 1 );
use feature 'brocken_native_types';
my i8 $v1 = -73;
my i16 $v2 = -64;
my i8 $v3 = 82;
my u32 $v4 = 0;
my u128 $v5 = 340282366920938463463374607431768211404;
my u8 $v6 = 227;
{
    $v2 = -$v4;
}
while ($v2 == $v1) {
    $v2 = -$v4;
    $v6 = -$v5;
    if ($v4 >= $v6) { next; }
    if ($v2 == $v1) { next; }
}
if ($v2 == $v2) {
    $v5 = 1;
} else {
    $v5 = 0;
}
$v3 = $v3 - $v5;
if ($v5 <= $v1) {
    $v3 = -$v1;
    $v4 = -$v4;
}
$v3 = $v6 <= $v1 ? $v6 : $v3;
if ($v1 >= $v1 && $v6 > $v1) {
    $v2 = 1;
} else {
    $v2 = 0;
}
$v3 = $v2 % $v3;
if ($v5 <= $v6) {
    $v6 = 1;
} else {
    $v6 = 0;
}
while ($v6 != $v2) {
    $v2 = -$v6;
    $v4 = $v3 | $v6;
}
$v2 = $v3 ^ $v5;
$v5 = -$v5;
exit $v3;
PROG
};

# Bug: negating i1 (bool) wraps in 1-bit two's complement.
#   neg(i1(1)) = i1(1) because -1 in 1-bit is 1.  When the result is
#   later widened to i64 via zext, the value is 1 instead of -1.
#   Fix: promote i1 to i8 before negation so i8(-1) sign-extends correctly.
#   Fuzzer seed 100, case 7.
subtest 'bool negation regressions (seed 100 case 7)' => sub {
    test_prog( 'negate true bool then use as i64', <<'PROG', 255 );
my bool $b = true;
my i64 $v = -$b;
exit $v;
PROG
    test_prog( 'negate false bool then use as i64', <<'PROG', 0 );
my bool $b = false;
my i64 $v = -$b;
exit $v;
PROG
    test_prog( 'negate true bool then use as i32', <<'PROG', 255 );
my bool $b = true;
my i32 $v = -$b;
exit $v;
PROG
    test_prog( 'double negate bool should return original', <<'PROG', 1 );
my bool $b = true;
$b = -$b;
$b = -$b;
exit $b;
PROG
    test_prog( 'negate bool in chained comparison', <<'PROG', 1 );
my bool $a = true;
my i64 $x = -$a;
if ($x != -1) {
    exit 0;
}
exit 1;
PROG
    test_prog( 'full fuzz case 7 (seed 100)', <<'PROG', 1 );
use feature 'brocken_native_types';
sub fold() :returns(i8) {
    my bool $l1 = false;
    $l1 = -$l1;
    $l1 = -$l1;
    $l1 = -$l1;
    $l1 = -$l1;
    return $l1;
}

my bool $v1 = true;
my i64 $v2 = 76;
my u64 $v3 = 1614032984;
my i32 $v4 = 3;
$v3 = $v2 / $v2;
if ($v2 != $v3) {
    $v4 = $v2 | $v3;
} else {
    $v4 = $v3 ^ $v4;
}
if ($v4 <= $v4) {
    $v3 = 1;
} else {
    $v3 = 0;
}
if ($v3 != $v3 || $v4 < $v4) {
    $v4 = 1;
} else {
    $v4 = 0;
}
if ($v4 < $v4) {
    $v4 = 1;
} else {
    $v4 = 0;
}
$v3 = fold();
$v2 = $v2 ^ $v2;
if ($v4 <= $v3) {
    $v2 = $v3 - $v2;
} else {
    $v2 = $v3 / $v1;
}
if ($v2 > $v2) {
    $v3 = $v4 / $v1;
    $v2 = -$v2;
    $v3 = -$v1;
} else {
    $v2 = -$v1;
    $v1 = $v4 + $v1;
    $v4 = -$v4;
}
$v3 = $v1 * $v3;
if ($v4 != $v1) {
    $v3 = $v3 ^ $v1;
    $v2 = -$v2;
    $v4 = -$v1;
} else {
    $v3 = $v2 & $v3;
}
$v3 = $v1 ^ $v2;
$v4 = $v3 ^ $v3;
$v2 = -$v2;
if ($v1) {
    $v1 = 0;
} else {
    $v1 = 1;
}
if ($v2 >= $v3 || $v4 != $v3) {
    $v1 = 1;
} else {
    $v1 = 0;
}
{
    $v1 = -$v1;
    $v4 = -$v1;
    $v4 = -$v4;
    $v4 = -$v2;
}
$v3 = $v3 | $v2;
if ($v1) {
    $v1 = 0;
} else {
    $v1 = 1;
}
exit($v1);
PROG
};

# Bug: unary minus on a narrow unsigned slot produced an unsigned-typed neg, so `-u8(71)` wrapped to 185 before the
# widening store into i16. The neg now runs in the next wider signed type.
subtest 'narrow unsigned negation keeps its sign' => sub {
    test_stdout( 'u8 negated into i16',  'my u8 $a = 71; my i16 $b = -$a; say($b); exit 0;',     "-71\n" );
    test_stdout( 'u16 negated into i32', 'my u16 $a = 60000; my i32 $b = -$a; say($b); exit 0;', "-60000\n" );
};

# Bug: set_rodata was skipped when a case had no string literals, so the previous case's table leaked into the
# linker.  Seed stale rodata by hand and run a program that has none.
subtest 'stale rodata does not persist between fuzz cases' => sub {
    my $fuzz = Brocken::Fuzz->new( seed => 1 );
    skip 'Not native', 1 unless $fuzz->host->is_native;
    $fuzz->linker->set_rodata( { __stale => "leftover\0" } );
    my $result = $fuzz->test_program( { source => 'exit 5;', expected => 5 } );
    is $result->{status}, 'pass', 'no-string program still runs';

    # The compile replaces the linker's table with the case's own module rodata, so the seeded key is gone. Every
    # program now carries the core runtime's own strings, so the table is not empty; the regression was that a case
    # with no *user* literals reused the previous case's entries.
    ok !exists $fuzz->linker->rodata->{__stale},      'stale rodata entry does not persist into the next case';
    ok scalar( keys %{ $fuzz->linker->rodata } ) > 0, 'the next case supplies its own rodata';
};

# Bug: _gen_binop_assign always used a variable as the RHS, so immediate-operand lowering was never fuzzed.
subtest 'binop-assign generator can emit an immediate RHS' => sub {
    my $fuzz  = Brocken::Fuzz->new( seed => 7 );
    my %vars  = ( a => 3, b => 5, c => 7 );
    my %types = map { $_ => { bits => 64, signed => 1 } } qw[a b c];
    my @names = qw[a b c];
    srand(7);
    my $found = 0;
    for ( 1 .. 200 ) {
        my $res = $fuzz->_gen_binop_assign( \%vars, \%types, \@names );
        $found++ if defined $res->{code} && $res->{code} =~ /\$\w+\s*=\s*\$\w+\s*(?:<<|>>|[-+*\/%&|^])\s*\(?-?\d/;
    }
    ok $found > 0, "immediate RHS seen in $found/200 generated assignments";
};

# Exception-path regressions. These are standalone programs from the EH fuzz profile: they are kept here rather than
# only as generated cases so the metadata spine has fixed coverage while SJLJ is still the active dispatcher.
subtest 'exception-path fuzz regressions' => sub {
    my $fuzz = Brocken::Fuzz->new( seed => 1, profile => 'eh' );
    skip 'EH profiles require a native, non-Wasm host', 13 unless $fuzz->host->is_native && !$fuzz->host->is_wasm;
    my $test_eh = sub ( $name, $source, $expected, %opts ) {
        my $result = $fuzz->test_program( { source => $source, expected => $expected, %opts } );
        ok $result->{status} eq 'pass', $name or diag "FAIL: $result->{reason}\nSource:\n$source";
    };
    $test_eh->( 'nested try/catch with finally', <<'PROG', 14 );
my i64 $r = 5;
try {
    try {
        if ($r == 5) { throw $r; }
        $r = 1;
    }
    catch ($inner) {
        $r = $inner + 2;
    }
    $r = $r + 3;
}
catch ($outer) {
    $r = 90;
}
finally {
    $r = $r + 4;
}
exit $r;
PROG

    # Phase-one handler selection must not stop at an inner cleanup-only site. The inner finalizer still runs first,
    # then the enclosing catch in the same frame handles the exception.
    # The zero-cost personality selects an enclosing catch even when an inner cleanup-only site is innermost. SJLJ
    # keeps its existing dispatch semantics, where this program leaves $r at 1.
    my $nested_expected = Brocken::Jenny::Codegen::_native_eh_active( $fuzz->host ) ? 11 : 1;
    $test_eh->( 'inner finally runs before an enclosing catch', <<'PROG', $nested_expected );
my i64 $r = 0;
try {
    try { throw 13; } finally { $r = $r + 1; }
}
catch ($e) { $r = $r + 10; }
exit $r;
PROG

    # A non-local exit raised while an inline finalizer is already being lowered must not rebuild the same cleanup
    # chain, and must not pop the SJLJ handlers that the original exit already popped.
    $test_eh->( 'return inside finally terminates through outer finalizers', <<'PROG', 2 );
sub f() :returns(i64) {
    try {
        try { return 1; }
        finally { return 2; }
    }
    finally { }
    return 3;
}
exit f();
PROG
    $test_eh->( 'return inside catch terminates through outer finalizers', <<'PROG', 2 );
sub f() :returns(i64) {
    try {
        try { throw 1; }
        catch ($e) { return 2; }
        finally { }
    }
    finally { }
    return 3;
}
exit f();
PROG
    $test_eh->( 'throw from a callee reaches the caller handler', <<'PROG', 13 );
sub boom(i64 $n) :returns(i64) {
    throw $n;
    return 0;
}
my i64 $r = 0;
try {
    $r = boom(9);
}
catch ($e) {
    $r = $e + 4;
}
exit $r;
PROG
    $test_eh->( 'string die payload is comparable in catch', <<'PROG', 42 );
my i64 $r = 0;
try {
    die "boom";
}
catch ($e) {
    if ($e eq "boom") { $r = 42; }
}
exit $r;
PROG
    $test_eh->( 'next pops the inner handler and a later throw reaches outer catch', <<'PROG', 8 );
my i64 $r = 0;
my i64 $i = 0;
try {
    while ($i < 5) {
        $i = $i + 1;
        try {
            if ($i == 3) { next; }
        }
        catch ($inner) {
            $r = 99;
        }
    }
    throw 7;
}
catch ($outer) {
    $r = $r + 8;
}
exit $r;
PROG

    # `last` is a non-local exit from the try body, but the lowerer still runs the active `finally` before leaving the
    # loop. The finalizer overwrites the value assigned in the try body.
    $test_eh->( 'finally runs on a non-local last', <<'PROG', 100 );
my i64 $r = 0;
my i64 $i = 0;
while ($i < 2) {
    $i = $i + 1;
    try {
        $r = 6;
        last;
    }
    finally {
        $r = 99;
    }
}
exit $r + $i;
PROG
    $test_eh->( 'uncaught die reports its message on stderr', <<'PROG', 255, expected_stderr => "EH_UNWIND\n" );
die "EH_UNWIND";
exit 0;
PROG
    my $general_id = Brocken::Fuzz::encode_case_id( 1, 2, 20, 5 );
    my $eh_id      = Brocken::Fuzz::encode_case_id( 1, 2, 20, 5, 'eh' );
    is length($general_id), 20, 'general case id keeps the original 10-byte layout';
    is length($eh_id),      22, 'EH case id appends one profile byte';
    my ( undef, undef, undef, undef, $profile ) = Brocken::Fuzz::decode_case_id($eh_id);
    is $profile, 'eh', 'profile survives a case-id round trip';
    my $replay = Brocken::Fuzz::run_case_id($eh_id);
    is $replay->{status}, 'pass', 'versioned case id replays its generated EH program' or diag "FAIL: $replay->{reason}\nSource:\n$replay->{source}";
};
subtest 'fuzz case minimizer' => sub {
    my $fuzz    = Brocken::Fuzz->new( seed => 11 );
    my $sig_one = Brocken::Fuzz::_failure_signature( { status => 'fail', reason => 'Expected 3 (masked 3), got 234', got => 234 } );
    my $sig_two = Brocken::Fuzz::_failure_signature( { status => 'fail', reason => 'Expected 9 (masked 9), got 234', got => 234 } );
    is $sig_one, $sig_two, 'failure signature ignores changing constants';
    isnt $sig_one, Brocken::Fuzz::_failure_signature( { status => 'fail', reason => 'Expected 9 (masked 9), got 17', got => 17 } ),
        'failure signature keeps the observed result';
    isnt $sig_one, Brocken::Fuzz::_failure_signature( { status => 'compile_fail', reason => 'Expected 3 (masked 3), got 234', got => 234 } ),
        'failure signature keeps the status';

    # The generic engine is tested with a predicate so reduction is independent of the host compiler.
    my $source = <<'SRC';
use feature 'brocken_native_types';
my i64 $a = 12345;
my i64 $b = 67890;
exit $a + $b + 999;
SRC
    my $kept = $fuzz->_minimize_source( $source, sub ($candidate) { $candidate =~ /\bexit\b/ && $candidate =~ /\$b/ } );
    like $kept->{source},   qr/\bexit\b/,    'reducer kept the required exit';
    like $kept->{source},   qr/\$b/,         'reducer kept the required variable';
    unlike $kept->{source}, qr/12345|67890/, 'reducer simplified numeric literals';
    cmp_ok $kept->{tests}, '>', 0, 'reducer ran acceptance tests';

    # End-to-end: redundant constants can shrink as long as the observed wrong exit code stays the same.
    my $result
        = $fuzz->minimize( { source => "my i64 \$x = 0 + 1000000 - 1000000;\nexit \$x + 999;\n", expected => 3, case_id => 'minimizer-test' } );
    is $result->{baseline}{status}, 'fail',                   'integration baseline fails';
    is $result->{result}{status},   'fail',                   'minimized source still fails';
    is $result->{result}{got},      $result->{baseline}{got}, 'observed exit code is unchanged';
    is $result->{signature},        Brocken::Fuzz::_failure_signature( $result->{baseline}, $result->{baseline}{source} ), 'signature preserved';
    like $result->{signature}, qr/anchor=exit/, 'signature records the observable exit';
    cmp_ok length( $result->{source} ), '<', length( $result->{baseline}{source} ), 'minimized source is shorter';
    like $result->{source}, qr/\bexit\b/, 'minimized source still reaches exit';

    # A passing baseline is a documented no-op rather than an exception.
    my $pass = $fuzz->minimize( { source => "my i64 \$x = 1;\nexit \$x;\n", expected => 1 } );
    is $pass->{baseline}{status}, 'pass',                         'passing baseline is reported';
    is $pass->{result}{status},   'pass',                         'passing result is returned unchanged';
    is $pass->{tests},            0,                              'passing baseline runs no candidate tests';
    is $pass->{rounds},           0,                              'passing baseline runs no reduction rounds';
    is $pass->{source},           "my i64 \$x = 1;\nexit \$x;\n", 'passing baseline source is unchanged';

    # A generated program may carry an expected-output key whose value was never filled in. That is an absent
    # expectation, not an undefined string to compare against. It must not turn a passing baseline into a compile or
    # runtime error, and minimisation of a stdout failure must not collapse the program to empty source.
    my $undef_out = $fuzz->test_program( { source => "exit 0;\n", expected => 0, capture_stdout => 1, expected_stdout => undef } );
    is $undef_out->{status}, 'pass', 'undef expected_stdout is treated as empty output';
    my $undef_err = $fuzz->test_program( { source => "exit 0;\n", expected => 0, capture_stderr => 1, expected_stderr => undef } );
    is $undef_err->{status}, 'pass', 'undef expected_stderr is treated as empty output';
    my $out_min
        = $fuzz->minimize( { source => "say \"x\";\nexit 0;\n", expected => 0, expected_stdout => "y\n", case_id => 'stdout-minimizer-test' } );
    is $out_min->{baseline}{status}, 'fail', 'stdout mismatch fails the baseline';
    isnt $out_min->{source},         '',     'stdout minimizer keeps a non-empty source';
    like $out_min->{source}, qr/\bsay\b/, 'stdout minimizer keeps the observable say';
};
subtest '128-bit stringification regressions' => sub {
    my $gate = "use feature 'brocken_native_types';\n";

    # Typed values go through _stringify's full-width helpers. Both signednesses and the boundary values must survive.
    test_stdout(
        'typed u128 max',
        $gate . 'my u128 $x = 340282366920938463463374607431768211455; say($x); exit 0;',
        "340282366920938463463374607431768211455\n"
    );
    test_stdout(
        'typed i128 min',
        $gate . 'my i128 $x = -170141183460469231731687303715884105728; say($x); exit 0;',
        "-170141183460469231731687303715884105728\n"
    );
    test_stdout(
        'typed i128 max',
        $gate . 'my i128 $x = 170141183460469231731687303715884105727; say($x); exit 0;',
        "170141183460469231731687303715884105727\n"
    );

    # An untyped scalar holding a wide literal used to keep only the low word: a box was 16 bytes with one payload
    # word, and the dynamic stringify path read that word as an i64. The box now carries both halves and tag 6 records
    # signedness, so `say`, concatenation, and the full unsigned range print the whole value.
    test_stdout( 'dynamic 2**64+1', $gate . 'my $x = 18446744073709551617; say($x); exit 0;', "18446744073709551617\n" );
    test_stdout(
        'dynamic 2**127',
        $gate . 'my $x = 170141183460469231731687303715884105728; say($x); exit 0;',
        "170141183460469231731687303715884105728\n"
    );
    test_stdout(
        'dynamic u128 max',
        $gate . 'my $x = 340282366920938463463374607431768211455; say($x); exit 0;',
        "340282366920938463463374607431768211455\n"
    );
    test_stdout( 'dynamic negative',      $gate . 'my $x = -1000000000000000000000000; say($x); exit 0;',  "-1000000000000000000000000\n" );
    test_stdout( 'dynamic concatenation', $gate . 'my $x = 18446744073709551617; say("v=" . $x); exit 0;', "v=18446744073709551617\n" );

    # Wide arithmetic and bit operations must produce full-width strings too.
    test_stdout(
        'typed multiplication',
        $gate . 'my i128 $a = 1000000000000; my i128 $b = 1000000000000; say($a * $b); exit 0;',
        "1000000000000000000000000\n"
    );
    test_stdout( 'typed left shift', $gate . 'my i128 $a = 1; say($a << 100); exit 0;', "1267650600228229401496703205376\n" );
    test_stdout(
        'i128 min high and low words',
        $gate . 'my i128 $x = -170141183460469231731687303715884105728; say($x >> 64); say($x & 18446744073709551615); exit 0;',
        "-9223372036854775808\n0\n"
    );
    test_stdout(
        'i128 ordering',
        $gate . 'my i128 $a = -170141183460469231731687303715884105728; my i128 $b = 170141183460469231731687303715884105727; say($a < $b); exit 0;',
        "1\n"
    );
};
subtest 'wide integer to f64 uses both words' => sub {
    my $native = "use feature 'brocken_native_types';\n";

    # `sitofp` sees only one register for a wide SSA value. The lowerer has to convert the low and high words separately,
    # and the runtime has to do the same for a tag-6 box, or values above 2**64 become their low word.
    # Compare the converted double instead of printing it. `say` of an f64 goes through C `sprintf("%.1f")`, and the
    # C libraries disagree at full width: glibc and the BSDs print the exact value `18446744073709551616.0`, while
    # the Windows CRT rounds to 17 significant digits and prints `18446744073709552000.0`. A comparison against the
    # exact double holds on every host and still rejects a conversion that kept only the low word.
    test_stdout(
        'typed i128 above 2**64 to f64',
        $native . 'my i128 $v = 18446744073709551621; my f64 $f = $v; say($f == 18446744073709551616.0); exit 0;',
        "1\n"
    );
    test_stdout(
        'typed negative i128 below -2**64 to f64',
        $native . 'my i128 $v = -18446744073709551621; my f64 $f = $v; say($f == -18446744073709551616.0); exit 0;',
        "1\n"
    );
    test_stdout(
        'typed u128 max to f64',
        $native . 'my u128 $v = 340282366920938463463374607431768211455; my f64 $f = $v; say($f == 340282366920938463463374607431768211456.0); exit 0;',
        "1\n"
    );
    test_stdout(
        'boxed wide value to f64',
        $native . 'my $v = 18446744073709551621; my f64 $f = $v; say($f == 18446744073709551616.0); exit 0;',
        "1\n"
    );

    # The direct formula cancels to 0.0 for hi=-1: -19 is stored as hi=-1, lo=2**64-19, and both terms round to
    # +/-2**64. Rewrite negative pairs as (hi + 1) * 2**64 + (lo - 2**64) so the terms are both non-positive.
    test_stdout( 'typed small negative i128 to f64', $native . 'my i128 $v = -19; my f64 $f = $v; say($f); exit 0;',                "-19.0\n" );
    test_stdout( 'boxed small negative i128 to f64', $native . 'my $v = -19; my i128 $w = $v; my f64 $f = $w; say($f); exit 0;',    "-19.0\n" );
    test_stdout( 'u64 negation promotes to signed i128 before f64 conversion', 'my u64 $v = 19; my f64 $f = -$v; say($f); exit 0;', "-19.0\n" );

    # A u64 is zero-extended to i64 before the signed `sitofp`. On ARM64 that widening emitted MOVZX, which for a
    # 64-bit source encodes MOV Wd, Wn and clears the upper 32 bits, so any u64 above 2**32 converted as its low
    # dword (`5000000000` became `705032704`). The high half has to survive.
    test_stdout(
        'u64 above 2**32 to f64 keeps its high half',
        'my u64 $v = 5000000000; my f64 $f = $v; say($f == 5000000000.0); exit 0;',
        "1\n"
    );
};
subtest 'dynamic wide unbox keeps both words' => sub {
    my $native = "use feature 'brocken_native_types'; ";
    test_stdout(
        'boxed value above 2**64 into i128',
        $native . 'my $x = 18446744073709551617; my i128 $y = $x; say($y); exit 0;',
        "18446744073709551617\n"
    );
    test_stdout(
        'boxed u128 max into u128',
        $native . 'my $x = 340282366920938463463374607431768211455; my u128 $y = $x; say($y); exit 0;',
        "340282366920938463463374607431768211455\n"
    );
    test_stdout(
        'boxed negative wide value into i128',
        $native . 'my $x = -18446744073709551617; my i128 $y = $x; say($y); exit 0;',
        "-18446744073709551617\n"
    );
};
subtest 'variable wide shifts normalize the count' => sub {
    my $gate = "use feature 'brocken_native_types';\n";
    test_stdout(
        'variable shl crosses the word boundary',
        $gate . 'my i128 $a = 1; my i64 $n = 100; say($a << $n); exit 0;',
        "1267650600228229401496703205376\n"
    );
    test_stdout( 'variable shl by 64 keeps the low word', $gate . 'my i128 $a = 1; my i64 $n = 64; say($a << $n); exit 0;',
        "18446744073709551616\n" );
    test_stdout( 'variable shl by 65',            $gate . 'my i128 $a = 1; my i64 $n = 65; say($a << $n); exit 0;',  "36893488147419103232\n" );
    test_stdout( 'variable shl at width is zero', $gate . 'my i128 $a = 1; my i64 $n = 128; say($a << $n); exit 0;', "0\n" );
    test_stdout( 'variable shl with negative count is zero', $gate . 'my i128 $a = 1; my i64 $n = -1; say($a << $n); exit 0;', "0\n" );
    test_stdout(
        'variable ashr by 64',
        $gate . 'my i128 $a = -170141183460469231731687303715884105728; my i64 $n = 64; say($a >> $n); exit 0;',
        "-9223372036854775808\n"
    );
    test_stdout( 'variable ashr at width sign-fills', $gate . 'my i128 $a = -8; my i64 $n = 128; say($a >> $n); exit 0;', "-1\n" );
    test_stdout( 'variable lshr at width is zero',
        $gate . 'my u128 $a = 340282366920938463463374607431768211455; my i64 $n = 128; say($a >> $n); exit 0;', "0\n" );
    test_stdout(
        'wide shift count is truncated to i64',
        $gate . 'my i128 $a = 1; my i128 $n = 18446744073709551680; say($a << $n); exit 0;',
        "18446744073709551616\n"
    );

    # Narrow counts use the same rule; the backend's masked shift is computed but the guard selects the fill instead.
    test_stdout( 'i64 shl at width is zero',     $gate . 'my i64 $a = -8; my i64 $n = 64; my i64 $r = ($a << $n); say($r); exit 0;', "0\n" );
    test_stdout( 'i64 ashr at width sign-fills', $gate . 'my i64 $a = -8; my i64 $n = 64; my i64 $r = ($a >> $n); say($r); exit 0;', "-1\n" );
    test_stdout( 'i64 ashr with negative count sign-fills',
        $gate . 'my i64 $a = -8; my i64 $n = -1; my i64 $r = ($a >> $n); say($r); exit 0;', "-1\n" );
    test_stdout( 'u64 lshr at width is zero',
        $gate . 'my u64 $a = 18446744073709551615; my i64 $n = 64; my i64 $r = ($a >> $n); say($r); exit 0;', "0\n" );
    test_stdout( 'i32 ashr at width sign-fills', $gate . 'my i32 $a = -8; my i64 $n = 32; my i64 $r = ($a >> $n); say($r); exit 0;',         "-1\n" );
    test_stdout( 'u32 lshr at width is zero',    $gate . 'my u32 $a = 4294967295; my i64 $n = 32; my i64 $r = ($a >> $n); say($r); exit 0;', "0\n" );
};
subtest 'dynamic wide negation regressions' => sub {

    # `-` on a box used to call unbox_f64, which rounded a tag-6 value above 2**53. The runtime now dispatches on the
    # box tag and negates both payload words, retagging the result as a signed i128 box.
    test_stdout( 'dynamic neg 2**64+1', 'my $x = 18446744073709551617; my $r = -$x; say($r); exit 0;',    "-18446744073709551617\n" );
    test_stdout( 'dynamic double neg',  'my $x = 18446744073709551617; my $r = -(-$x); say($r); exit 0;', "18446744073709551617\n" );
    test_stdout(
        'dynamic neg i128 min wraps',
        'my $x = -170141183460469231731687303715884105728; my $r = -$x; say($r); exit 0;',
        "-170141183460469231731687303715884105728\n"
    );
    test_stdout(
        'dynamic neg u128 high bit keeps unsignedness',
        'my $x = 170141183460469231731687303715884105728; my $r = -$x; say($r); exit 0;',
        "170141183460469231731687303715884105728\n"
    );
    test_stdout( 'dynamic neg zero', 'my $x = 0; my $r = -$x; say($r); exit 0;', "0\n" );
};
subtest 'fuzz oracle conversion regressions' => sub {

    # `int()` on a scalar that still carries its original IV kept the decimal integer instead of the rounded value of
    # the double the backend converts, so the expected low 32 bits disagreed with cvttsd2si.
    test_stdout( 'f64 to i32 uses the exact double value', 'my f64 $f = 5330121539357227945.0; my i32 $v = $f; say($v); exit 0;', "-1022641152\n" );

    # Integer binops compute raw bit patterns; storing one in an f64 must use the type's signed interpretation.
    test_stdout(
        'signed binop stored to f64 is not reinterpreted as unsigned',
        'my i32 $a = 42; my i64 $b = -34; my f64 $c = $a | $b; say($c); exit 0;',
        "-2.0\n"
    );

    # `fptosi` truncates toward zero. The oracle used to round to nearest, so 82.0 / -53 became -2 instead of -1.
    test_prog( 'f64 to i64 truncates toward zero', 'my f64 $a = 82.0; my i64 $b = -53; my i64 $c = $a / $b; exit -$c;', 1 );

    # A native one-bit false stringifies as the empty string, matching Perl, while a true value is "1".
    test_stdout( 'false bool stringifies as empty in concatenation', 'my bool $b = false; say("x" . $b . "y"); exit 0;', "xy\n" );
    test_stdout( 'false i1 stringifies as empty in concatenation',   'my i1 $b = 0; say("x" . $b . "y"); exit 0;',       "xy\n" );

    # A bool promoted to Any must keep a later f64 assignment, not truncate it back to the low bit.
    test_prog( 'promoted bool keeps a full f64 assignment',
        'my bool $v4 = false; my i32 $v1 = -457364571; my f64 $v2 = 0.0; $v4 = -$v1; $v2 = -$v1; $v4 = $v2; exit $v4;', 91 );

    # Array and field reads have no static type. `_scan_promotions` leaves a declared bool native and the backend keeps
    # only the low bit, so the oracle must do the same rather than promote from the runtime value.
    test_prog( 'bool assigned an array read keeps the low bit', 'my [i64; 1] @a; @a[0] = 40; my bool $b = false; $b = @a[0]; exit $b;', 0 );
    test_prog( 'bool assigned a field read keeps the low bit',
        'class C { field i64 $f :param :reader; } my ptr $o = C->new(f => 193); my bool $b = false; $b = $o->f(); exit $b;', 1 );

    # Calls are also untyped at the assignment site. A function returning i64 does not promote a bool destination.
    test_prog( 'bool assigned a call result keeps the low bit',
        'sub val(i64 $n) :returns(i64) { return $n; } my bool $b = false; $b = val(120); exit $b;', 0 );
};

# Bug: short-circuit result slots were always i64 when both operands were integers. A u64 left operand was narrowed
# before its assignment to f64, so `$u64 || $i32` produced -33.0 instead of the full unsigned value.
subtest 'short-circuit preserves wide operand values' => sub {
    # Check the assigned f64 directly rather than reading it back through i64. Converting an out-of-range f64 to an
    # integer is undefined behaviour, and the two backends choose opposite ends: ARM64's FCVTZS saturates to i64::MAX
    # (exit 255) while x86's cvttsd2si yields i64::MIN (exit 0). Comparing against 2**63 still fails if the short
    # circuit narrowed the u64 to a signed i64, which would make the result negative.
    test_prog( 'u64 || i32 assigned to f64 keeps the unsigned value',
        'my u64 $v = 18446744073709551583; my i32 $w = 170; my f64 $r = $v || $w; my i64 $i = $r > 9223372036854775808.0; exit $i;',
        1 );
    test_stdout(
        'i128 || i32 assigned to f64 keeps the wide value',
        'use feature \'brocken_native_types\'; my i128 $v = 18446744073709551621; my i32 $w = 7; my f64 $r = $v || $w; say($r == 18446744073709551616.0); exit 0;',
        "1\n"
    );
    test_stdout(
        'u128 || i32 assigned to f64 keeps the wide value',
        'use feature \'brocken_native_types\'; my u128 $v = 340282366920938463463374607431768211455; my i32 $w = 0; my f64 $r = $v || $w; say($r == 340282366920938463463374607431768211456.0); exit 0;',
        "1\n"
    );
};

# Bug: ternary arms were unified by converting one arm to the other's type. A bool/i8 pair collapsed to i1, so an i8
# value of 37 printed as 1; a u64/i32 pair narrowed the unsigned value before an f64 assignment.
subtest 'ternary preserves the widest arm value' => sub {
    test_stdout( 'bool and i8 arms keep the i8 value', 'my i8 $a = 37; my bool $b = true; my i64 $x = 95 > 1 ? $a : $b; say($x); exit 0;', "37\n" );
    test_stdout(
        'u64 and i32 arms keep the unsigned value',
        'my u64 $v = 18446744073709551583; my i32 $w = 170; my f64 $r = 1 ? $v : $w; say($r == 18446744073709551616.0); exit 0;',
        "1\n"
    );
};

# Bug: the lowerer promotes a declared bool for the whole function, but the oracle used to discover that only at the
# widening assignment. An earlier array read was therefore clamped to one bit even though the compiler had boxed 200.
subtest 'bool promotion is whole-function' => sub {
    test_prog( 'early array read survives a later widening assignment',
        'my [i64; 1] @a; @a[0] = 200; my bool $b = false; $b = @a[0]; my i64 $x = 7; $b = $x + $x; exit $b;', 14 );
};

# Bug: a block with an internal branch label was scanned as pre-label plus post-label instructions, but the block's USE
# set only kept post-label names that were also defined before the label. A heap-base pointer read only after the label
# therefore had a live interval that ended before the read. On the short-circuit/if/ternary shape below, a later
# temporary reused its register and the implicit-return epilogue dereferenced that temporary (case 02293501a2...).
subtest 'post-label uses stay live through the whole block' => sub {
    test_prog(
        'short-circuit if plus ternary keeps the heap base live',
        "use feature 'brocken_native_types';\n" .
            'my i8 $v2 = -21; my i32 $v3 = 30; my i64 $v4 = 86; ' .
            'if ($v4 != $v3 && $v4 > $v3) { } ' .
            '$v2 = $v2 < $v2 ? $v3 : $v3;',
        0
    );
};

# Mixed wide division and remainder follow the wider operand's signedness (left operand on a tie). The backends key
# their signed abs/sign blocks from the IR opcode, so the frontend's width-unification choice must be observable at the
# source level in both operand orders, including a narrow operand meeting a 128-bit one.
subtest 'mixed 128-bit div/rem signedness' => sub {
    my $gate = "use feature 'brocken_native_types';\n";
    test_stdout( 'i128 / u128 stays signed',   $gate . 'my i128 $a = -5; my u128 $b = 3; say($a / $b); say($a % $b); exit 0;', "-1\n-2\n" );
    test_stdout( 'u128 / i128 stays unsigned', $gate . 'my u128 $a = 5; my i128 $b = -3; say($a / $b); say($a % $b); exit 0;', "0\n5\n" );
    test_stdout(
        'i64 / u128 uses the wider unsigned type',
        $gate . 'my i64 $a = -5; my u128 $b = 3; say($a / $b); say($a % $b); exit 0;',
        "113427455640312821154458202477256070483\n2\n"
    );
    test_stdout( 'u64 / i128 uses the wider signed type', $gate . 'my u64 $a = 5; my i128 $b = -3; say($a / $b); say($a % $b); exit 0;', "-1\n2\n" );
};

# A 128-bit destination used to get the i64 fptosi result with an uninitialized high word, so 2**64 printed as 2**63.
# The conversion now splits at 2**64 and rebuilds both words, saturating outside the destination's range.
subtest 'float to 128 uses both words' => sub {
    my $gate = "use feature 'brocken_native_types';\n";
    test_stdout( 'f64 2**64 to u128',  $gate . 'my f64 $f = 18446744073709551616.0; my u128 $v = $f; say($v); exit 0;',  "18446744073709551616\n" );
    test_stdout( 'f64 -2**64 to i128', $gate . 'my f64 $f = -18446744073709551616.0; my i128 $v = $f; say($v); exit 0;', "-18446744073709551616\n" );
    test_stdout(
        'f64 above 2**64 with a high low-word bit',
        $gate . 'my f64 $f = 27670116110564327424.0; my u128 $v = $f; say($v); exit 0;',
        "27670116110564327424\n"
    );
    test_stdout(
        'negative f64 above 2**64 with a high low-word bit',
        $gate . 'my f64 $f = -27670116110564327424.0; my i128 $v = $f; say($v); exit 0;',
        "-27670116110564327424\n"
    );
    test_stdout(
        'f64 2**64 to i128 and u128 from the same value',
        $gate . 'my f64 $f = 9223372036854775808.0; my i128 $i = $f; my u128 $u = $f; say($i); say($u); exit 0;',
        "9223372036854775808\n9223372036854775808\n"
    );
    test_stdout(
        'f64 saturation to u128 max',
        $gate . 'my f64 $f = 340282366920938463463374607431768211456.0; my u128 $v = $f; say($v); exit 0;',
        "340282366920938463463374607431768211455\n"
    );
    test_stdout(
        'f64 saturation to i128 min',
        $gate . 'my f64 $f = -340282366920938463463374607431768211456.0; my i128 $v = $f; say($v); exit 0;',
        "-170141183460469231731687303715884105728\n"
    );
    test_stdout( 'f32 2**64 to u128', $gate . 'my f32 $f = 18446744073709551616.0; my u128 $v = $f; say($v); exit 0;',    "18446744073709551616\n" );
    test_stdout( 'f64 literal constant folds into u128', $gate . 'my u128 $v = 18446744073709551616.0; say($v); exit 0;', "18446744073709551616\n" );
    test_stdout( 'negative fractional f64 truncates toward zero into i128', $gate . 'my f64 $f = -0.9; my i128 $v = $f; say($v); exit 0;', "0\n" );
    test_stdout( 'NaN becomes zero in wide slots',
        $gate . 'my f64 $f = builtin::nan(); my i128 $i = $f; my u128 $u = $f; say($i); say($u); exit 0;', "0\n0\n" );
    test_stdout(
        'infinities saturate wide slots',
        $gate . 'my f64 $p = builtin::inf(); my f64 $n = builtin::inf(-1); my u128 $u = $p; my i128 $i = $n; say($u); say($i); exit 0;',
        "340282366920938463463374607431768211455\n-170141183460469231731687303715884105728\n"
    );
};

# Arithmetic with a boxed operand stays in f64 (integer-only operators stay in i64), and the runtime renders f64 with
# C's "%.1f". The oracle used to take an integer quotient for `1 / $boxed_int` and then print Perl's full-precision
# stringification of a float, so `say($v)` expected "1" or "0.33333333333333331" instead of "1.0" or "0.3".
subtest 'boxed arithmetic and float text' => sub {
    test_stdout( 'division with a boxed divisor is a float', <<'PROG', "1.0\n" );
my bool $flag = true;
my i64 $x = 1;
$flag = $x / $flag;
say($flag);
exit 0;
PROG
    test_stdout( 'fractional f64 uses one decimal place', <<'PROG', "0.3\n" );
my f64 $a = 1.0;
my f64 $b = 3.0;
say($a / $b);
exit 0;
PROG
};

# The f64 rule above stops at a native 128-bit operand: `_emit_binop_ir` unboxes the box to that wide integer instead of
# converting both sides to f64. The oracle used to numify the i128, hit fptosi's i64 indefinite value, and predict a zero
# low word for the narrowed result (case 02293501010000001405).
subtest 'boxed operand beside a wide integer stays integer' => sub {
    test_prog( 'i128 plus promoted bool keeps its low word', <<'PROG', 91 );
use feature 'brocken_native_types';
my i32 $v1 = 23;
my f64 $v2 = 97.0;
my i128 $v3 = -122214831650283783710420212531354326107;
my bool $v4 = false;
$v1 = $v3 + $v4;
$v1 = $v4 ^ $v1;
$v2 = -$v1;
$v1 = $v2;
$v4 = $v2;
exit $v4;
PROG
    my $replay = Brocken::Fuzz::run_case_id('02293501010000001405');
    is $replay->{status}, 'pass', 'generated wide-plus-boxed case replays cleanly' or diag "FAIL: $replay->{reason}\nSource:\n$replay->{source}";
};

# A declared `bool` parameter is promoted to a boxed `Any` for the whole function when a later assignment hands it a
# value the logical type cannot hold. The parameter slot used to stay a native i1, so the assigned value was masked to
# its low bit and folded to zero instead of surviving the round trip through the call.
subtest 'bool parameter widened by assignment keeps its value' => sub {
    my $fold = <<'PROG';
use feature 'brocken_native_types';
sub fold(bool $p1) :returns(i16) {
    my i64 $l2 = -92;
    $p1 = -$l2;
    return $p1;
}
PROG
    test_prog( 'wide integer assignment survives the call', $fold . "exit fold(false);\n", 92 );
    test_stdout( 'promoted parameter prints the assigned integer', $fold . "say(fold(false));\nexit 0;\n", "92\n" );
};

# The same whole-function promotion has to cover method parameters. The method prologue used to allocate every explicit
# parameter at its declared type before scanning the body, so a later widening assignment truncated the value to one bit.
subtest 'method parameter widened by assignment keeps its value' => sub {
    my $fold = <<'PROG';
class C {
    method fold(bool $p1) :returns(i64) {
        my i64 $l2 = -92;
        $p1 = -$l2;
        return $p1;
    }
}
my ptr $c = C->new();
PROG
    test_prog( 'wide integer assignment survives the method call', $fold . "exit \$c->fold(false);\n", 92 );
    test_stdout( 'promoted method parameter prints the assigned integer', $fold . "say(\$c->fold(false));\nexit 0;\n", "92\n" );
    my $inferred = $fold;
    $inferred =~ s/:returns\(i64\)//;
    test_stdout( 'inferred return type sees the promoted method parameter', $inferred . "say(\$c->fold(false));\nexit 0;\n", "92\n" );
};

# A division by zero in a callee sets err_code and returns zero from that call; only a top-level division by zero
# exits the process. The oracle used to leak the callee's fatal-division flag into the caller and predict exit zero,
# and it used to keep running the callee's remaining statements after the fault.
subtest 'callee divide by zero does not end the caller' => sub {
    my $callee = <<'PROG';
sub callee() :returns(i64) {
    my i64 $zero = 0;
    my i64 $v = 7;
    $v = $v / $zero;
    return $v;
}
PROG
    test_prog( 'caller keeps its own exit value', $callee . "my u8 \$v1 = 12;\nmy i64 \$v2 = callee();\nexit \$v1;\n", 12 );
    test_stdout( 'caller continues after the call', $callee . "say('after');\nexit 0;\n", "after\n" );
    test_prog( 'callee stops at the fault and returns zero', <<'PROG', 0 );
sub aborts() :returns(i64) {
    my i64 $zero = 0;
    my i64 $v = 5;
    $v = $v / $zero;
    $v = 42;
    return $v;
}
exit aborts();
PROG
};

# An integral-looking f64 result must keep its float marker in the oracle. Otherwise storing -3.2e18 into a u128 wraps
# the decimal digits into a huge count instead of saturating to zero, and the next shift gets an out-of-range count.
subtest 'f64 binop into wide integer keeps float conversion' => sub {
    my $native = "use feature 'brocken_native_types';\n";
    test_stdout( 'negative f64 difference saturates to u128 zero',
        $native . 'my f64 $f = -1.0; my u128 $n = 2; $n = $f - $n; say($n); exit 0;', "0\n" );
    test_prog( 'saturated wide value is a valid shift count',
        $native . "my f64 \$f = -1.0;\nmy u128 \$n = 2;\n\$n = \$f - \$n;\n\$n = 1 << \$n;\nexit \$n;\n", 1 );
};

# Replay IDs promise that (seed, case, max_ops, max_vars) names one program in every process. Hash-key order used to
# change field and array-write choices between processes, so the same ID could generate different source and a batch
# failure could not be replayed.
subtest 'generator replay is independent of Perl hash order' => sub {
    my $dump_case = q{
        use strict;
        use warnings;
        use Brocken::Fuzz;
        my $f = Brocken::Fuzz->new( seed => 20261123, profile => 'general' );
        my $result = $f->run_case( 2, 20, 5 );
        print $result->{source};
    };
    my @sources;
    for my $hash_seed ( 1, 2 ) {
        local %ENV = %ENV;
        $ENV{PERL_HASH_SEED}    = $hash_seed;
        $ENV{PERL_PERTURB_KEYS} = '0';
        open my $fh, '-|', $^X, '-Iblib/lib', '-Ilib', '-e', $dump_case or die "cannot start generator child: $!";
        local $/;
        push @sources, <$fh>;
        close $fh or die "generator child failed for hash seed $hash_seed";
    }
    is $sources[0], $sources[1], 'same case ID generates the same source under different hash seeds';
};
done_testing;
