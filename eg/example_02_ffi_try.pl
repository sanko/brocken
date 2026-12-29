use v5.42;
use blib;
use Brocken;

# native types + libc FFI + try/catch.
my $source = <<'BROCKEN';
use feature 'brocken_native_types';

# Affix-style FFI declaration: symbol name is derived from the sub name.
sub abs(i64 $value) :returns(i64) :affix(libc());

sub distance(i64 $a, i64 $b) :returns(i64) {
    return abs($a - $b);
}

try {
    my i64 $d = distance(-12, 30);
    say("distance=" . $d);
    die "distance too large" if $d > 100;
    say("ok");
}
catch ($e) {
    say("caught: $e");
}

exit 0;
BROCKEN
my $brocken = Brocken->new;
my $module  = $brocken->compile( $source, 'example_ffi_try.bkn' );
my $funcs   = $brocken->codegen->emit_functions( $module->functions );
my $out     = $brocken->tmpdir . '/example_ffi_try' . $brocken->ext;
$brocken->linker->write_executable( $out, $funcs, $brocken->platform );
system($out) == 0 or exit( $? == -1 ? 1 : $? >> 8 );
unlink $out if -f $out;
