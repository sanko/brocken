use v5.42;
use blib;
use Brocken;

# share-nothing isolates (OS threads with private heaps) + shared channel handoff
my $source = <<'BROCKEN';
use feature 'brocken_native_types';

# Shared channels carry immediate values across isolates safely.
my chan $results = Brocken::chan_create_shared(2);

sub double(chan $out, i64 $value) :returns(i64) {
    Brocken::chan_send($out, $value * 2);
    return 0;
}

sub square(i64 $value) :returns(i64) {
    return $value * $value;
}

say 'isolates: start';
my $w1 = Brocken::isolate_create(double, $results, 21);
my i64 $w2 = Brocken::isolate_create(double, $results, 7);
my i64 $w3 = Brocken::isolate_create(square, 9);

my i64 $status1 = Brocken::isolate_join($w1);
my i64 $status2 = Brocken::isolate_join($w2);
my i64 $squared = Brocken::isolate_join($w3);

my i64 $a = Brocken::chan_recv($results);
my i64 $b = Brocken::chan_recv($results);
Brocken::chan_close($results);

say 'channel sum=' . ($a + $b);
say 'statuses=' . ($status1 + $status2);
say 'square=' . $squared;
exit 0;
BROCKEN
my $brocken = Brocken->new;
my $module  = $brocken->compile( $source, 'example_isolates.bkn' );
my $funcs   = $brocken->codegen->emit_functions( $module->functions );
my $out     = $brocken->tmpdir . '/example_isolates' . $brocken->ext;
$brocken->linker->write_executable( $out, $funcs, $brocken->platform );
system($out) == 0 or exit( $? == -1 ? 1 : $? >> 8 );
unlink $out if -f $out;
