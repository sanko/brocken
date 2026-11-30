use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Test2::Tools::Brocken qw[run_exec];
use Brocken;
use Brocken::Lindsay;
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];
use Brocken::Jenny::Linker::PE;
#
sub _pe_unwind_info ($path) {
    sysopen my $fh, $path, 0 or return;
    binmode $fh;
    local $/;
    my $raw = <$fh>;
    close $fh;
    my $pe       = unpack 'V', substr( $raw, 0x3C,     4 );
    my $nsect    = unpack 'v', substr( $raw, $pe + 6,  2 );
    my $size_opt = unpack 'v', substr( $raw, $pe + 20, 2 );
    my $opt      = $pe + 24;
    my $dirs     = $opt + 112;    # PE32+ data directories
    my %sections;

    for my $i ( 0 .. $nsect - 1 ) {
        my $off  = $opt + $size_opt + $i * 40;
        my $name = substr( $raw, $off, 8 );
        $name =~ s/\0.*//;
        $sections{$name} = {
            size => unpack( 'V', substr( $raw, $off + 8,  4 ) ),
            rva  => unpack( 'V', substr( $raw, $off + 12, 4 ) ),
            raw  => unpack( 'V', substr( $raw, $off + 16, 4 ) ),
            ptr  => unpack( 'V', substr( $raw, $off + 20, 4 ) )
        };
    }
    return {
        sections  => \%sections,
        dirs      => $dirs,
        pdata_rva => unpack( 'V', substr( $raw, $dirs + 24, 4 ) ),
        pdata_len => unpack( 'V', substr( $raw, $dirs + 28, 4 ) ),
        pdata_ptr => $sections{'.pdata'}{ptr},
        xdata_ptr => $sections{'.xdata'}{ptr},
        xdata_rva => $sections{'.xdata'}{rva},
        xdata_len => $sections{'.xdata'}{size},
        raw       => $raw
    };
}

sub _pe_rva_to_ptr ( $info, $rva ) {
    for my $section ( values %{ $info->{sections} } ) {
        next unless $rva >= $section->{rva} && $rva < $section->{rva} + $section->{size};
        return $section->{ptr} + ( $rva - $section->{rva} );
    }
    return undef;
}

sub _pe_cstr ( $raw, $ptr ) {
    return '' unless defined $ptr;
    my $end = index( $raw, "\0", $ptr );
    $end = length($raw) if $end < 0;
    return substr( $raw, $ptr, $end - $ptr );
}

# Return { dll name => [ imported symbol names ] } from the PE import directory.
sub _pe_imports ($info) {
    my $raw        = $info->{raw};
    my $import_rva = unpack 'V', substr( $raw, $info->{dirs} + 8, 4 );
    return {} unless $import_rva;
    my $dir_ptr = _pe_rva_to_ptr( $info, $import_rva );
    return {} unless defined $dir_ptr;
    my %imports;
    for ( my $off = 0;; $off += 20 ) {
        my ( $ilt_rva, $stamp, $forwarder, $name_rva, $first ) = unpack 'V5', substr( $raw, $dir_ptr + $off, 20 );
        last unless $ilt_rva || $name_rva || $first;
        my $dll = _pe_cstr( $raw, _pe_rva_to_ptr( $info, $name_rva ) );
        my $ilt = _pe_rva_to_ptr( $info, $ilt_rva );
        my @names;
        if ( defined $ilt ) {
            for ( my $j = 0;; $j += 8 ) {
                my $entry_rva = unpack 'Q<', substr( $raw, $ilt + $j, 8 );
                last unless $entry_rva;
                my $hint_name = _pe_rva_to_ptr( $info, $entry_rva );
                push @names, _pe_cstr( $raw, $hint_name + 2 ) if defined $hint_name;
            }
        }
        $imports{$dll} = \@names;
    }
    return \%imports;
}

# Decode the handler part of an x64 UNWIND_INFO record. HandlerData follows the language-handler RVA word.
sub _pe_unwind_record ( $info, $record_rva ) {
    my $raw = $info->{raw};
    my $ptr = _pe_rva_to_ptr( $info, $record_rva );
    return undef unless defined $ptr;
    my ( $version, $prolog, $slots, $frame_byte ) = unpack 'C4', substr( $raw, $ptr, 4 );
    my $cursor = 4 + 2 * $slots;
    $cursor += ( 4 - $cursor % 4 ) % 4;
    my $handler_rva = unpack 'V', substr( $raw, $ptr + $cursor, 4 );
    my $data_ptr    = $ptr + $cursor + 4;
    return {
        flags       => $version >> 3,
        prolog      => $prolog,
        frame_byte  => $frame_byte,
        handler_rva => $handler_rva,
        data_ptr    => $data_ptr,
        data_rva    => $record_rva + $cursor + 4,
        magic       => unpack( 'V', substr( $raw, $data_ptr, 4 ) )
    };
}
subtest executable => sub {
    my $brocken   = Brocken->new();
    my $platform  = $brocken->platform;
    my $module    = Brocken::Lindsay::IR::Module->new( name => 'standalone_win' );
    my $func_main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => Brocken::Lindsay::IR::Type::i32(), params => [] );
    $module->add_function($func_main);
    my $builder = Brocken::Lindsay::IR::Builder->new();
    $builder->position_at_end( $func_main->append_block('entry') );
    $builder->build_ret( Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i32(), value => 42 ) );
    my $codegen       = $brocken->codegen;
    my $machine_bytes = $codegen->emit_function($func_main);
    my $output_file   = $brocken->tmpdir . '/test_prog.exe';
    my $linker        = Brocken::Jenny::Linker::PE->new();
    $linker->write_executable( $output_file, $machine_bytes, $platform );
    ok -e $output_file, 'Windows executable file created successfully';
SKIP: {
        skip 'PE binary execution test requires x86_64 Windows', 1 unless $platform->is_windows;
        run_exec(
            $output_file,
            expected_exit => 42,
            platform      => $platform,
            name          => 'Standalone Windows binary executed natively and returned the correct exit code!'
        );
    }
    unlink $output_file;
};
subtest dll => sub {
    my $brocken  = Brocken->new();
    my $platform = $brocken->platform;
    my $module   = Brocken::Lindsay::IR::Module->new( name => 'shared_pe' );
    my $func_ext = Brocken::Lindsay::IR::Function->new( name => 'my_func', return_type => Brocken::Lindsay::IR::Type::i32(), params => [] );
    $module->add_function($func_ext);
    my $builder = Brocken::Lindsay::IR::Builder->new();
    $builder->position_at_end( $func_ext->append_block('entry') );
    $builder->build_ret( Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i32(), value => 42 ) );
    my $codegen       = $brocken->codegen;
    my $machine_bytes = $codegen->emit_function($func_ext);
    my $output_file   = $brocken->tmpdir . '/libtest_prog.dll';
    my $linker        = Brocken::Jenny::Linker::PE->new( type => 'shared' );
    $linker->set_exported_funcs( ['my_func'] );
    $linker->set_labels( { E_my_func => 0 } );
    $linker->write_shared_library( $output_file, $machine_bytes, $platform );
    ok -e $output_file, 'PE Shared library (DLL) created successfully';
SKIP: {
        use Config;
        skip 'Shared library loading test requires native execution support (no emulation mismatch)', 1
            unless $platform->is_windows && $platform->is_native && ( $platform->is_arm64 ? ( $Config{archname} !~ /x86_64|x64/i ) : 1 );
        require DynaLoader;
        require File::Spec;
        my $abs_path = File::Spec->rel2abs($output_file);
        my $libref   = DynaLoader::dl_load_file($abs_path);
        ok $libref, 'Loaded PE DLL natively via DynaLoader';
        if ($libref) {
            my $symref = DynaLoader::dl_find_symbol( $libref, 'my_func' );
            ok $symref, 'Successfully resolved exported symbol "my_func" natively via DynaLoader';
            DynaLoader::dl_unload_file($libref);
        }
    }
    unlink $output_file;
};
subtest 'x64 unwind tables are emitted from codegen frame descriptors' => sub {
    my $platform  = Brocken::Katsuro::Platform::parse('x86_64-pc-windows-gnu');
    my $linker    = Brocken::Jenny::Linker::PE->new();
    my $brocken   = Brocken->new;
    my $output    = $brocken->tmpdir . '/unwind_meta_test.exe';
    my $code_data = [
        {   name   => 'work',
            bytes  => pack( 'C*', 0x55, 0x48, 0x89, 0xE5, 0x48, 0x83, 0xEC, 0x20, 0x5D, 0xC3 ),
            unwind => {
                frame => {
                    frame_size => 32,
                    prolog_end => 8,
                    alloc_end  => 8,
                    saved_regs => [ { reg => 'rbp', cfa_offset => -16, at => 1 }, { reg => 'rbx', cfa_offset => -24, stack_offset => 0, at => 8 } ]
                }
            }
        }
    ];
    $linker->write_executable( $output, $code_data, $platform );
    my $info = _pe_unwind_info($output);
    ok $info, 'x64 PE with unwind metadata was written';
    is $info->{pdata_rva}, $info->{sections}{'.pdata'}{rva}, 'exception directory points at .pdata';
    is $info->{pdata_len}, 24,                               'one RUNTIME_FUNCTION for the entry stub and one for work';
    cmp_ok $info->{xdata_len}, '>', 0, '.xdata contains UNWIND_INFO records';
    my @entries = map { [ unpack 'V3', substr( $info->{raw}, $info->{pdata_ptr} + $_ * 12, 12 ) ] } 0 .. 1;
    is $entries[0][0],                  0x1000,         'entry stub is the first unwind range';
    is $entries[1][0],                  $entries[0][1], 'work function follows the entry stub range';
    is $entries[1][1] - $entries[1][0], 10,             'work RUNTIME_FUNCTION covers the emitted blob';
    my $entry_rec = substr( $info->{raw}, $info->{xdata_ptr} + ( $entries[0][2] - $info->{xdata_rva} ), 16 );
    my ( $version, $prolog, $codes, $frame_byte ) = unpack 'C4', $entry_rec;
    is $version & 0x07, 1,  'entry UNWIND_INFO version is 1';
    is $version & 0xE0, 0,  'no handler flags in phase-one metadata';
    is $prolog,         14, 'entry prolog includes both stack allocations';
    is $codes,          4,  'entry has one large and one small allocation code';
    is $frame_byte,     0,  'RSP-relative unwind codes';
    my $work_rec = substr( $info->{raw}, $info->{xdata_ptr} + ( $entries[1][2] - $info->{xdata_rva} ), 16 );
    ( $version, $prolog, $codes, $frame_byte ) = unpack 'C4', $work_rec;
    is $version & 0x07, 1, 'work UNWIND_INFO version is 1';
    is $prolog,         8, 'work prolog ends after the fixed allocation';
    is $codes,          4, 'work has push, save, and allocation codes';
    is $frame_byte,     0, 'work uses RSP-relative save offsets';
    my @work_codes = unpack 'C8', substr( $work_rec, 4, 8 );
    is \@work_codes, [ 8, 0x32, 8, 0x34, 0, 0, 1, 0x50 ], 'work unwind code encodes the 32-byte frame, rbx save, and rbp push';
    unlink $output;
};
subtest 'x64 PE native SEH metadata and kernel32 imports' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-pc-windows-gnu');
    my $brocken  = Brocken->new( platform => $platform );
    my $output   = $brocken->tmpdir . '/native_seh_test.exe';
    my $module   = $brocken->compile(<<'BROCKEN');
sub boom(i64 $n) :returns(i64) {
    throw $n;
    return 0;
}
sub f(i64 $n) :returns(i64) {
    my i64 $r = 0;
    try {
        try {
            $r = boom($n);
        }
        finally {
            $r = $r + 1;
        }
    }
    catch ($e) {
        $r = $r + 10;
    }
    return $r;
}
exit f(13);
BROCKEN
    my $bytes = $brocken->codegen->emit_functions( $module->functions );
    $brocken->linker->write_executable( $output, $bytes, $platform );
    my $info = _pe_unwind_info($output);
    ok $info, 'PE executable with native SEH metadata was written';
    cmp_ok $info->{pdata_len}, '>=', 24, 'at least two RUNTIME_FUNCTION entries';
    my @records;

    for my $i ( 0 .. $info->{pdata_len} / 12 - 1 ) {
        my ( $rva, $end, $record_rva ) = unpack 'V3', substr( $info->{raw}, $info->{pdata_ptr} + $i * 12, 12 );
        my $record = _pe_unwind_record( $info, $record_rva );
        next unless $record && $record->{flags} == 0x03;
        push @records, { rva => $rva, end => $end, %$record };
    }
    cmp_ok scalar(@records), '>=', 2, 'entry stub and protected function carry EHANDLER|UHANDLER flags';
    is scalar( grep { $_->{handler_rva} && $_->{handler_rva} >= 0x1000 } @records ), scalar(@records),
        'every flagged record names the in-image language handler';
    my ($scope) = grep { $_->{magic} == 0x424B5348 } @records;    # "BKSH"
    ok $scope, 'a protected function points at BKSH language-handler data';
    if ($scope) {
        my $raw   = $info->{raw};
        my $count = unpack 'V', substr( $raw, $scope->{data_ptr} + 4, 4 );
        cmp_ok $count, '>=', 2, 'nested finally/catch produce more than one action site';
        my %actions;
        for my $i ( 0 .. $count - 1 ) {
            my @site = unpack 'V8', substr( $raw, $scope->{data_ptr} + 8 + $i * 32, 32 );
            my ( $start, $end, $landing, $action, $frame_size, $cs_base, $cs_shift, $cs_mask ) = @site;
            cmp_ok $start,   '>=', 0x1000, 'site start is an image RVA';
            cmp_ok $end,     '>',  $start, 'site range is non-empty';
            cmp_ok $landing, '>=', 0x1000, 'landing pad is an image RVA';
            ok( ( $action & 3 ) != 0, 'site has a catch or cleanup action' );
            cmp_ok $frame_size, '>', 0, 'site records the frame size for landing-context restore';
            $actions{ $action & 3 }++;
        }
        ok $actions{1}, 'at least one catch action site';
        ok $actions{2}, 'at least one cleanup action site';
    }
    my ($top) = grep { $_->{magic} == 0x424B5452 } @records;    # "BKTR"
    ok $top, 'the entry stub carries the BKTR last-resort record';
    if ($top) {
        my ( $magic, $landing, $entry_frame ) = unpack 'V3', substr( $info->{raw}, $top->{data_ptr}, 12 );
        is $magic, 0x424B5452, 'BKTR magic survives in .xdata';
        cmp_ok $landing,     '>=', 0x1000, 'BKTR landing is an image RVA';
        cmp_ok $entry_frame, '>',  0,      'BKTR records the entry frame size';
    }
    my $imports = _pe_imports($info);
    ok $imports->{'kernel32.dll'}, 'kernel32.dll is imported';
    if ( my $k32 = $imports->{'kernel32.dll'} ) {
        ok scalar( grep { $_ eq 'RaiseException' } @$k32 ), 'RaiseException comes from kernel32.dll';
        ok scalar( grep { $_ eq 'RtlUnwindEx' } @$k32 ),    'RtlUnwindEx comes from kernel32.dll';
    }
    if ( my $crt = $imports->{'msvcrt.dll'} ) {
        ok !( grep { $_ eq 'RaiseException' || $_ eq 'RtlUnwindEx' } @$crt ), 'dispatcher imports are not routed through msvcrt.dll';
    }
    else {
        pass 'no msvcrt.dll import table in this program';
    }
    unlink $output;
};
#
done_testing;
