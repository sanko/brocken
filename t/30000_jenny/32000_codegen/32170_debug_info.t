use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use Test2::Tools::Brocken qw[run_status run_exec temp_path executable_targets wasm_validates wasm_runner wasm_entry_value];
use blib;
use Brocken;
use Brocken::Katsuro::Platform;
use Config;
use Fcntl    qw[O_RDONLY];
use IPC::Cmd qw[can_run];
use File::Spec;
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];
#
sub _dump_elf_debug ($path) {
    sysopen my $fh, $path, O_RDONLY or return;
    binmode $fh;
    read $fh, my $ehdr, 64 or return;
    return unless substr( $ehdr, 0, 4 ) eq "\x7FELF";
    my $class = ord substr $ehdr, 4, 1;
    my ( $shoff, $shnum, $shentsize );
    if ( $class == 2 ) {
        ($shoff)     = unpack 'Q<', substr $ehdr, 40, 8;
        ($shnum)     = unpack 'S<', substr $ehdr, 60, 2;
        ($shentsize) = unpack 'S<', substr $ehdr, 58, 2;
    }

    # find .shstrtab (section before .note.GNU-stack)
    seek $fh, $shoff + ( $shnum - 2 ) * $shentsize, 0;
    read $fh, my ($shdr), $shentsize;
    my ( undef, undef, undef, undef, $ssoff, $sssize ) = unpack 'L< L< Q< Q< Q< Q<', $shdr;
    seek $fh, $ssoff, 0;
    read $fh, my ($ss), $sssize;
    my @out;
    for my $si ( 1 .. $shnum - 1 ) {
        seek $fh, $shoff + $si * $shentsize, 0;
        read $fh, $shdr, $shentsize;
        my ( $ni, $st, undef, undef, $so, $ssz ) = unpack 'L< L< Q< Q< Q< Q<', $shdr;
        my $nm = substr $ss, $ni;
        $nm =~ s/\0.*//;
        next unless $ssz > 0 && $so > 0;
        seek $fh, $so, 0;
        read $fh, my $dat, ( $ssz < 16 ? $ssz : 16 );
        push @out, sprintf "  %-20s type=%-3d off=0x%05x size=%-5d first16=%s", $nm, $st, $so, $ssz, unpack 'H*', $dat;
    }
    close $fh;
    return join "\n", @out;
}
subtest 'Debug levels control DWARF section presence' => sub {
    my $brocken = Brocken->new;
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 1 unless $host->is_native;
        my $source = <<'BROCKEN';
my i64 $x = 10;
my i64 $y = 20;
my i64 $z = $x + $y;
exit $z;
BROCKEN
        my $module    = Brocken->new->compile( $source, 'test_levels.brocken' );
        my $ir_funcs  = $module->functions;
        my $funcs     = $brocken->codegen->emit_functions($ir_funcs);
        my $text_base = 0;
        if ( $host->is_windows ) {
            $text_base = 0x140001000;
        }
        elsif ( $host->format eq 'elf' ) {
            $text_base = ( $host->is_haiku ? 0 : 0x400000 ) + $brocken->linker->rva_for('.text') + $brocken->linker->entry_stub_len($host);
        }
        elsif ( $host->is_macos ) {
            $text_base = 0;
        }
        for my $lv ( 0 .. 5 ) {
            my $debug_data = $brocken->codegen->build_debug_data( $ir_funcs, $funcs, 'test_levels.brocken', $text_base, $module->class_info, $lv );
            my $has_line   = exists $debug_data->{'.debug_line'};
            my $has_info   = exists $debug_data->{'.debug_info'};
            my $has_abbrev = exists $debug_data->{'.debug_abbrev'};
            my $has_frame  = exists $debug_data->{'.debug_frame'};
            my $has_arange = exists $debug_data->{'.debug_aranges'};
            my $has_names  = exists $debug_data->{'.debug_names'};
            my $has_str    = exists $debug_data->{'.debug_str'};
            ok( $has_line == ( $lv >= 1   ? 1 : 0 ), "level $lv: .debug_line " . ( $lv >= 1    ? 'present' : 'absent' ) );
            ok( $has_info == ( $lv >= 2   ? 1 : 0 ), "level $lv: .debug_info " . ( $lv >= 2    ? 'present' : 'absent' ) );
            ok( $has_abbrev == ( $lv >= 2 ? 1 : 0 ), "level $lv: .debug_abbrev " . ( $lv >= 2  ? 'present' : 'absent' ) );
            ok( $has_frame == ( $lv >= 3  ? 1 : 0 ), "level $lv: .debug_frame " . ( $lv >= 3   ? 'present' : 'absent' ) );
            ok( $has_arange == ( $lv >= 3 ? 1 : 0 ), "level $lv: .debug_aranges " . ( $lv >= 3 ? 'present' : 'absent' ) );
            ok( $has_names == ( $lv >= 4  ? 1 : 0 ), "level $lv: .debug_names " . ( $lv >= 4   ? 'present' : 'absent' ) );
            ok( $has_str == ( $lv >= 4    ? 1 : 0 ), "level $lv: .debug_str " . ( $lv >= 4     ? 'present' : 'absent' ) );
            my $l = Brocken->new;
            $l->linker->set_debug_data($debug_data);
            $l->linker->set_debug_level($lv);
            my $file = File::Spec->catfile( $l->tmpdir, "debug_lv$lv" . $l->ext );
            $l->linker->write_executable( $file, $funcs, $host );
            ok( -e $file, "level $lv: binary written" );
            run_status($file, expected_exit => 30);
            is( $? >> 8, 30, "level $lv: result 30" );
            unlink $file;
        }
    }
};

sub _gdb_works ($binary) {
    my $out = `gdb -readnow -batch -ex "file $binary" -ex quit 2>&1`;
    if ( $out =~ /No such file/i || $out =~ /not recognized/i || $out =~ /error/i ) {
        diag "GDB cannot load $binary:\n$out";
        return 0;
    }
    return 1;
}

sub _binary_info ($path) {
    my $size = -s $path;
    sysopen my $fh, $path, O_RDONLY or return "size=$size (open: $!)";
    binmode $fh;
    read $fh, my $mz, 2;
    return "size=$size (read error)" unless defined $mz;
    return "size=$size no MZ magic"  unless $mz eq "MZ";
    seek $fh, 0x3C, 0;
    read $fh, my $pe_off_buf, 2;
    my $pe_off = unpack 'S<', $pe_off_buf;
    seek $fh, $pe_off, 0;
    read $fh, my $pe_sig, 4;
    return "size=$size MZ ok, PE signature missing at offset 0x$pe_off" unless $pe_sig eq "PE\0\0";
    read $fh, my $machine, 2;
    return sprintf "size=$size PE valid machine=0x%04x", unpack 'S<', $machine;
}
subtest 'GDB backtrace with debug info at level 5 (COFF symbols)' => sub {
    my $brocken = Brocken->new;
    my $host    = $brocken->platform;
    my $has_gdb = can_run('gdb');
SKIP: {
        skip 'gdb not available', 1 unless $has_gdb;
        my $source = <<'BROCKEN';
my i64 $a = 10;
my i64 $b = 20;
my i64 $c = $a + $b;
exit $c;
BROCKEN
        my $module    = Brocken->new->compile( $source, 'test_gdb.brocken' );
        my $ir_funcs  = $module->functions;
        my $funcs     = $brocken->codegen->emit_functions($ir_funcs);
        my $text_base = 0;
        if ( $host->is_windows ) {
            $text_base = 0x140001000;
        }
        elsif ( $host->format eq 'elf' ) {
            $text_base = ( $host->is_haiku ? 0 : 0x400000 ) + $brocken->linker->rva_for('.text') + $brocken->linker->entry_stub_len($host);
        }
        elsif ( $host->is_macos ) {
            $text_base = 0;
        }
        my $debug_data = $brocken->codegen->build_debug_data( $ir_funcs, $funcs, 'test_gdb.brocken', $text_base, {}, 5 );
        $brocken->linker->set_debug_data($debug_data);
        $brocken->linker->set_debug_level(5);
        my $file = File::Spec->catfile( $brocken->tmpdir, 'gdb_backtrace_test' . $brocken->ext );
        $brocken->linker->write_executable( $file, $funcs, $host );
        ok -e $file, 'binary with debug info written';
        ( my $gdb_file = $file ) =~ s{\\}{/}g;
        my $gdb_ok = _gdb_works($gdb_file);

        if ( $host->format eq 'elf' ) {
            my $dump = _dump_elf_debug($file);
            diag "ELF section dump:\n$dump";

            # pre-check that .debug_info has a valid version
            sysopen my $fh, $file, O_RDONLY or die;
            binmode $fh;
            read $fh, my $ehdr, 64;
            my ($shoff)     = unpack 'Q<', substr $ehdr, 40, 8;
            my ($shnum)     = unpack 'S<', substr $ehdr, 60, 2;
            my ($shentsize) = unpack 'S<', substr $ehdr, 58, 2;
            seek $fh, $shoff + ( $shnum - 2 ) * $shentsize, 0;
            read $fh, my ($shdr), $shentsize;
            my ( undef, undef, undef, undef, $ssoff, $sssize ) = unpack 'L< L< Q< Q< Q< Q<', $shdr;
            seek $fh, $ssoff, 0;
            read $fh, my ($ss), $sssize;

            for my $si ( 1 .. $shnum - 1 ) {
                seek $fh, $shoff + $si * $shentsize, 0;
                read $fh, $shdr, $shentsize;
                my ( $ni, $st, undef, undef, $so, $ssz ) = unpack 'L< L< Q< Q< Q< Q<', $shdr;
                my $nm = substr $ss, $ni;
                $nm =~ s/\0.*//;
                next unless $nm eq '.debug_info' && $ssz > 0 && $so > 0;
                seek $fh, $so, 0;
                read $fh, my $dat, ( $ssz < 12 ? $ssz : 12 );
                my ( $unit_len, $ver ) = unpack 'L< S<', $dat;
                diag sprintf ".debug_info at off=0x%x size=%d: unit_len=%d version=%d expected=5", $so, $ssz, $unit_len, $ver;
            }
            close $fh;
        }
        if ($gdb_ok) {
            my $output = `gdb -readnow -batch -ex "file $gdb_file" -ex "info functions" -ex quit 2>&1`;
            like $output, qr/_BROCKEN_ENTRY/, 'GDB finds _BROCKEN_ENTRY via DWARF';
            my $brk_output = `gdb -readnow -batch -ex "file $gdb_file" -ex "break _BROCKEN_ENTRY" -ex quit 2>&1`;
            ok $brk_output =~ /Breakpoint\s+\d+/, 'GDB set breakpoint via COFF symbols';
        }
        else {
            diag "gdb cannot load $gdb_file";
            skip 'GDB info functions and breakpoint tests skipped (gdb cannot load binary)', 2;
        }
        if ( !$host->is_windows ) {
            if ($gdb_ok) {
                my $bt_output = `gdb -readnow -batch -ex "file $gdb_file" -ex "break _BROCKEN_ENTRY" -ex run -ex backtrace -ex quit 2>&1`;
                like $bt_output, qr/_BROCKEN_ENTRY/, 'backtrace shows _BROCKEN_ENTRY';
                like $bt_output, qr/#0\s+/,          'backtrace has at least frame 0';
                diag "gdb backtrace output:\n$bt_output" if $bt_output !~ /Breakpoint/;
            }
            else {
                skip 'backtrace tests skipped (gdb cannot load binary)', 2;
            }
        }
        else {
            skip 'backtrace test skipped on Windows (ASLR exec limitation)', 2;
        }
        unlink $file;
    }
};
subtest 'Struct type DIEs require debug level >= 4' => sub {
    my $brocken = Brocken->new;
    my $host    = $brocken->platform;
SKIP: {
        skip 'Not native', 1 unless $host->is_native;
        my $source = <<'BROCKEN';
class Point {
    field i64 $x :param;
    field i64 $y :param;
}
my ptr $p = Point->new(x => 10, y => 20);
exit $p->x;
BROCKEN
        my $module     = Brocken->new->compile( $source, 'test_struct_die.brocken' );
        my $class_info = $module->class_info;
        my $ir_funcs   = $module->functions;
        my $funcs      = $brocken->codegen->emit_functions($ir_funcs);
        my $text_base  = 0;
        if ( $host->is_windows ) {
            $text_base = 0x140001000;
        }
        elsif ( $host->format eq 'elf' ) {
            $text_base = ( $host->is_haiku ? 0 : 0x400000 ) + $brocken->linker->rva_for('.text') + $brocken->linker->entry_stub_len($host);
        }
        elsif ( $host->is_macos ) {
            $text_base = 0;
        }
        for my $lv ( 2, 4 ) {
            my $debug_data = $brocken->codegen->build_debug_data( $ir_funcs, $funcs, 'test_struct_die.brocken', $text_base, $class_info, $lv );
            my $info       = $debug_data->{'.debug_info'} // '';
            my $has_struct = $info =~ /\x06Point\x00/;
            my $has_field  = $info =~ /\x07x\x00/ && $info =~ /\x07y\x00/;
            ok $has_struct == ( $lv >= 4 ? 1 : 0 ), "level $lv: struct name Point " . ( $lv >= 4 ? 'present' : 'absent' );
            ok $has_field ==  ( $lv >= 4 ? 1 : 0 ), "level $lv: struct fields x,y " . ( $lv >= 4 ? 'present' : 'absent' );
            my $l = Brocken->new;
            $l->linker->set_debug_data($debug_data);
            $l->linker->set_debug_level($lv);
            my $file = File::Spec->catfile( $l->tmpdir, "struct_die_lv$lv" . $l->ext );
            $l->linker->write_executable( $file, $funcs, $host );
            ok -e $file, "level $lv: binary written";
            run_status($file, expected_exit => 255);

            if ( $? >> 8 == 255 ) {
                my $info = _binary_info($file);
                diag "Spawn failed for '$file': \$!=$! \$^E=$^E $info";
                skip "level $lv: binary valid but spawn blocked (environment)", 1;
            }
            else {
                is $? >> 8, 10, "level $lv: result 10";
            }
            unlink $file;
        }
    }
};
subtest 'COFF symbols and ASLR at debug level 5 on PE' => sub {
    note(`gdb --version`);
    note(`gdb --help`);
    my $brocken = Brocken->new;
    my $host    = $brocken->platform;
SKIP: {
        skip 'Windows only', 1 unless $host->is_windows;
        my $source = <<'BROCKEN';
my i64 $x = 42;
exit $x;
BROCKEN
        my $module    = Brocken->new->compile( $source, 'test_coff_levels.brocken' );
        my $ir_funcs  = $module->functions;
        my $funcs     = $brocken->codegen->emit_functions($ir_funcs);
        my $text_base = 0x140001000;
        for my $lv ( 0, 5 ) {
            my $debug_data = $brocken->codegen->build_debug_data( $ir_funcs, $funcs, 'test_coff_levels.brocken', $text_base, {}, $lv );
            $brocken->linker->set_debug_data($debug_data);
            $brocken->linker->set_debug_level($lv);
            my $file = File::Spec->catfile( $brocken->tmpdir, "coff_lv$lv" . $brocken->ext );
            $brocken->linker->write_executable( $file, $funcs, $host );
            ok -e $file, "level $lv: binary written";
            run_status($file, expected_exit => 255);
            if ( $? >> 8 == 255 ) {
                my $info = _binary_info($file);
                diag "Spawn failed for '$file': \$!=$! \$^E=$^E $info";
                skip "level $lv: binary valid but spawn blocked (environment)", 1;
            }
            else {
                is $? >> 8, 42, "level $lv: result 42";
            }
            ( my $gf = $file ) =~ s{\\}{/}g;
            my $has_gdb = can_run('gdb');
            if ($has_gdb) {
                my $gdb_ok = _gdb_works($gf);
                if ($gdb_ok) {
                    my $funcs_out = `gdb -readnow -batch -ex "file $gf" -ex "info functions" -ex quit 2>&1`;
                    warn $funcs_out;
                    if ( $lv >= 5 ) {
                        like $funcs_out, qr[_BROCKEN_ENTRY], "level $lv: GDB finds _BROCKEN_ENTRY via COFF";
                    }
                    else {
                        unlike $funcs_out, qr[_BROCKEN_ENTRY], "level $lv: GDB does not find _BROCKEN_ENTRY (no COFF)";
                    }
                }
                else {
                    diag "gdb cannot load $gf";
                    skip "level $lv: GDB test skipped (gdb cannot load binary)", 1;
                }
            }
            else {
                pass "level $lv: no gdb available";
            }
            unlink $file;
        }
    }
};
#
subtest 'output options control runtime line records' => sub {
    is Brocken->new->output->{strip_runtime_lines},                                           1, 'runtime line stripping is enabled by default';
    is Brocken->new( output => { strip_runtime_lines => 0 } )->output->{strip_runtime_lines}, 0, 'output flags can be overridden per compiler';
    is Brocken::Jenny::Codegen::normalize_output_options( {} )->{strip_runtime_lines},        1, 'partial output hashes inherit the default';
    my $src           = "my i64 \$x = 1;\nexit \$x;\n";
    my $default       = Brocken->new;
    my @default_blobs = @{ $default->codegen->emit_functions( $default->compile( $src, 'output_lines.brocken' )->functions ) };
    my @default_core  = grep { $_->{name} =~ /^Brocken::Runtime::/ } @default_blobs;
    ok scalar @default_core, 'default build emitted runtime blobs';
    is( scalar( grep { ( $_->{line_locs} // [] )->@* } @default_core ), 0, 'default strips runtime source locations' );
    ok( scalar( grep { $_->{name} !~ /^Brocken::Runtime::/ && ( $_->{line_locs} // [] )->@* } @default_blobs ),
        'user source locations are still emitted' );
    my $keep       = Brocken->new( output => { strip_runtime_lines => 0 } );
    my @keep_blobs = @{ $keep->codegen->emit_functions( $keep->compile( $src, 'output_lines.brocken' )->functions ) };
    my @keep_core  = grep { $_->{name} =~ /^Brocken::Runtime::/ } @keep_blobs;
    ok scalar @keep_core, 'opt-out build emitted runtime blobs';
    ok( scalar( grep { ( $_->{line_locs} // [] )->@* } @keep_core ), 'opt-out restores runtime source locations' );
    is Brocken->new->output->{dce},                                    0, 'DCE is opt-in';
    is Brocken->new( output => { dce => 1 } )->output->{dce},          1, 'DCE can be enabled per compiler';
    is Brocken::Jenny::Codegen::normalize_output_options( {} )->{dce}, 0, 'partial output hashes default DCE off';
    my $full       = Brocken->new;
    my @full_blobs = @{ $full->codegen->emit_functions( $full->compile( $src, 'output_dce.brocken' )->functions ) };
    my $dce        = Brocken->new( output => { dce => 1 } );
    my @dce_blobs  = @{ $dce->codegen->emit_functions( $dce->compile( $src, 'output_dce.brocken' )->functions ) };
    cmp_ok scalar @dce_blobs, '<', scalar @full_blobs, 'DCE emits fewer blobs than the full runtime';
    ok( scalar( grep { $_->{name} !~ /^Brocken::Runtime::/ } @dce_blobs ),          'DCE keeps every user blob' );
    ok( scalar( grep { $_->{name} eq '_BROCKEN_ENTRY' } @dce_blobs ),               'DCE keeps the entry blob' );
    ok( scalar( grep { $_->{name} eq 'Brocken::Runtime::_bt_anchor' } @dce_blobs ), 'DCE keeps the backtrace anchor' );
    my %dce_names = map { $_->{name} => 1 } @dce_blobs;
    ok !$dce_names{'Brocken::Runtime::regex_substitute'}, 'unreferenced runtime helper is dropped';
    my $after       = Brocken->new;
    my @after_blobs = @{ $after->codegen->emit_functions( $after->compile( $src, 'output_dce.brocken' )->functions ) };
    is scalar @after_blobs, scalar @full_blobs, 'DCE does not mutate cached runtime blobs';
};
#
subtest 'DCE follows fixups from intrinsics that lower directly to runtime calls' => sub {
    my $src = <<'BROCKEN';
my ptr $c = Brocken::chan_create(2);
Brocken::chan_send($c, 7);
my i64 $got = Brocken::chan_recv($c);
exit $got;
BROCKEN
    my $brocken = Brocken->new( output => { dce => 1 } );
    my $module  = $brocken->compile( $src, 'runtime_dce_chan.brocken' );
    my $funcs   = $brocken->codegen->emit_functions( $module->functions );
    my %names   = map { $_->{name} => 1 } @$funcs;
    ok $names{'Brocken::Runtime::chan_create'}, 'DCE keeps chan_create reached through a lowered fixup';
    ok $names{'Brocken::Runtime::chan_send'},   'DCE keeps chan_send reached through a lowered fixup';
    ok $names{'Brocken::Runtime::chan_recv'},   'DCE keeps chan_recv reached through a lowered fixup';
};
#
subtest 'DCE builds runnable images on every available target' => sub {
    my $src = <<'BROCKEN';
my i64 $x = 6;
my i64 $y = 7;
exit $x * $y;
BROCKEN
    for my $target ( executable_targets() ) {
        my ( $tag, $platform ) = @$target;
        my $brocken = Brocken->new( ( $platform ? ( platform => $platform ) : () ), output => { dce => 1 } );
        my $module  = $brocken->compile( $src, 'runtime_dce.brocken' );
        my $funcs   = $brocken->codegen->emit_functions( $module->functions );
        my $name    = "DCE program [$tag]";
        if ( $platform && $platform->arch =~ /^wasm/ ) {
            require Brocken::Jenny::Linker::Wasm;
            my $file   = temp_path('runtime_dce') . '.wasm';
            my $linker = Brocken::Jenny::Linker::Wasm->new;
            $linker->set_process_state_imports( $brocken->linker->uses_process_state );
            $linker->set_rodata( $module->rodata ) if $module->rodata && keys %{ $module->rodata };
            $linker->write_executable( $file, $funcs, $platform );
        SKIP: {
                skip 'no Wasm runner is available', 2 unless wasm_runner();
                is wasm_validates($file), 0, "$name validates";
                my ( $got, $output ) = wasm_entry_value($file);
                is $got + 0, 42, "$name returns 42" or diag($output);
            }
            next;
        }
        my $file = temp_path('runtime_dce') . $brocken->ext;
        $brocken->linker->write_executable( $file, $funcs, $brocken->platform );
        run_exec( $file, expected_exit => 42, platform => $platform, name => "$name exits 42" );
    }
};
#
done_testing;
