use v5.42;
use blib;
use Brocken;

# basic Perl-like syntax (subs, loops, hashes, strings).
my $source = <<'BROCKEN';
sub factorial($n) {
    return 1 if $n <= 1;

    my $result = 1;
    for my $i (2 .. $n) {
        $result *= $i;
    }
    return $result;
}

for my $n (3 .. 5) {
    say "fact($n) = " . factorial($n);
}

my %seen;
$seen{'answer'} = factorial(5);
say 'answer=' . $seen{'answer'};
exit 0;
BROCKEN
my $brocken = Brocken->new;
my $module  = $brocken->compile( $source, 'example_basic.bkn' );
my $funcs   = $brocken->codegen->emit_functions( $module->functions );
my $out     = $brocken->tmpdir . '/example_basic' . $brocken->ext;
$brocken->linker->write_executable( $out, $funcs, $brocken->platform );
system($out) == 0 or exit( $? == -1 ? 1 : $? >> 8 );
unlink $out if -f $out;
