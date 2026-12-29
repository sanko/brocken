use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;
use Brocken::Tooling qw[diagnostics];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];
my $HEADER = <<'BROCKEN';
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
BROCKEN
my $CYCLE = $HEADER . <<'BROCKEN';
my mutex $a = Brocken::mutex_create();
my mutex $b = Brocken::mutex_create();
lock ($a) {
    lock ($b) { }
}
lock ($b) {
    lock ($a) { }
}
exit 0;
BROCKEN

sub compile ( $src, %opts ) {
    my $ok = eval { Brocken->new(%opts)->compile($src); 1 };
    return ( $ok, $@ );
}
subtest 'release-style builds keep lock-order cycles accepted' => sub {
    my ( $ok, $err ) = compile($CYCLE);
    ok( $ok, 'cycle compiles with tooling_build off' ) or diag($err);
};
subtest 'tooling builds report a deterministic mutex order cycle' => sub {
    my ( $ok, $err ) = compile( $CYCLE, tooling_build => 1 );
    ok( !$ok, 'cycle is rejected in a tooling build' ) or diag($err);
    like( $err, qr/^Brocken tooling: deterministic lock-order cycle: \$b -> \$a -> \$b at /, 'cycle is reported from the closing acquisition' );
    like( $err, qr/\bline 9, col 5\b/,                                                       'diagnostic carries the closing acquisition location' );
};
subtest 'consistent nested order stays accepted in a tooling build' => sub {
    my $consistent = $HEADER . <<'BROCKEN';
my mutex $a = Brocken::mutex_create();
my mutex $b = Brocken::mutex_create();
lock ($a) {
    lock ($b) { }
}
lock ($a) {
    lock ($b) { }
}
exit 0;
BROCKEN
    my ( $ok, $err ) = compile( $consistent, tooling_build => 1 );
    ok( $ok, 'matching order produces no cycle' ) or diag($err);
};
subtest 'mutex and rwlock scopes share one lock-order graph' => sub {
    my $mixed = $HEADER . <<'BROCKEN';
my mutex $m = Brocken::mutex_create();
my rwlock $r = Brocken::rwlock_create();
write_lock ($r) {
    lock ($m) { }
}
lock ($m) {
    read_lock ($r) { }
}
exit 0;
BROCKEN
    my ( $ok, $err ) = compile( $mixed, tooling_build => 1 );
    ok( !$ok, 'mixed mutex/rwlock cycle is rejected' ) or diag($err);
    like( $err, qr/deterministic lock-order cycle: \$m -> \$r -> \$m at /, 'cycle crosses lock kinds' );
};
subtest 'reacquiring an active lock is a one-node cycle' => sub {
    my $self_cycle = $HEADER . <<'BROCKEN';
my mutex $a = Brocken::mutex_create();
lock ($a) {
    lock ($a) { }
}
exit 0;
BROCKEN
    my ( $ok, $err ) = compile( $self_cycle, tooling_build => 1 );
    ok( !$ok, 'duplicate acquisition is rejected' ) or diag($err);
    like( $err, qr/deterministic lock-order cycle: \$a -> \$a at /, 'self-cycle is reported deterministically' );
};
subtest 'Tooling diagnostics opt in by default and can be disabled' => sub {
    my $found = diagnostics( $CYCLE, 'cycle.brocken' );
    is scalar @$found, 1, 'one tooling diagnostic is returned';
    like( $found->[0]{message}, qr/deterministic lock-order cycle/, 'message reaches the editor surface' );
    is $found->[0]{severity},                                      1,         'diagnostic is an error';
    is $found->[0]{source},                                        'brocken', 'diagnostic source is unchanged';
    is $found->[0]{range}{start}{line},                            8,         'zero-based line is extracted';
    is $found->[0]{range}{start}{character},                       4,         'zero-based column is extracted';
    is diagnostics( $CYCLE, 'cycle.brocken', tooling_build => 0 ), [],        'tooling_build => 0 restores release checks';
};
subtest 'bkn exposes the tooling build flag' => sub {
    open my $fh, '<', 'bin/bkn' or die "Cannot read bin/bkn: $!";
    my $text = do { local $/; <$fh> };
    close $fh;
    like( $text, qr/'tooling-build' => \\\$tooling_build/,                'command line option is declared' );
    like( $text, qr/\$opts\{tooling_build\} = 1 if \$tooling_build/,      'option is forwarded to Brocken' );
    like( $text, qr/--tooling-build\s+Enable opt-in tooling diagnostics/, 'help text documents the option' );
};
done_testing;
