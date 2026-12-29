use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Katsuro::Platform;
use Brocken::Jenny::Linker::PE;

# A PE import descriptor's FirstThunk is the IAT slot the loader fills in. The IAT sits after every DLL's payload, so
# computing that RVA while laying out the first DLL makes a second DLL's FirstThunk land in the hint/name table instead;
# the loader then overwrites import metadata during binding and the process dies before reaching the entry point. This
# uses one kernel32 import, one msvcrt import, and one explicitly tagged DLL import to pin the multi-descriptor layout
# down without needing a runtime.
sub rva_to_offset ( $bin, $rva ) {
    my $pe    = unpack( 'V', substr( $bin, 0x3C, 4 ) );
    my $coff  = $pe + 4;
    my $nsec  = unpack( 'v', substr( $bin, $coff + 2,  2 ) );
    my $optsz = unpack( 'v', substr( $bin, $coff + 16, 2 ) );
    my $sect  = $coff + 20 + $optsz;
    for my $i ( 0 .. $nsec - 1 ) {
        my $sh     = $sect + $i * 40;
        my $vsz    = unpack( 'V', substr( $bin, $sh + 8,  4 ) );
        my $va     = unpack( 'V', substr( $bin, $sh + 12, 4 ) );
        my $rawsz  = unpack( 'V', substr( $bin, $sh + 16, 4 ) );
        my $rawptr = unpack( 'V', substr( $bin, $sh + 20, 4 ) );
        my $span   = $vsz > $rawsz ? $vsz : $rawsz;
        return $rawptr + ( $rva - $va ) if $rva >= $va && $rva < $va + $span;
    }
    die "RVA $rva is not in any section";
}

sub cstring ( $bin, $off ) {
    my $end = index( $bin, "\0", $off );
    return substr( $bin, $off, $end - $off );
}
subtest 'each import descriptor points into the shared IAT' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-pc-windows-msvc');
    my $brocken  = Brocken->new( platform => $platform );
    my $blob     = "\xE8" . ( "\0" x 4 ) . "\x90" . "\xE8" . ( "\0" x 4 ) . "\xC3";
    my @funcs    = (
        {   name   => '_BROCKEN_ENTRY',
            bytes  => $blob,
            fixups =>
                [ { type => 'call_rel32', target => 'GetExitCodeThread', offset => 1 }, { type => 'call_rel32', target => 'malloc', offset => 7 } ]
        }
    );
    my $file   = $brocken->tmpdir . '/multi_dll_imports.exe';
    my $linker = Brocken::Jenny::Linker::PE->new();
    $linker->write_executable( $file, \@funcs, $platform );
    open my $fh, '<:raw', $file or die "open $file: $!";
    my $bin = do { local $/; <$fh> };
    close $fh;
    my $pe          = unpack( 'V', substr( $bin, 0x3C, 4 ) );
    my $opt         = $pe + 24;
    my $import_rva  = unpack( 'V', substr( $bin, $opt + 112 + 8,   4 ) );
    my $import_size = unpack( 'V', substr( $bin, $opt + 112 + 12,  4 ) );
    my $iat_rva     = unpack( 'V', substr( $bin, $opt + 112 + 96,  4 ) );
    my $iat_size    = unpack( 'V', substr( $bin, $opt + 112 + 100, 4 ) );
    ok( $import_size >= 60, 'two import descriptors plus a terminator are present' );
    my $dir_off = rva_to_offset( $bin, $import_rva );
    my @descs;

    for my $i ( 0 .. int( $import_size / 20 ) - 1 ) {
        my $desc = $dir_off + $i * 20;
        my $oft  = unpack( 'V', substr( $bin, $desc, 4 ) );
        last unless $oft;
        my $name = cstring( $bin, rva_to_offset( $bin, unpack( 'V', substr( $bin, $desc + 12, 4 ) ) ) );
        push @descs, [ $name, $oft, unpack( 'V', substr( $bin, $desc + 16, 4 ) ) ];
    }
    is( scalar @descs, 2, 'kernel32 and msvcrt each get a descriptor' );
    is( $iat_rva % 8, 0, 'the IAT directory starts on an 8-byte boundary' );
    for my $desc (@descs) {
        my ( $dll, $ilt, $first_thunk ) = @$desc;
        is( $ilt % 8, 0, "$dll OriginalFirstThunk is 8-byte aligned for ldr x16, [x16, #imm12]" );
        is( $first_thunk % 8, 0, "$dll FirstThunk is 8-byte aligned for ldr x16, [x16, #imm12]" );
        ok( $first_thunk >= $iat_rva && $first_thunk + 8 <= $iat_rva + $iat_size,
            "$dll FirstThunk $first_thunk lies inside the IAT at $iat_rva.." . ( $iat_rva + $iat_size ) );
    }
    unlink $file;
};
subtest 'an explicit DLL library gets its own descriptor and IAT row' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-pc-windows-msvc');
    my $brocken  = Brocken->new( platform => $platform );
    my $blob     = "\xE8" . ( "\0" x 4 ) . "\x90" . "\xE8" . ( "\0" x 4 ) . "\x90" . "\xE8" . ( "\0" x 4 ) . "\xC3";
    my @funcs    = (
        {   name   => '_BROCKEN_ENTRY',
            bytes  => $blob,
            fixups => [
                { type => 'call_rel32', target => 'GetExitCodeThread', offset => 1 },
                { type => 'call_rel32', target => 'malloc',            offset => 7,  library => 'libc' },
                { type => 'call_rel32', target => 'MessageBoxA',       offset => 13, library => 'user32.dll' }
            ]
        }
    );
    my $file   = $brocken->tmpdir . '/explicit_dll_import.exe';
    my $linker = Brocken::Jenny::Linker::PE->new();
    $linker->write_executable( $file, \@funcs, $platform );
    open my $fh, '<:raw', $file or die "open $file: $!";
    my $bin = do { local $/; <$fh> };
    close $fh;
    my $pe          = unpack( 'V', substr( $bin, 0x3C, 4 ) );
    my $opt         = $pe + 24;
    my $import_rva  = unpack( 'V', substr( $bin, $opt + 112 + 8,  4 ) );
    my $import_size = unpack( 'V', substr( $bin, $opt + 112 + 12, 4 ) );
    my $dir_off     = rva_to_offset( $bin, $import_rva );
    my @dlls;

    for my $i ( 0 .. int( $import_size / 20 ) - 1 ) {
        my $desc = $dir_off + $i * 20;
        my $oft  = unpack( 'V', substr( $bin, $desc, 4 ) );
        last unless $oft;
        push @dlls, cstring( $bin, rva_to_offset( $bin, unpack( 'V', substr( $bin, $desc + 12, 4 ) ) ) );
    }
    is( join( ',', sort @dlls ), 'kernel32.dll,msvcrt.dll,user32.dll', 'all three DLLs are described' );
    unlink $file;
    my $bad = $brocken->tmpdir . '/unsupported_dll.exe';
    eval {
        $linker->write_executable(
            $bad,
            [   {   name   => '_BROCKEN_ENTRY',
                    bytes  => "\xE8" . ( "\0" x 4 ) . "\xC3",
                    fixups => [ { type => 'call_rel32', target => 'MessageBoxA', offset => 1, library => 'libX.dylib' } ]
                }
            ],
            $platform
        );
    };
    like( $@, qr/unsupported foreign library/, 'unsupported libraries are rejected instead of mis-bound' );
    unlink $bad;
};
done_testing;
