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
    my $pe       = unpack 'V', substr( $raw, 0x3C, 4 );
    my $nsect    = unpack 'v', substr( $raw, $pe + 6,  2 );
    my $size_opt = unpack 'v', substr( $raw, $pe + 20, 2 );
    my $opt      = $pe + 24;
    my $dirs     = $opt + 112;                      # PE32+ data directories
    my %sections;
    for my $i ( 0 .. $nsect - 1 ) {
        my $off  = $opt + $size_opt + $i * 40;
        my $name = substr( $raw, $off, 8 );
        $name =~ s/\0.*//;
        $sections{$name} = {
            size => unpack( 'V', substr( $raw, $off + 8,  4 ) ),
            rva  => unpack( 'V', substr( $raw, $off + 12, 4 ) ),
            raw  => unpack( 'V', substr( $raw, $off + 16, 4 ) ),
            ptr  => unpack( 'V', substr( $raw, $off + 20, 4 ) ),
        };
    }
    return {
        sections  => \%sections,
        pdata_rva => unpack( 'V', substr( $raw, $dirs + 24, 4 ) ),
        pdata_len => unpack( 'V', substr( $raw, $dirs + 28, 4 ) ),
        pdata_ptr => $sections{'.pdata'}{ptr},
        xdata_ptr => $sections{'.xdata'}{ptr},
        xdata_rva => $sections{'.xdata'}{rva},
        xdata_len => $sections{'.xdata'}{size},
        raw       => $raw,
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
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-pc-windows-gnu');
    my $linker   = Brocken::Jenny::Linker::PE->new();
    my $brocken  = Brocken->new;
    my $output   = $brocken->tmpdir . '/unwind_meta_test.exe';

    my $code_data = [
        {
        name   => 'work',
        bytes  => pack( 'C*', 0x55, 0x48, 0x89, 0xE5, 0x48, 0x83, 0xEC, 0x20, 0x5D, 0xC3 ),
        unwind => {
            frame => {
                frame_size => 32,
                prolog_end => 8,
                alloc_end  => 8,
                saved_regs => [
                    { reg => 'rbp', cfa_offset => -16, at => 1 },
                    { reg => 'rbx', cfa_offset => -24, stack_offset => 0, at => 8 },
                ],
            },
        },
        },
    ];
    $linker->write_executable( $output, $code_data, $platform );
    my $info = _pe_unwind_info($output);
    ok $info, 'x64 PE with unwind metadata was written';

    is $info->{pdata_rva}, $info->{sections}{'.pdata'}{rva}, 'exception directory points at .pdata';
    is $info->{pdata_len}, 24, 'one RUNTIME_FUNCTION for the entry stub and one for work';
    cmp_ok $info->{xdata_len}, '>', 0, '.xdata contains UNWIND_INFO records';

    my @entries = map { [ unpack 'V3', substr( $info->{raw}, $info->{pdata_ptr} + $_ * 12, 12 ) ] } 0 .. 1;
    is $entries[0][0], 0x1000, 'entry stub is the first unwind range';
    is $entries[1][0], $entries[0][1], 'work function follows the entry stub range';
    is $entries[1][1] - $entries[1][0], 10, 'work RUNTIME_FUNCTION covers the emitted blob';

    my $entry_rec = substr( $info->{raw}, $info->{xdata_ptr} + ( $entries[0][2] - $info->{xdata_rva} ), 16 );
    my ( $version, $prolog, $codes, $frame_byte ) = unpack 'C4', $entry_rec;
    is $version & 0x07, 1, 'entry UNWIND_INFO version is 1';
    is $version & 0xE0, 0, 'no handler flags in phase-one metadata';
    is $prolog, 14, 'entry prolog includes both stack allocations';
    is $codes,  4,  'entry has one large and one small allocation code';
    is $frame_byte, 0, 'RSP-relative unwind codes';

    my $work_rec = substr( $info->{raw}, $info->{xdata_ptr} + ( $entries[1][2] - $info->{xdata_rva} ), 16 );
    ( $version, $prolog, $codes, $frame_byte ) = unpack 'C4', $work_rec;
    is $version & 0x07, 1, 'work UNWIND_INFO version is 1';
    is $prolog, 8, 'work prolog ends after the fixed allocation';
    is $codes,  4, 'work has push, save, and allocation codes';
    is $frame_byte, 0, 'work uses RSP-relative save offsets';

    my @work_codes = unpack 'C8', substr( $work_rec, 4, 8 );
    is \@work_codes, [ 8, 0x32, 8, 0x34, 0, 0, 1, 0x50 ], 'work unwind code encodes the 32-byte frame, rbx save, and rbp push';

    unlink $output;
};
#
done_testing;
