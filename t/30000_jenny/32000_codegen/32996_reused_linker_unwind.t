use v5.42;
use Test2::V0 '!subtest';
use blib;
use Brocken;
use Brocken::Katsuro::Platform;
use Test2::Tools::Brocken qw[temp_path];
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

done_testing;
