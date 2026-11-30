use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Test2::Tools::Brocken qw[answers];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

# The x86-64 converter emitted the double form of every int/float conversion
# regardless of the float width: `F2 0F 2A` (cvtsi2sd) for int->float and `F2 0F 2C` (cvttsd2si) for float->int. The
# single-precision forms are the same opcodes under an `F3` prefix, so an f32 was converted by reading or writing eight
# bytes of a four-byte value. f64 worked, which is why the existing sitofp/fptosi tests all passed.
#
# Kept to values a single 32-bit compare can hold: `==` against a literal above
# 2^31 is a separate x86-64 immediate bug, tracked in TODO.md.
#
# `answers` runs this on every target it can drive: the host, the cross targets when BROCKEN_SYSROOT_* is set, and Wasm
# when a runner is on PATH. A target whose tooling is absent is left out, so a host-only machine still runs.
subtest 'float to integer, both widths' => sub {
    for my $ty (qw[f32 f64]) {
        answers( "my $ty \$t = 1.5; my i32 \$j = \$t; exit \$j == 1 ? 1 : 0;",   1, "$ty 1.5 -> i32 1" );
        answers( "my $ty \$t = 3.9; my i32 \$j = \$t; exit \$j == 3 ? 1 : 0;",   1, "$ty 3.9 truncates to 3" );
        answers( "my $ty \$t = 42.0; my i64 \$j = \$t; exit \$j == 42 ? 1 : 0;", 1, "$ty 42.0 -> i64" );
    }
};
subtest 'truncation goes toward zero, not to minus infinity' => sub {
    for my $ty (qw[f32 f64]) {
        answers( "my $ty \$t = -3.9; my i32 \$j = \$t; exit \$j == -3 ? 1 : 0;", 1, "$ty -3.9 -> -3" );
        answers( "my $ty \$t = -0.5; my i32 \$j = \$t; exit \$j == 0 ? 1 : 0;",  1, "$ty -0.5 -> 0" );
        answers( "my $ty \$t = 0.5; my i32 \$j = \$t; exit \$j == 0 ? 1 : 0;",   1, "$ty 0.5 -> 0" );
    }
};
subtest 'a conversion is masked to the destination width' => sub {

    # A destination narrower than the converter produces needs the same mask the integer path already applies. An fptosi
    # typed at a narrow destination still lowers to a full-width convert, so the bits above the destination survived
    # into a slot only a byte wide: `my f64 $t = 24.0;` stored into a one-bit slot came back as 24 rather than 0.
    #
    # `i1` holds bit 0 of the truncated value, which is this compiler's convention for a one-bit destination and is what
    # the integer path does (`i64 24` gives 0). It is not truthiness: 24.0 is falsy here because 24 & 1 is 0, not
    # because 24.0 is zero. Asserting the integer cases next to the float ones is what keeps the two sources from
    # drifting apart again. The one-bit destination is `i1`, the raw width; `bool` is logical and does not narrow -- a
    # `bool` handed a value a one-bit slot cannot hold is promoted to `Any` so the value survives (10400_lowerer.t).
    for my $ty (qw[f32 f64]) {
        answers( "my i1 \$b = false; my $ty \$t = 24.0; \$b = \$t; exit \$b;", 0, "$ty 24.0 -> i1 0" );
        answers( "my i1 \$b = false; my $ty \$t = 7.0; \$b = \$t; exit \$b;",  1, "$ty 7.0 -> i1 1" );
        answers( "my i1 \$b = false; my $ty \$t = -1.0; \$b = \$t; exit \$b;", 1, "$ty -1.0 -> i1 1" );
        answers( "my i1 \$b = false; my $ty \$t = 0.5; \$b = \$t; exit \$b;",  0, "$ty 0.5 -> i1 0" );
    }
    answers( 'my i1 $b = false; my i64 $x = 24; $b = $x; exit $b;',              0, 'i64 24 -> i1 0' );
    answers( 'my i1 $b = false; my i64 $x = 7; $b = $x; exit $b;',               1, 'i64 7 -> i1 1' );
    answers( 'my i1 $b = false; my i64 $x = -1; $b = $x; exit $b;',              1, 'i64 -1 -> i1 1' );
    answers( 'my i8 $x = 0; my f64 $t = 300.5; $x = $t; exit $x == 44 ? 1 : 0;', 1, 'f64 300.5 -> i8 44' );
};
subtest 'integer to float, both widths' => sub {
    for my $ty (qw[f32 f64]) {
        answers( "my i32 \$x = 42; my $ty \$y = \$x; exit \$y == 42.0 ? 1 : 0;", 1, "i32 42 -> $ty" );
        answers( "my i32 \$x = -5; my $ty \$y = \$x; exit \$y == -5.0 ? 1 : 0;", 1, "i32 -5 -> $ty" );
        answers( "my i64 \$x = 7; my $ty \$y = \$x; exit \$y == 7.0 ? 1 : 0;",   1, "i64 7 -> $ty" );
        answers( "my i64 \$x = -5; my $ty \$y = \$x; exit \$y == -5.0 ? 1 : 0;", 1, "i64 -5 -> $ty" );
    }
};
subtest 'a value stored and reloaded through the slot still converts' => sub {

    # The failure mode was reading the wrong width, so it only shows up once the value has made the round trip through
    # memory rather than sitting in a register the whole way.
    for my $ty (qw[f32 f64]) {
        answers( "my $ty \$a = 6.0; my i32 \$j = \$a; my i32 \$k = \$j; exit \$k == 6 ? 1 : 0;", 1, "$ty 6.0 -> i32 -> i32" );
        answers( "my i32 \$x = 6; my $ty \$a = \$x; my i32 \$j = \$a; exit \$j == 6 ? 1 : 0;",   1, "i32 -> $ty -> i32" );
    }
};
subtest '2^24 stays exact in f32, which has 24 bits of significand' => sub {
    answers( 'my f32 $t = 16777216.0; my i64 $j = $t; exit $j == 16777216 ? 1 : 0;', 1, 'f32 2^24 -> i64' );
    answers( 'my i64 $x = 16777216; my f32 $y = $x; exit $y == 16777216.0 ? 1 : 0;', 1, 'i64 2^24 -> f32' );
};
subtest 'conversion is exact in both directions through an integer' => sub {
    answers( 'my f32 $t = 2.5; my i64 $j = $t; my f64 $d = $j; exit $d == 2.0 ? 1 : 0;', 1, 'f32 2.5 -> i64 -> f64' );
};
subtest 'float to 128 uses both words on every target' => sub {

    # Compare against a wide literal variable rather than an immediate: the latter still has a separate x86-64
    # large-immediate limitation, and these cases are about the conversion itself. `answers` drives the host plus any
    # configured cross/Wasm targets, so a backend that only writes the low word fails here.
    my $gate = "use feature 'brocken_native_types';\n";
    answers( $gate . 'my f64 $t = 18446744073709551616.0; my u128 $v = $t; my u128 $e = 18446744073709551616; exit($v == $e ? 1 : 0);',
        1, 'f64 2^64 -> u128' );
    answers( $gate . 'my f64 $t = -18446744073709551616.0; my i128 $v = $t; my i128 $e = -18446744073709551616; exit($v == $e ? 1 : 0);',
        1, 'f64 -2^64 -> i128' );
    answers( $gate . 'my f64 $t = 27670116110564327424.0; my u128 $v = $t; my u128 $e = 27670116110564327424; exit($v == $e ? 1 : 0);',
        1, 'f64 3*2^62 + 2^64 -> u128' );
    answers( $gate . 'my f32 $t = 18446744073709551616.0; my u128 $v = $t; my u128 $e = 18446744073709551616; exit($v == $e ? 1 : 0);',
        1, 'f32 2^64 -> u128' );
    answers(
        $gate .
            'my f64 $t = 340282366920938463463374607431768211456.0; my u128 $v = $t; my u128 $e = 340282366920938463463374607431768211455; exit($v == $e ? 1 : 0);',
        1,
        'f64 2^128 saturates to u128 max'
    );
    answers( $gate . 'my f64 $t = builtin::nan(); my u128 $v = $t; exit($v == 0 ? 1 : 0);', 1, 'NaN -> u128 zero' );
    answers( $gate . 'my f64 $t = builtin::inf(); my u128 $v = $t; my u128 $e = 340282366920938463463374607431768211455; exit($v == $e ? 1 : 0);',
        1, 'inf -> u128 max' );
    answers( $gate . 'my f64 $t = builtin::inf(-1); my i128 $v = $t; my i128 $e = -170141183460469231731687303715884105728; exit($v == $e ? 1 : 0);',
        1, '-inf -> i128 min' );
};
done_testing;
