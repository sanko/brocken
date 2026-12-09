use v5.42;
use Test2::V0 '!subtest';
use blib;
use Brocken;
use Brocken::Katsuro::Platform;
use Test2::Tools::Brocken qw[temp_path run_exec];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

# One Brocken instance keeps one linker for every image it writes. Each write regenerates .eh_frame from that
# image's frame descriptors, so the section sizes reserved during the first layout have to follow. A later image
# with more functions used to die with "payload exceeds section size" on the targets that emit native unwind
# tables (FreeBSD, NetBSD and illumos all reported it).
my $target  = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
my $brocken = Brocken->new( platform => $target );

sub link_image ( $count, $name ) {
    my @defs = map {"sub f$_() :returns(i64) { return $_; }"} 1 .. $count;
    my $src  = join "\n", @defs, 'f1();', 'exit 0;';
    my $module = $brocken->compile($src);
    my $funcs  = $brocken->codegen->emit_functions( $module->functions );
    my $out    = temp_path( $name . $brocken->ext );
    my $ok     = eval { $brocken->linker->write_executable( $out, $funcs, $target ); 1 };
    ok( $ok, "$name links without an oversized .eh_frame" ) or diag $@;
    return $out;
}

my $small = link_image( 1,  'unwind_small' );
my $large = link_image( 12, 'unwind_large' );
cmp_ok( -s $large, '>', -s $small, 'the image with more functions is larger' );
open my $fh, '<:raw', $large or die $!;
read $fh, my $magic, 4;
close $fh;
is( $magic, "\x7fELF", 'the larger image is still a valid ELF file' );

# A later image can grow its first landing pad, which introduces .gcc_except_table. A reused layout that keeps the
# earlier section set never reserves it: the section is not written, while the FDEs still name an LSDA, and the
# unwinder faults on the first throw. Link a throw/catch image on the same linker and exercise it.
my $throw_src = <<'BROCKEN';
use feature 'brocken_native_types';
sub main() :returns(i64) {
    my i64 $caught = 0;
    try {
        throw 7;
    } catch ($e) {
        $caught = 42;
    }
    return $caught;
}
exit main();
BROCKEN
my $throw_module = $brocken->compile($throw_src);
my $throw_funcs  = $brocken->codegen->emit_functions( $throw_module->functions );
my $throw_image  = temp_path( 'unwind_throw' . $brocken->ext );
$brocken->linker->write_executable( $throw_image, $throw_funcs, $target );
ok( $brocken->linker->layout->get('.gcc_except_table'), 'the reused layout reserves .gcc_except_table' );
ok( length( $brocken->linker->debug_data->{'.gcc_except_table'} // '' ), 'the throw image carries an LSDA' );
SKIP: {
    my $host = Brocken->new->platform;
    skip 'the linked image targets x86-64 Linux', 1 unless $host->is_linux && $host->is_x64;
    run_exec( $throw_image, expected_exit => 42, name => 'reused linker throw dispatch', platform => $host );
}

done_testing;
