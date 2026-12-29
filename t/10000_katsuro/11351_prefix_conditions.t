use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[answers executable_targets];

# `unless` and `until` are Perl control-flow words that were already reserved by the lexer. These cases exercise the
# full compile/run path to prove the negated AST conditions dispatch correctly at runtime. Native targets only: the
# top-level `exit` cases write an i64 exit status, which is the native entry contract.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub native_case { answers( $_[0], $_[1], $_[2], targets => [@native_targets] ) }
subtest 'prefix unless' => sub {
    native_case( 'my i64 $x = 0; unless ($x) { exit 3; } exit 4;',          3, 'unless runs when the condition is false' );
    native_case( 'my i64 $x = 1; unless ($x) { exit 3; } exit 4;',          4, 'unless skips when the condition is true' );
    native_case( 'my i64 $x = 1; unless ($x) { exit 1; } else { exit 2; }', 2, 'unless preserves its else clause' );
};
subtest 'prefix until' => sub {
    native_case( 'until (true) { exit 9; } exit 7;',                                            7, 'until skips a body when initially true' );
    native_case( 'my i64 $i = 0; until ($i >= 3) { $i++; if ($i > 10) { exit 99; } } exit $i;', 3, 'until repeats until the condition becomes true' );
};
done_testing;
