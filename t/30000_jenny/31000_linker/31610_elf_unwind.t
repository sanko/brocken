use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Katsuro::Platform;
use Brocken::Jenny::Linker::ELF64;
use Fcntl qw[O_RDONLY];
no warnings qw[experimental::class experimental::builtin];

sub _raw_file ($path) {
    sysopen my $fh, $path, O_RDONLY or return;
    binmode $fh;
    local $/;
    my $raw = <$fh>;
    close $fh;
    return $raw;
}

sub _elf_info ($raw) {
    my $phoff      = unpack 'Q<', substr( $raw, 0x20, 8 );
    my $shoff      = unpack 'Q<', substr( $raw, 0x28, 8 );
    my $phentsize  = unpack 'v',  substr( $raw, 0x36, 2 );
    my $phnum      = unpack 'v',  substr( $raw, 0x38, 2 );
    my $shentsize  = unpack 'v',  substr( $raw, 0x3A, 2 );
    my $shnum      = unpack 'v',  substr( $raw, 0x3C, 2 );
    my $shstrndx   = unpack 'v',  substr( $raw, 0x3E, 2 );
    my @shdrs;
    for my $i ( 0 .. $shnum - 1 ) {
        my $off = $shoff + $i * $shentsize;
        my ( $name_off, $type, $flags, $addr, $offset, $size ) = unpack 'V2 Q<4', substr( $raw, $off, 40 );
        push @shdrs, { name_off => $name_off, type => $type, flags => $flags, addr => $addr, offset => $offset, size => $size };
    }
    my $strtab = $shdrs[$shstrndx]{offset};
    my %sections;
    for my $sh ( @shdrs ) {
        my $name = substr( $raw, $strtab + $sh->{name_off}, 64 );
        $name =~ s/\0.*//;
        $sh->{name} = $name;
        $sections{$name} = $sh;
    }
    my @phdrs;
    for my $i ( 0 .. $phnum - 1 ) {
        my $off = $phoff + $i * $phentsize;
        my ( $type, $flags, $offset, $vaddr, $paddr, $filesz, $memsz, $align ) = unpack 'V2 Q<6', substr( $raw, $off, 56 );
        push @phdrs, { type => $type, flags => $flags, offset => $offset, vaddr => $vaddr, paddr => $paddr, filesz => $filesz, memsz => $memsz, align => $align };
    }
    return { sections => \%sections, phdrs => \@phdrs };
}

my $host = Brocken->new->platform;
SKIP: {
    skip 'production .eh_frame is wired to the x86_64 frame descriptors', 1 unless $host->is_native && $host->is_x64;

    subtest 'normal ELF links emit mapped .eh_frame and PT_GNU_EH_FRAME' => sub {
        my $source = <<'BROCKEN';
sub f(i64 $n) :returns(i64) {
    my i64 $r = 0;
    try {
        $r = $n + 1;
    }
    catch ($e) {
        $r = 99;
    }
    return $r;
}
exit f(41);
BROCKEN
        my $brocken  = Brocken->new;
        my $module   = $brocken->compile($source);
        my $funcs    = $brocken->codegen->emit_functions( $module->functions );
        my $platform = Brocken::Katsuro::Platform::parse('x86_64-pc-linux-gnu');
        my $linker   = Brocken::Jenny::Linker::ELF64->new;
        my $output   = $brocken->tmpdir . '/eh_frame_elf';
        $linker->write_executable( $output, $funcs, $platform );

        my $raw = _raw_file($output);
        ok defined $raw && length($raw) > 0, 'ELF with unwind metadata was written';
        my $elf = _elf_info($raw);
        my $eh  = $elf->{sections}{'.eh_frame'};
        my $hdr = $elf->{sections}{'.eh_frame_hdr'};
        ok $eh, '.eh_frame section is present at debug level 0';
        ok $hdr, '.eh_frame_hdr section is present at debug level 0';
        cmp_ok $eh->{size}, '>', 16, '.eh_frame has a CIE and at least one FDE';
        is $eh->{flags} & 2, 2, '.eh_frame is SHF_ALLOC';
        is $hdr->{flags} & 2, 2, '.eh_frame_hdr is SHF_ALLOC';
        cmp_ok $eh->{addr}, '>', 0, '.eh_frame has a virtual address';

        my ($eh_phdr) = grep { $_->{type} == 0x6474e550 } $elf->{phdrs}->@*;
        ok $eh_phdr, 'PT_GNU_EH_FRAME program header is present';
        is $eh_phdr->{offset}, $hdr->{offset}, 'PT_GNU_EH_FRAME points at .eh_frame_hdr';
        is $eh_phdr->{vaddr}, $hdr->{addr}, 'PT_GNU_EH_FRAME virtual address matches the section';
        is $eh_phdr->{filesz}, $hdr->{size}, 'PT_GNU_EH_FRAME covers the whole header table';
        my ($rx) = grep { $_->{type} == 1 && $_->{flags} == 5 } $elf->{phdrs}->@*;
        ok $rx, 'executable PT_LOAD segment is present';
        ok $rx && $eh_phdr->{offset} >= $rx->{offset} && $eh_phdr->{offset} + $eh_phdr->{filesz} <= $rx->{offset} + $rx->{filesz},
            'unwind header is inside the mapped RX segment';

        my $off = $hdr->{offset};
        my @enc = unpack 'C4', substr( $raw, $off, 4 );
        is \@enc, [ 1, 0x1B, 0x03, 0x3B ], 'header uses pcrel/datarel sdata4 pointers and a udata4 count';
        my $eh_base_pcrel = unpack 'l<', substr( $raw, $off + 4, 4 );
        is $eh_base_pcrel, $eh->{addr} - ( $hdr->{addr} + 4 ), 'eh_frame_ptr is pcrel to its own field';
        my $count = unpack 'V', substr( $raw, $off + 8, 4 );
        cmp_ok $count, '>', 0, 'header indexes at least one FDE';
        my @table = map { [ unpack 'l<2', substr( $raw, $off + 12 + $_ * 8, 8 ) ] } 0 .. $count - 1;
        my @locs  = map { $table[$_][0] + $hdr->{addr} } 0 .. $#table;
        my @fdes  = map { $table[$_][1] + $hdr->{addr} } 0 .. $#table;
        cmp_ok $fdes[0], '>=', $eh->{addr}, 'first FDE address lies inside .eh_frame';
        cmp_ok $fdes[0], '<', $eh->{addr} + $eh->{size}, 'first FDE address stays inside .eh_frame';

        my $eh_off   = $eh->{offset};
        my $eh_base  = $eh->{addr};
        my $cie_len  = unpack 'L<', substr( $raw, $eh_off, 4 );
        my $fde_off  = $cie_len + 4;
        my $cie_ptr  = unpack 'L<', substr( $raw, $eh_off + $fde_off + 4, 4 );
        is $cie_ptr, $fde_off + 4, 'FDE CIE pointer is the distance from its field back to the CIE';
        my $pcrel = unpack 'l<', substr( $raw, $eh_off + $fde_off + 8, 4 );
        is $pcrel, $locs[0] - ( $eh_base + $fde_off + 8 ), 'FDE initial location is pcrel to its own field';
        is ord( substr( $raw, $eh_off + $fde_off + 16, 1 ) ), 0, 'FDE carries a zero-length augmentation after the range';

        unlink $output;
    };
}
done_testing;
