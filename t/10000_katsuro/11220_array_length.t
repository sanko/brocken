use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# A bare array in scalar context is its element count (Perl semantics): `my $n = @a;`, `@_`, `exit @a;`. A small stack
# array carries a compile-time count; a growable/heap array reads the tag-9 header through `array_len`. In list context
# a bare array still spreads (a `for` iterable, an argument list), so the two contexts must not be confused. Wasm is
# excluded because its backend does not model the tag-9 array runtime.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub answers ( $source, $want, $label ) { Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] ) }
subtest 'a fixed stack array yields its declared count' => sub {
    answers( 'my [i64; 4] @a; exit @a;',                         4, 'the declared count is the value' );
    answers( 'my [i64; 4] @a; my i64 $n = @a; exit $n;',         4, 'the count lands in a scalar slot' );
    answers( 'my [i64; 5] @a; exit @a + 3;',                     8, 'the count takes part in arithmetic' );
    answers( 'my [i64; 3] @a; if (@a == 3) { exit 0; } exit 1;', 0, 'the count is usable as a condition' );
};
subtest 'a growable array yields its runtime length' => sub {
    answers( 'my [i64] @a; exit @a;',                                             0, 'a fresh growable array is empty' );
    answers( 'my [i64] @a; push @a, 1; push @a, 2; exit @a;',                     2, 'push grows the count' );
    answers( 'my [i64] @a; push @a, 1; push @a, 2; push @a, 3; pop @a; exit @a;', 2, 'pop shrinks the count' );
    answers( 'my [i64] @a; push @a, 1; push @a, 2; shift @a; exit @a;',           1, 'shift shrinks the count' );
    answers( 'my [Any] @a; push @a, 1; push @a, 2; exit @a;',                     2, 'a managed-element array counts the same way' );
};
subtest 'the count survives a block that grows the array' => sub {
    answers( 'my [i64] @a; my i64 $i = 0; while ($i < 6) { push @a, $i; $i = $i + 1; } exit @a;',
        6, 'a reallocating growth still reports the logical length' );
};
subtest 'a variadic sub reads @_ as its argument count' => sub {
    answers( 'sub f { exit @_; } f(1, 2, 3);',                        3, 'three arguments' );
    answers( 'sub f { exit @_; } f();',                               0, 'no arguments' );
    answers( 'sub f { my i64 $n = @_; exit $n; } f(10, 20, 30, 40);', 4, 'the count lands in a scalar slot' );
    answers( 'sub f { shift; exit @_; } f(1, 2, 3);',                 2, 'shift lowers the count' );
};
subtest 'the count may be returned from a function' => sub {
    answers( 'sub g() :returns(i64) { my [i64; 4] @a; return @a; } exit g();',                      4, 'a stack array count is returned' );
    answers( 'sub g() :returns(i64) { my [i64] @a; push @a, 1; push @a, 2; return @a; } exit g();', 2, 'a growable array count is returned' );
};
subtest 'list context still spreads the array' => sub {
    answers( 'my [i64; 3] @a; @a[0]=1; @a[1]=2; @a[2]=3; my i64 $t=0; for my $v (@a) { $t=$t+$v; } exit $t;',
        6, 'a for iterable is a list, not a count' );
    answers( 'my [i64; 4] @a; @a[0]=4; @a[1]=5; my i64 $t=0; for my $v (@a[0,1]) { $t=$t*10+$v; } exit $t;', 45, 'a slice iterable is unaffected' );
};
done_testing;
