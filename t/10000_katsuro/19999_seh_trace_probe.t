use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Temporary probe used with the instrumented runtime on bisect/arm/windows/seh-trace. Each case mirrors one of the
# Windows Intel SEH failures; the runtime writes its dispatch trace to stderr, which the runner streams into the job
# log.
my @targets = grep { $_->[0] !~ /wasm/ } executable_targets();

sub probe ( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@targets], basename => 'sehprobe' );
}

subtest 'seh dispatch probe' => sub {
    probe( <<'BROCKEN', 11, 'nested catch rethrow' );
my i64 $r = 0;
try { try { throw 13; } catch ($e) { $r = $r + 1; throw 14; } }
catch ($e) { $r = $r + 10; }
exit $r;
BROCKEN
    probe( <<'BROCKEN', 51, 'catch inside catch' );
my i64 $r = 0;
try { throw 5; } catch ($e) { try { throw 1; } catch ($e) { $r = $r + $e; } $r = $r + $e * 10; }
exit $r;
BROCKEN
    probe( <<'BROCKEN', 1, 'local restored through unwound frame' );
our i64 $x = 1;
sub boom() :returns(i64) { throw 9; return 0; }
sub with_local() :returns(i64) { local $x = 2; return boom(); }
try { with_local(); } catch { } exit $x;
BROCKEN
    probe( <<'BROCKEN', 11, 'inner finally then enclosing catch' );
my i64 $r = 0;
try { try { throw 13; } finally { $r = $r + 1; } }
catch ($e) { $r = $r + 10; }
exit $r;
BROCKEN
};
done_testing;
