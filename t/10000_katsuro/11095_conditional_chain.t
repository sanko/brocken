use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# An `if`/`elsif`/`else` chain is a sequence of tests that share the one `else` arm: the last test's false edge has to
# land on that arm. Before this was fixed the chain fell straight through to the join, so an `else` after any `elsif`
# was silently dropped -- the runtime's own `sprintf` conversion dispatch relied on the arm and lost it.
my @targets = executable_targets();
sub answers ( $source, $want, $label ) { Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@targets] ) }

subtest 'a chain picks the first matching arm' => sub {
    answers( 'my i64 $x = 0; if ($x == 0) { exit 1; } elsif ($x == 1) { exit 2; } else { exit 3; }', 1, 'the if arm' );
    answers( 'my i64 $x = 1; if ($x == 0) { exit 1; } elsif ($x == 1) { exit 2; } else { exit 3; }', 2, 'the elsif arm' );
    answers( 'my i64 $x = 9; if ($x == 0) { exit 1; } elsif ($x == 1) { exit 2; } else { exit 3; }', 3, 'the else arm' );
};

subtest 'a longer chain falls through in order' => sub {
    answers(
        'my i64 $x = 2; if ($x == 0) { exit 1; } elsif ($x == 1) { exit 2; } elsif ($x == 2) { exit 3; } else { exit 4; }',
        3, 'the second elsif' );
    answers(
        'my i64 $x = 7; if ($x == 0) { exit 1; } elsif ($x == 1) { exit 2; } elsif ($x == 2) { exit 3; } else { exit 4; }',
        4, 'the shared else' );
};

subtest 'an elsif chain without an else does nothing on a miss' => sub {
    answers( 'my i64 $x = 9; my i64 $r = 5; if ($x == 0) { $r = 1; } elsif ($x == 1) { $r = 2; } exit $r;', 5, 'no arm runs' );
    answers( 'my i64 $x = 1; my i64 $r = 5; if ($x == 0) { $r = 1; } elsif ($x == 1) { $r = 2; } exit $r;', 2, 'the elsif runs' );
};

subtest 'an else arm may hold several statements' => sub {
    answers(
        'my i64 $x = 9; my i64 $r = 0; if ($x == 0) { $r = 1; } elsif ($x == 1) { $r = 2; } else { $r = 3; $r = $r + 4; } exit $r;',
        7, 'both else statements run' );
};

done_testing;
