use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[run_status];
use Brocken::Lindsay;
use Brocken::Jenny::Linker::ELF64;
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

# ELF executable
{
    my $brocken   = Brocken->new();
    my $platform  = $brocken->platform;
    my $module    = Brocken::Lindsay::IR::Module->new( name => 'standalone_elf' );
    my $func_main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => Brocken::Lindsay::IR::Type::i32(), params => [] );
    $module->add_function($func_main);
    my $builder = Brocken::Lindsay::IR::Builder->new();
    $builder->position_at_end( $func_main->append_block('entry') );
    $builder->build_ret( Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i32(), value => 42 ) );
    my $codegen       = $brocken->codegen;
    my $machine_bytes = $codegen->emit_function($func_main);
    my $output_file   = $brocken->tmpdir . '/test_prog';
    my $linker        = Brocken::Jenny::Linker::ELF64->new();
    $linker->write_executable( $output_file, $machine_bytes, $platform );
    ok -e $output_file, 'ELF executable created successfully';
SKIP: {
        skip 'ELF binary execution test requires Linux/BSD/Haiku' unless $platform->is_linux || $platform->is_bsd || $platform->is_haiku;
        ok -x $output_file, 'Binary is executable';
        run_status($output_file, expected_exit => 42);
        my $exit_code = $? >> 8;
        is $exit_code, 42, 'ELF binary executed natively and returned the correct exit code!';
    }
    unlink $output_file;
}

# ELF shared library
{
    my $brocken  = Brocken->new();
    my $platform = $brocken->platform;
    my $module   = Brocken::Lindsay::IR::Module->new( name => 'shared_elf' );
    my $func_ext = Brocken::Lindsay::IR::Function->new( name => 'my_func', return_type => Brocken::Lindsay::IR::Type::i32(), params => [] );
    $module->add_function($func_ext);
    my $builder = Brocken::Lindsay::IR::Builder->new();
    $builder->position_at_end( $func_ext->append_block('entry') );
    $builder->build_ret( Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i32(), value => 42 ) );
    my $codegen       = $brocken->codegen;
    my $machine_bytes = $codegen->emit_function($func_ext);
    my $output_file   = $brocken->tmpdir . '/libtest_prog.so';
    my $linker        = Brocken::Jenny::Linker::ELF64->new( type => 'shared' );
    $linker->set_exported_funcs( ['my_func'] );
    $linker->set_labels( { E_my_func => 0 } );
    $linker->write_executable( $output_file, $machine_bytes, $platform, 1 );
    ok -e $output_file, 'ELF Shared library created successfully';
SKIP: {
        skip 'Shared library loading test requires Linux/BSD/Haiku native host', 1
            unless ( $platform->is_linux || $platform->is_bsd || $platform->is_haiku ) && $platform->is_native;
        require DynaLoader;
        require File::Spec;
        my $abs_path = File::Spec->rel2abs($output_file);
        my $libref   = DynaLoader::dl_load_file($abs_path);
        ok $libref, 'Loaded ELF shared library natively via DynaLoader';
        if ($libref) {
            my $symref = DynaLoader::dl_find_symbol( $libref, 'my_func' );
            ok $symref, 'Successfully resolved exported symbol "my_func"';
            DynaLoader::dl_unload_file($libref);
        }
    }
    unlink $output_file;
};
subtest 'Affix library tags choose the DT_NEEDED entry' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $blob     = "\xE8" . ( "\0" x 4 ) . "\xC3";
    my @funcs
        = ( { name => '_BROCKEN_ENTRY', bytes => $blob, fixups => [ { type => 'call_rel32', target => 'pow', offset => 1, library => 'libm' } ] } );
    my $brocken     = Brocken->new();
    my $output_file = $brocken->tmpdir . '/affix_libm_test';
    my $linker      = Brocken::Jenny::Linker::ELF64->new();
    $linker->write_executable( $output_file, \@funcs, $platform );
    open my $fh, '<:raw', $output_file or die "open $output_file: $!";
    my $bin = do { local $/; <$fh> };
    close $fh;
    like( $bin, qr/libm\.so\.6\0/, 'libm binding adds the platform libm to DT_NEEDED' );
    unlink $output_file;
    my $bad = $brocken->tmpdir . '/affix_dylib_test';
    eval {
        $linker->write_executable(
            $bad,
            [   {   name   => '_BROCKEN_ENTRY',
                    bytes  => $blob,
                    fixups => [ { type => 'call_rel32', target => 'pow', offset => 1, library => 'libX.dylib' } ]
                }
            ],
            $platform
        );
    };
    like( $@, qr/unsupported foreign library/, 'arbitrary dylibs are rejected on ELF' );
    unlink $bad;
};
#
done_testing;
