use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;
use File::Temp ();
use File::Spec ();
use File::Basename qw[dirname];

# Temporary diagnostic probe for the Windows ARM local-scoping crashes. It compiles each snippet for the host
# platform, runs it under a debugger harness, and maps the faulting RVA and frame-chain return addresses back to
# function names using the linker's `.brk_sym` section. Not part of the suite.

my $here = dirname( File::Spec->rel2abs($0) );
my $ps1  = File::Spec->catfile( $here, 'arm-crash-trace.ps1' );
diag "tracer: $ps1";
die "missing $ps1" unless -f $ps1;

my $shell = `where pwsh 2>NUL` ? 'pwsh' : 'powershell';

my @cases = (
    [   'local-closure',
        'our i64 $x = 1; sub peek() :returns(i64) { return $x; }' .
            ' sub f() :returns(i64) { local $x = 2; my $g = sub { return peek(); }; return $g(); }' .
            ' exit f() * 10 + $x;'
    ],
    [   'local-catch',
        'our i64 $x = 1;' .
            ' sub boom() :returns(i64) { local $x = 2; throw 9; return 0; }' .
            ' sub f() :returns(i64) { local $x = 3; try { boom(); } catch { } return $x; }' .
            ' exit f() * 10 + $x;'
    ],
    [ 'closure-simple', 'our i64 $x = 1; sub peek() :returns(i64) { return $x; } sub f() :returns(i64) { my $g = sub { return peek(); }; return $g(); } exit f() * 10 + $x;' ],
);

sub u16 { unpack 'v', substr( $_[0], $_[1], 2 ) }
sub u32 { unpack 'V', substr( $_[0], $_[1], 4 ) }

sub pe_info ($file) {
    open my $fh, '<:raw', $file or die "open $file: $!";
    my $bytes = do { local $/; <$fh> };
    close $fh;
    my $lfanew = u32( $bytes, 0x3C );
    my $coff   = $lfanew + 4;
    my $nsec   = u16( $bytes, $coff + 2 );
    my $optsz  = u16( $bytes, $coff + 16 );
    my $sbase  = $coff + 20 + $optsz;
    my @secs;
    for my $i ( 0 .. $nsec - 1 ) {
        my $o    = $sbase + 40 * $i;
        my $name = substr( $bytes, $o, 8 );
        $name =~ s/\0.*//s;
        push @secs,
            {   name  => $name,
                vsize => u32( $bytes, $o + 8 ),
                vaddr => u32( $bytes, $o + 12 ),
                rsize => u32( $bytes, $o + 16 ),
                roff  => u32( $bytes, $o + 20 ),
            };
    }
    my ( $symsec ) = grep { $_->{name} eq '.brk_sym' } @secs;
    my @syms;
    if ($symsec) {
        my $base  = $symsec->{roff};
        my $count = u32( $bytes, $base );
        for my $i ( 0 .. $count - 1 ) {
            my $r       = $base + 4 + 12 * $i;
            my $start   = u32( $bytes, $r );
            my $end     = u32( $bytes, $r + 4 );
            my $nameoff = u32( $bytes, $r + 8 );
            my $p       = $base + $nameoff;
            my $e       = $p;
            $e++ while ord( substr( $bytes, $e, 1 ) ) != 0;
            my $name = substr( $bytes, $p, $e - $p );
            push @syms, { start => $start, end => $end, name => $name };
        }
    }
    return ( $bytes, \@secs, \@syms );
}

sub rva_to_off ( $secs, $rva ) {
    for my $s (@$secs) {
        my $span = $s->{vsize} || $s->{rsize};
        return $rva - $s->{vaddr} + $s->{roff}
            if $rva >= $s->{vaddr} && $rva < $s->{vaddr} + $span;
    }
    return undef;
}

sub sym_for ( $syms, $rva ) {
    my ($hit) = grep { $rva >= $_->{start} && $rva < $_->{end} } @$syms;
    return $hit ? sprintf( '%s + 0x%X (0x%X..0x%X)', $hit->{name}, $rva - $hit->{start}, $hit->{start}, $hit->{end} ) : '(no function)';
}

sub run_case ($label, $src) {
    my $brocken = Brocken->new;
    my $module  = eval { $brocken->compile($src) };
    if ($@) { fail("$label: compile died: $@"); return }
    my $funcs = $brocken->codegen->emit_functions( $module->functions );
    $brocken->linker->set_rodata( $module->rodata ) if $module->rodata && keys %{ $module->rodata };
    my $dir = File::Temp->newdir( CLEANUP => 1 );
    my $exe = File::Spec->catfile( $dir->dirname, "$label.exe" );
    $brocken->linker->write_executable( $exe, $funcs, $brocken->platform );
    diag "=== $label: $exe";
    my $out = qx{"$shell" -NoProfile -ExecutionPolicy Bypass -File "$ps1" -Exe "$exe" 2>&1};
    diag $out;

    my ( $bytes, $secs, $syms ) = pe_info($exe);
    diag sprintf 'functions: %d', scalar @$syms;
    while ( $out =~ /rva=0x([0-9A-Fa-f]+)/g ) {
        my $rva = hex $1;
        next if $rva == 0;
        diag sprintf '  rva 0x%X -> %s', $rva, sym_for( $syms, $rva );
        my $off = rva_to_off( $secs, $rva );
        if ( defined $off ) {
            my $from = $off - 8;
            my @w    = unpack 'V4', substr( $bytes, $from, 16 );
            diag sprintf '    bytes @0x%X: %s', $rva - 8, join( ' ', map { sprintf '%08X', $_ } @w );
        }
    }
    my $hit = $out =~ /^EXC code=(0x[0-9A-F]+)/m ? $1 : 'none';
    diag "crash=$hit";
}

for my $c (@cases) { run_case( $c->[0], $c->[1] ) }
ok( 1, 'probe ran' );
done_testing;
