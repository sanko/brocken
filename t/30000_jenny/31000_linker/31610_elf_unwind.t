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
    my $phoff     = unpack 'Q<', substr( $raw, 0x20, 8 );
    my $shoff     = unpack 'Q<', substr( $raw, 0x28, 8 );
    my $phentsize = unpack 'v',  substr( $raw, 0x36, 2 );
    my $phnum     = unpack 'v',  substr( $raw, 0x38, 2 );
    my $shentsize = unpack 'v',  substr( $raw, 0x3A, 2 );
    my $shnum     = unpack 'v',  substr( $raw, 0x3C, 2 );
    my $shstrndx  = unpack 'v',  substr( $raw, 0x3E, 2 );
    my @shdrs;

    for my $i ( 0 .. $shnum - 1 ) {
        my $off = $shoff + $i * $shentsize;
        my ( $name_off, $type, $flags, $addr, $offset, $size ) = unpack 'V2 Q<4', substr( $raw, $off, 40 );
        push @shdrs, { name_off => $name_off, type => $type, flags => $flags, addr => $addr, offset => $offset, size => $size };
    }
    my $strtab = $shdrs[$shstrndx]{offset};
    my %sections;
    for my $sh (@shdrs) {
        my $name = substr( $raw, $strtab + $sh->{name_off}, 64 );
        $name =~ s/\0.*//;
        $sh->{name} = $name;
        $sections{$name} = $sh;
    }
    my @phdrs;
    for my $i ( 0 .. $phnum - 1 ) {
        my $off = $phoff + $i * $phentsize;
        my ( $type, $flags, $offset, $vaddr, $paddr, $filesz, $memsz, $align ) = unpack 'V2 Q<6', substr( $raw, $off, 56 );
        push @phdrs,
            {
            type   => $type,
            flags  => $flags,
            offset => $offset,
            vaddr  => $vaddr,
            paddr  => $paddr,
            filesz => $filesz,
            memsz  => $memsz,
            align  => $align
            };
    }
    return { sections => \%sections, phdrs => \@phdrs };
}

sub _needed_libs ( $raw, $elf ) {
    my $dyn = $elf->{sections}{'.dynamic'} or return;
    my $str = $elf->{sections}{'.dynstr'}  or return;
    my @libs;
    for ( my $off = $dyn->{offset}; $off + 16 <= $dyn->{offset} + $dyn->{size}; $off += 16 ) {
        my ( $tag, $val ) = unpack 'Q<2', substr( $raw, $off, 16 );
        last if $tag == 0;
        next unless $tag == 1;    # DT_NEEDED
        my $start = $str->{offset} + $val;
        my $end   = index( $raw, "\0", $start );
        next if $end < 0;
        push @libs, substr( $raw, $start, $end - $start );
    }
    return @libs;
}
my $host = Brocken->new->platform;
SKIP: {
    skip 'production .eh_frame is wired to the x86_64 frame descriptors', 5 unless $host->is_native && $host->is_x64;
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
        my $platform = Brocken::Katsuro::Platform::parse('x86_64-pc-linux-gnu');
        my $brocken  = Brocken->new( platform => $platform );
        my $module   = $brocken->compile($source);
        my $funcs    = $brocken->codegen->emit_functions( $module->functions );
        my $linker   = Brocken::Jenny::Linker::ELF64->new;
        my $output   = $brocken->tmpdir . '/eh_frame_elf';
        $linker->write_executable( $output, $funcs, $platform );
        my $raw = _raw_file($output);
        ok defined $raw && length($raw) > 0, 'ELF with unwind metadata was written';
        my $elf = _elf_info($raw);
        my $eh  = $elf->{sections}{'.eh_frame'};
        my $hdr = $elf->{sections}{'.eh_frame_hdr'};
        ok $eh,  '.eh_frame section is present at debug level 0';
        ok $hdr, '.eh_frame_hdr section is present at debug level 0';
        cmp_ok $eh->{size}, '>', 16, '.eh_frame has a CIE and at least one FDE';
        is $eh->{flags} & 2,  2, '.eh_frame is SHF_ALLOC';
        is $hdr->{flags} & 2, 2, '.eh_frame_hdr is SHF_ALLOC';
        cmp_ok $eh->{addr}, '>', 0, '.eh_frame has a virtual address';
        my ($eh_phdr) = grep { $_->{type} == 0x6474e550 } $elf->{phdrs}->@*;
        ok $eh_phdr, 'PT_GNU_EH_FRAME program header is present';
        is $eh_phdr->{offset}, $hdr->{offset}, 'PT_GNU_EH_FRAME points at .eh_frame_hdr';
        is $eh_phdr->{vaddr},  $hdr->{addr},   'PT_GNU_EH_FRAME virtual address matches the section';
        is $eh_phdr->{filesz}, $hdr->{size},   'PT_GNU_EH_FRAME covers the whole header table';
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
        cmp_ok $fdes[0], '>=', $eh->{addr},               'first FDE address lies inside .eh_frame';
        cmp_ok $fdes[0], '<',  $eh->{addr} + $eh->{size}, 'first FDE address stays inside .eh_frame';
        my $eh_off  = $eh->{offset};
        my $eh_base = $eh->{addr};
        my $cie_len = unpack 'L<', substr( $raw, $eh_off, 4 );
        my $fde_off = $cie_len + 4;
        is ord( substr( $raw, $eh_off + 8, 1 ) ),  1,      'CIE version is 1';
        is substr( $raw, $eh_off + 9, 4 ),         'zPLR', 'native CIE declares the personality and LSDA augmentations';
        is ord( substr( $raw, $eh_off + 17, 1 ) ), 7,      'CIE augmentation data is seven bytes';
        is ord( substr( $raw, $eh_off + 18, 1 ) ), 0x1B,   'personality pointer uses pcrel|sdata4 encoding';
        is ord( substr( $raw, $eh_off + 23, 1 ) ), 0x1B,   'LSDA pointer uses pcrel|sdata4 encoding';
        is ord( substr( $raw, $eh_off + 24, 1 ) ), 0x1B,   'FDE initial location uses pcrel|sdata4 encoding';
        my $cie_ptr = unpack 'L<', substr( $raw, $eh_off + $fde_off + 4, 4 );
        is $cie_ptr, $fde_off + 4, 'FDE CIE pointer is the distance from its field back to the CIE';
        my $pcrel = unpack 'l<', substr( $raw, $eh_off + $fde_off + 8, 4 );
        is $pcrel,   $locs[0] - ( $eh_base + $fde_off + 8 ),     'FDE initial location is pcrel to its own field';
        is $fdes[0], $eh_base + $fde_off,                        'header FDE address points at the FDE length field';
        is ord( substr( $raw, $eh_off + $fde_off + 16, 1 ) ), 4, 'FDE carries a 4-byte LSDA augmentation after the range';
        my $lsda = $elf->{sections}{'.gcc_except_table'};
        ok $lsda, 'private .gcc_except_table is present';
        is ord( substr( $raw, $lsda->{offset}, 1 ) ), 0xFF, 'LSDA starts with the LPStart-omitted byte libunwind expects';
        is unpack( 'V', substr( $raw, $lsda->{offset} + 8, 4 ) ), 0x424B4C53, 'the Brocken magic follows the eight-byte prefix';
        my @lsda_addrs;
        my $walk = $eh_off + $fde_off;

        while ( $walk + 8 <= $eh_off + $eh->{size} ) {
            my $len = unpack 'L<', substr( $raw, $walk, 4 );
            last if $len == 0;
            my $body    = $walk + 4;
            my $aug_len = ord substr( $raw, $body + 12, 1 );
            last unless $aug_len == 4;
            my $field    = $body + 13;
            my $lsda_rel = unpack 'l<', substr( $raw, $field, 4 );
            push @lsda_addrs, $eh_base + ( $field - $eh_off ) + $lsda_rel;
            $walk = $body + $len;
        }
        ok @lsda_addrs, 'every FDE in the walk has an LSDA pointer';
        cmp_ok scalar( grep {$_} @lsda_addrs ), '>', 0, 'at least one FDE points at a handler table';
        for my $addr ( grep {$_} @lsda_addrs ) {
            cmp_ok $addr, '>=', $lsda->{addr},                 'LSDA pointer lies at or after .gcc_except_table';
            cmp_ok $addr, '<',  $lsda->{addr} + $lsda->{size}, 'LSDA pointer stays inside .gcc_except_table';
        }

        # The site ranges and landings are offsets from their record so a PIE load bias cancels out in the personality.
        # Resolving each one against the record's virtual address must land inside .text.
        my $text = $elf->{sections}{'.text'};
        for my $addr ( grep {$_} @lsda_addrs ) {
            my $rec_off = $lsda->{offset} + ( $addr - $lsda->{addr} );
            my $sites   = unpack 'V', substr( $raw, $rec_off + 12, 4 );
            cmp_ok $sites, '>', 0, 'LSDA record carries at least one site';
            for my $i ( 0 .. $sites - 1 ) {
                my ( $start, $end, $landing ) = unpack 'q<3', substr( $raw, $rec_off + 16 + $i * 32, 24 );
                cmp_ok $addr + $start,   '>=', $text->{addr},               'site start offset resolves into .text';
                cmp_ok $addr + $start,   '<',  $text->{addr} + $text->{size}, 'site start offset stays inside .text';
                cmp_ok $addr + $end,     '>',  $text->{addr},               'site end offset resolves into .text';
                cmp_ok $addr + $end,     '<=', $text->{addr} + $text->{size}, 'site end offset stays inside .text';
                cmp_ok $addr + $landing, '>=', $text->{addr},               'landing offset resolves into .text';
                cmp_ok $addr + $landing, '<',  $text->{addr} + $text->{size}, 'landing offset stays inside .text';
            }
        }
        unlink $output;
    };
    subtest 'Haiku PIE stores LSDA ranges relative to the record' => sub {
        my $platform = Brocken::Katsuro::Platform::parse('x86_64-pc-haiku-elf');
        is $platform->is_haiku, 1, 'Haiku target profile is selected';
        my $brocken = Brocken->new( platform => $platform );
        my $module  = $brocken->compile(<<'BROCKEN');
try {
    throw 7;
} catch ($e) {
    exit 3;
}
exit 9;
BROCKEN
        my $funcs  = $brocken->codegen->emit_functions( $module->functions );
        my $linker = Brocken::Jenny::Linker::ELF64->new;
        my $output = $brocken->tmpdir . '/haiku_pie_unwind';
        $linker->write_executable( $output, $funcs, $platform );
        my $raw = _raw_file($output);
        ok defined $raw && length($raw) > 0, 'Haiku ELF with unwind metadata was written';
        my $elf = _elf_info($raw);
        is unpack( 'v', substr( $raw, 16, 2 ) ), 3, 'Haiku executable is ET_DYN so it can load at a random base';
        my $lsda = $elf->{sections}{'.gcc_except_table'};
        my $text = $elf->{sections}{'.text'};
        ok $lsda && $text, 'unwind table and text section are present';

        my $record = $lsda->{offset};
        my $count  = unpack 'V', substr( $raw, $record + 12, 4 );
        cmp_ok $count, '>', 0, 'Haiku LSDA contains a site';
        for my $i ( 0 .. $count - 1 ) {
            my ( $start, $end, $landing ) = unpack 'q<3', substr( $raw, $record + 16 + $i * 32, 24 );

            # A link-time absolute address would be several hundred thousand bytes away from the record; an offset is
            # at most the image size. Resolve both ends against the link-time record address and require .text.
            cmp_ok $lsda->{addr} + $start,   '>=', $text->{addr},                 'start offset resolves into .text';
            cmp_ok $lsda->{addr} + $start,   '<',  $text->{addr} + $text->{size}, 'start offset stays inside .text';
            cmp_ok $lsda->{addr} + $end,     '>',  $text->{addr},                 'end offset resolves into .text';
            cmp_ok $lsda->{addr} + $end,     '<=', $text->{addr} + $text->{size}, 'end offset stays inside .text';
            cmp_ok $lsda->{addr} + $landing, '>=', $text->{addr},                 'landing offset resolves into .text';
            cmp_ok $lsda->{addr} + $landing, '<',  $text->{addr} + $text->{size}, 'landing offset stays inside .text';
        }
        unlink $output;
    };
    subtest 'native EH helpers link libgcc without a landing-pad table' => sub {
        my $platform = Brocken::Katsuro::Platform::parse('x86_64-pc-linux-gnu');
        my $brocken  = Brocken->new( platform => $platform );
        my $module   = $brocken->compile('exit 0;');
        my $funcs    = $brocken->codegen->emit_functions( $module->functions );
        my $linker   = Brocken::Jenny::Linker::ELF64->new;
        my $output   = $brocken->tmpdir . '/no_landing_pad_elf';
        $linker->write_executable( $output, $funcs, $platform );
        my $raw = _raw_file($output);
        ok defined $raw && length($raw) > 0, 'ELF without try/catch was written';
        my $elf = _elf_info($raw);
        ok !$elf->{sections}{'.gcc_except_table'}, 'no .gcc_except_table when there are no landing pads';
        my @needed = _needed_libs( $raw, $elf );
        ok scalar(@needed) > 0,                    'ELF has DT_NEEDED entries';
        ok grep { $_ eq 'libgcc_s.so.1' } @needed, 'native EH helpers pull in libgcc_s.so.1';
        unlink $output;
    };
    subtest 'OpenBSD links libc++abi for the unwind helpers instead of libgcc' => sub {
        my $platform = Brocken::Katsuro::Platform::parse('x86_64-pc-openbsd-elf');
        my $brocken  = Brocken->new( platform => $platform );
        my $module   = $brocken->compile('exit 0;');
        my $funcs    = $brocken->codegen->emit_functions( $module->functions );
        my $linker   = Brocken::Jenny::Linker::ELF64->new;
        my $output   = $brocken->tmpdir . '/openbsd_no_landing_pad_elf';
        $linker->write_executable( $output, $funcs, $platform );
        my $raw = _raw_file($output);
        ok defined $raw && length($raw) > 0, 'OpenBSD ELF without try/catch was written';
        my @needed = _needed_libs( $raw, _elf_info($raw) );
        ok grep( { $_ eq $platform->unwind_library_name } @needed ), 'OpenBSD records its unwind library in DT_NEEDED';
        ok !grep( { $_ eq 'libgcc_s.so.1' } @needed ), 'OpenBSD does not name the absent libgcc_s.so.1';
        unlink $output;
    };
    subtest 'rodata fixups resolve past .eh_frame into .rodata' => sub {
        my $platform = Brocken::Katsuro::Platform::parse('x86_64-pc-linux-gnu');
        my $brocken  = Brocken->new( platform => $platform );
        my $module   = $brocken->compile(<<'BROCKEN');
my String $s = "rodata marker";
say($s);
exit 0;
BROCKEN
        my $funcs  = $brocken->codegen->emit_functions( $module->functions );
        my $linker = Brocken::Jenny::Linker::ELF64->new;
        $linker->set_rodata( $module->rodata );
        my $output = $brocken->tmpdir . '/rodata_fixup_elf';
        $linker->write_executable( $output, $funcs, $platform );
        my $raw = _raw_file($output);
        ok defined $raw && length($raw) > 0, 'ELF with rodata fixups was written';
        my $elf    = _elf_info($raw);
        my $text   = $elf->{sections}{'.text'};
        my $rodata = $elf->{sections}{'.rodata'};
        ok $elf->{sections}{'.eh_frame'}, '.eh_frame sits between .text and .rodata';
        ok $rodata,                       '.rodata section is present' or return;

        # The linker patches each 4-byte RIP-relative displacement in its own copy of the text. Recompute the final
        # target from the emitted fixup offsets so this catches a rodata RVA that skips the mapped unwind sections.
        my $entry_size = $linker->entry_stub_len($platform);
        my $func_base  = 0;
        my @targets;
        for my $fd ( $funcs->@* ) {
            for my $fx ( $fd->{fixups}->@* ) {
                next unless $fx->{type} eq 'lea_rodata_rel32' && $fx->{target} =~ /^__str_/;
                my $pos = $entry_size + $func_base + $fx->{offset};
                my $rel = unpack 'l<', substr( $raw, $text->{offset} + $pos, 4 );
                push @targets, $text->{addr} + $pos + 4 + $rel;
            }
            $func_base += length( $fd->{bytes} );
        }
        cmp_ok scalar(@targets), '>', 0, 'at least one string rodata fixup was linked';
        my $inside = grep { $_ >= $rodata->{addr} && $_ < $rodata->{addr} + $rodata->{size} } @targets;
        is $inside, scalar @targets, 'every string rodata fixup lands inside .rodata';
        unlink $output;
    };
}
done_testing;
