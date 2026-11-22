use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[answers executable_targets];
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub native_case { answers( $_[0], $_[1], $_[2], targets => [@native_targets] ) }

# `++`/`--` (spec 4.4). A native numeric slot is stepped with a plain load/add/store. A `String` slot takes the
# magical ASCII increment for `++` (Perl's carry rules) or a numeric decrement for `--`. An owned dynamic (`Any`)
# slot -- a local, an `Any` field, an owned `Any` array element, or a hash element -- is stepped by the runtime, which
# carries the owning-store contract and returns the pre- or post-value as an owned reference. A borrowed `Any`
# parameter is promoted to an owned slot first, so the caller's box is never released.
subtest 'native integer pre- and post-increment/decrement' => sub {
    answers( 'my i64 $i = 5; exit $i++;',                 5, 'postfix increment yields the pre-value' );
    answers( 'my i64 $i = 5; exit ++$i;',                 6, 'prefix increment yields the post-value' );
    answers( 'my i64 $i = 5; exit $i--;',                 5, 'postfix decrement yields the pre-value' );
    answers( 'my i64 $i = 5; exit --$i;',                 4, 'prefix decrement yields the post-value' );
    answers( 'my i64 $i = 5; $i++; ++$i; --$i; exit $i;', 6, 'a run of steps leaves the slot stepped once per operator' );
    answers( 'my i64 $i = 0; my i64 $a = $i++; my i64 $b = $i++; exit $a * 10 + $b;',
        1, 'consecutive postfix steps each read the value before their own step' );
    answers( 'my i64 $i = 5; my i64 $j = -$i++; exit $j + $i;', 1, 'unary minus binds looser than postfix increment' );
};
subtest 'float slots step by one' => sub {
    answers( 'my f64 $f = 1.5; ++$f; exit ($f == 2.5) ? 1 : 0;',        1, 'prefix increment of a float' );
    answers( 'my f64 $f = 1.5; $f++; exit ($f == 2.5) ? 1 : 0;',        1, 'postfix increment of a float' );
    answers( 'my f64 $f = 1.5; $f--; --$f; exit ($f == -0.5) ? 1 : 0;', 1, 'decrement of a float' );
    answers( 'my f64 $f = 1.5; my f64 $g = $f++; exit ($g == 1.5 && $f == 2.5) ? 1 : 0;', 1,
        'postfix float yields the pre-value and steps the slot' );
};
subtest 'Any slots step numerically' => sub {
    answers( 'my Any $x = 5; my Any $y = $x++; exit $y + $x;', 11, 'Any postfix increment' );
    answers( 'my Any $x = 5; my Any $y = ++$x; exit $y + $x;', 12, 'Any prefix increment' );
    answers( 'my Any $x = 5; my Any $y = $x--; exit $y + $x;', 9,  'Any postfix decrement' );
    answers( 'my Any $x = 5; my Any $y = --$x; exit $y + $x;', 8,  'Any prefix decrement' );
    answers( 'my Any $x; $x++; exit $x;',                      1,  'undef increments to 1' );
    native_case( 'my Any $x; $x--; exit $x;', 255, 'undef decrements to -1' );
};
subtest 'Any wide boxes step at full 128-bit width' => sub {

    # Wasm's linker still has no `sprintf` import, and dynamic stringification builds an eager `%f` arm; these cases
    # therefore pin the allocator/boxing behavior on native targets. Wasm tag-6 layout is covered by the channel test.
    native_case(
        'my Any $x = 18446744073709551617; $x++; exit ("$x" eq "18446744073709551618") ? 1 : 0;',
        1, 'tag-6 increment keeps the high word'
    );
    native_case(
        'my Any $x = 18446744073709551617; my Any $y = $x++; exit ("$y" eq "18446744073709551617" && "$x" eq "18446744073709551618") ? 1 : 0;',
        1, 'tag-6 postfix increment returns the pre-value and steps the slot'
    );
    native_case(
        'my Any $x = 18446744073709551615; $x++; exit ("$x" eq "18446744073709551616") ? 1 : 0;',
        1, 'tag-6 increment crosses the 64-bit boundary'
    );
    native_case(
        'my Any $x = 340282366920938463463374607431768211455; $x++; exit ("$x" eq "0") ? 1 : 0;',
        1, 'u128 increment wraps at its maximum'
    );
    native_case(
        'my Any $x = -18446744073709551617; $x++; exit ("$x" eq "-18446744073709551616") ? 1 : 0;',
        1, 'signed tag-6 increment keeps the high word'
    );
    native_case(
        'my Any $x = -170141183460469231731687303715884105728; $x--; exit ("$x" eq "170141183460469231731687303715884105727") ? 1 : 0;',
        1, 'i128 decrement wraps at its minimum'
    );
};
subtest 'magical ASCII increment for incrementable strings' => sub {

    # "az" -> "ba": the trailing 'z' carries to 'a' and the 'a' to its left is bumped.
    native_case(
        'my Any $s = "az"; $s++; my ptr $p = Brocken::Runtime::unbox_ptr($s);' .
            ' exit (Brocken::load_i8($p) == 98 && Brocken::load_i8(Brocken::ptr_add($p,1)) == 97' .
            ' && Brocken::load_i8(Brocken::ptr_add($p,2)) == 0) ? 1 : 0;',
        1,
        '"az"++ -> "ba"'
    );

    # "99" -> "100": every digit carries and the carry out prepends '1'.
    native_case(
        'my Any $s = "99"; $s++; my ptr $p = Brocken::Runtime::unbox_ptr($s);' .
            ' exit (Brocken::load_i8($p) == 49 && Brocken::load_i8(Brocken::ptr_add($p,1)) == 48' .
            ' && Brocken::load_i8(Brocken::ptr_add($p,2)) == 48 && Brocken::load_i8(Brocken::ptr_add($p,3)) == 0) ? 1 : 0;',
        1,
        '"99"++ -> "100"'
    );

    # "a9" -> "b0": the '9' carries, the 'a' is bumped, and nothing is prepended.
    native_case(
        'my Any $s = "a9"; $s++; my ptr $p = Brocken::Runtime::unbox_ptr($s);' .
            ' exit (Brocken::load_i8($p) == 98 && Brocken::load_i8(Brocken::ptr_add($p,1)) == 48' .
            ' && Brocken::load_i8(Brocken::ptr_add($p,2)) == 0) ? 1 : 0;',
        1,
        '"a9"++ -> "b0"'
    );

    # "zz" -> "aaa": every 'z' carries and the carry out prepends 'a' (lowercase first character).
    native_case(
        'my Any $s = "zz"; $s++; my ptr $p = Brocken::Runtime::unbox_ptr($s);' .
            ' exit (Brocken::load_i8($p) == 97 && Brocken::load_i8(Brocken::ptr_add($p,1)) == 97' .
            ' && Brocken::load_i8(Brocken::ptr_add($p,2)) == 97 && Brocken::load_i8(Brocken::ptr_add($p,3)) == 0) ? 1 : 0;',
        1,
        '"zz"++ -> "aaa"'
    );

    # "Z" -> "AA": the carry out prepends the uppercase 'A'.
    native_case(
        'my Any $s = "Z"; $s++; my ptr $p = Brocken::Runtime::unbox_ptr($s);' .
            ' exit (Brocken::load_i8($p) == 65 && Brocken::load_i8(Brocken::ptr_add($p,1)) == 65' .
            ' && Brocken::load_i8(Brocken::ptr_add($p,2)) == 0) ? 1 : 0;',
        1,
        '"Z"++ -> "AA"'
    );
    native_case( 'my String $s = "az"; $s++; exit Brocken::load_i8($s);', 98, 'a String slot takes the magical increment too' );

    # A second step must read the box the first step produced. The box a step makes is a fresh String box, and the
    # runtime tells a String from a class instance by the header's auxiliary bits, so a box that stamped a nonzero
    # length there would be misread as an instance on the next step and step its pointer as an integer.
    native_case(
        'my Any $s = "az"; $s++; $s++; my ptr $p = Brocken::Runtime::unbox_ptr($s);' .
            ' exit (Brocken::load_i8($p) == 98 && Brocken::load_i8(Brocken::ptr_add($p,1)) == 98' .
            ' && Brocken::load_i8(Brocken::ptr_add($p,2)) == 0) ? 1 : 0;',
        1,
        'a second increment reads the box the first one produced ("az" -> "ba" -> "bb")'
    );
};
subtest 'a non-incrementable string falls back to the numeric 1' => sub {
    native_case( 'my Any $s = "!!"; $s++; exit $s;',                        1,  'symbols numify to 0, then increment to 1' );
    native_case( 'my Any $s = "a!"; $s++; exit $s;',                        1,  'a trailing symbol forces the numeric fallback' );
    native_case( 'my Any $s = "1.5"; $s++; exit $s;',                       1,  'a decimal point forces the numeric fallback' );
    native_case( 'my Any $s = ""; $s++; exit $s;',                          1,  'the empty string numifies to 0, then increments to 1' );
    native_case( 'my String $s = "abc!"; $s++; exit Brocken::load_i8($s);', 49, 'a String fallback stores the decimal result "1"' );
};
subtest 'string decrement is never magical' => sub {
    native_case( 'my Any $s = "5"; $s--; exit $s;',                        4,   '"5"-- -> 4' );
    native_case( 'my Any $s = "abc"; $s--; exit $s;',                      255, '"abc"-- -> -1 (numifies to 0)' );
    native_case( 'my Any $s = "1.5"; $s--; exit $s;',                      0,   '"1.5"-- -> 0 (integer coercion, float simplified)' );
    native_case( 'my Any $s = "10"; --$s; exit $s;',                       9,   'prefix string decrement' );
    native_case( 'my String $s = "5"; $s--; exit Brocken::load_i8($s);',   52,  'a String slot stores the decimal result "4"' );
    native_case( 'my String $s = "abc"; $s--; exit Brocken::load_i8($s);', 45,  'a String slot stores "-1"' );
};
subtest 'field and array-element targets' => sub {
    answers( 'class Counter { field i64 $n :param; } my ptr $c = Counter->new(n => 4); $c->n++; exit $c->n;',
        5, 'a field postfix increments the field' );
    answers( 'class Counter { field i64 $n :param; } my ptr $c = Counter->new(n => 4); ++$c->n; exit $c->n;',
        5, 'a field prefix increments the field' );
    answers(
        'class Counter { field i64 $n :param; method bump() :returns(i64) { return $n++; } }' . ' my ptr $c = Counter->new(n => 7); exit $c->bump();',
        7,
        'a bare field name in a method body is an lvalue'
    );
    answers( 'class Box { field Any $v :param; } my ptr $b = Box->new(v => 9); $b->v++; exit $b->v;', 10, 'an Any field steps through the runtime' );
    answers( 'my [i64; 3] @a; @a[1] = 10; @a[1]++; exit @a[1];',                                      11, 'an inline array element steps in place' );
    answers( 'my [Any; 1] @a; @a[0] = 5; @a[0]++; exit @a[0];',                  6,  'an owned Any element steps through the runtime' );
    answers( 'my [Any; 1] @a; @a[0] = 5; my Any $y = @a[0]++; exit $y + @a[0];', 11, 'postfix on an Any element yields the pre-value' );
};
subtest 'hash-element targets' => sub {
    answers( 'my %h; $h{"n"} = 5; $h{"n"}++; exit $h{"n"};',                       6,  'a hash element steps in place' );
    answers( 'my %h; $h{"n"} = 5; ++$h{"n"}; exit $h{"n"};',                       6,  'a prefix hash element steps in place' );
    answers( 'my %h; $h{"n"} = 5; my i64 $y = $h{"n"}++; exit $y + $h{"n"};',      11, 'postfix on a hash element yields the pre-value' );
    answers( 'my %h; $h{"n"} = 5; my i64 $y = ++$h{"n"}; exit $y + $h{"n"};',      12, 'prefix on a hash element yields the post-value' );
    answers( 'my %h; $h{"n"} = 5; $h{"n"}--; --$h{"n"}; exit $h{"n"};',            3,  'decrement of a hash element' );
    answers( 'my %h; my i64 $y = $h{"absent"}++; exit $y + $h{"absent"};',         1,  'a missing key starts from undef' );
    answers( 'my %h; my i64 $y = $h{"absent"}--; exit $y + 256 + $h{"absent"};',   255, 'a missing key decrements to -1' );
    answers( 'my %h; %h{"a"} = 5; $h{"a"}++; exit %h{"a"};',                       6,  'a step through $h{k} is visible through %h{k}' );
    answers( 'my %h; $h{"s"} = "az"; $h{"s"}++;' .
            ' my ptr $p = Brocken::Runtime::unbox_ptr($h{"s"});' .
            ' exit (Brocken::load_i8($p) == 98 && Brocken::load_i8(Brocken::ptr_add($p,1)) == 97) ? 1 : 0;',
        1, 'a String value takes the magical increment' );
};
subtest 'a borrowed Any parameter is stepped without releasing the caller value' => sub {
    answers( 'sub step(Any $x) :returns(i64) { $x++; return $x; }' . ' my Any $v = 10; my i64 $r = step($v); exit $r + $v;',
        21, 'the parameter is promoted to an owned slot, leaving the caller box alone' );
};
subtest 'discarded Any steps stay bounded' => sub {

    # Materialising a pre-value for a `$x++;` statement would briefly give the displaced box a second owner, which the
    # runtime then buffers as a cycle suspect and never reclaims on its own. Stepping the slot in place keeps the slot
    # the sole owner, so each displaced box is freed outright and the Immix bump cursor stays inside a 4 KiB guard.
    answers(
        'my ptr $hb = Brocken::heap_base(); my Any $x = 0;' .
            ' my ptr $before = Brocken::Runtime::immix_cursor($hb);' .
            ' my i64 $i = 0;' .
            ' while ($i < 1000) { $i++; $x++; }' .
            ' my ptr $after = Brocken::Runtime::immix_cursor($hb);' .
            ' if (Brocken::ptr_cmp_gt($after, Brocken::ptr_add($before, 4096))) { exit 1; }' .
            ' exit 0;',
        0,
        'a loop of discarded Any postfix steps reclaims each displaced box'
    );
    answers(
        'my ptr $hb = Brocken::heap_base(); my [Any; 1] @a; @a[0] = 0;' .
            ' my ptr $before = Brocken::Runtime::immix_cursor($hb);' .
            ' my i64 $i = 0;' .
            ' while ($i < 1000) { $i++; @a[0]++; }' .
            ' my ptr $after = Brocken::Runtime::immix_cursor($hb);' .
            ' if (Brocken::ptr_cmp_gt($after, Brocken::ptr_add($before, 4096))) { exit 1; }' .
            ' exit 0;',
        0,
        'a loop of discarded Any element steps stays bounded'
    );
};
subtest 'unsupported targets are rejected at compile time' => sub {
    my $c = Brocken->new;
    eval { $c->compile('++5;') };
    like( $@, qr/target must be a variable, field access, or array index/, 'incrementing a literal is rejected' );
    eval { $c->compile('my Any $x = 0; $x++++;') };
    like( $@, qr/target must be a variable, field access, or array index/, 'a doubled postfix is not an lvalue' );
};
done_testing;
