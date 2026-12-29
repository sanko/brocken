use v5.42;
use blib;
use Brocken;

# cooperative fibers (create/call/yield/await).
my $source = <<'BROCKEN';
my $worker = Brocken::fiber_create(
    sub {
        say 'fiber: started';
        my $sent = Brocken::fiber_yield(10);
        say 'fiber: resumed with ' . $sent;
        $sent + 5
    }
);

say 'main: created fiber';
my $yielded = Brocken::fiber_call($worker, 0);
say 'main: yielded=' . $yielded;

my $final = Brocken::fiber_call($worker, 7);
say 'main: final=' . $final;

# A second fiber can also be driven with fiber_await.
my $awaiter = Brocken::fiber_create(
    sub {
        Brocken::fiber_yield(41);
        return 42;
    }
);

my $first = Brocken::fiber_call($awaiter, 0);
my $awaited = Brocken::fiber_await($awaiter);
say 'awaited: first=' . $first . ' final=' . $awaited;
exit 0;
BROCKEN
my $brocken = Brocken->new;
my $module  = $brocken->compile( $source, 'example_fibers.bkn' );
my $funcs   = $brocken->codegen->emit_functions( $module->functions );
my $out     = $brocken->tmpdir . '/example_fibers' . $brocken->ext;
$brocken->linker->write_executable( $out, $funcs, $brocken->platform );
system($out) == 0 or exit( $? == -1 ? 1 : $? >> 8 );
unlink $out if -f $out;
