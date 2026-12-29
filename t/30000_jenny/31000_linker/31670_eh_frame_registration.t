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

sub _build ($triple) {
    my $source = <<'BROCKEN';
try {
    throw 7;
} catch ($e) {
    exit 3;
}
exit 9;
BROCKEN
    my $platform = Brocken::Katsuro::Platform::parse($triple);
    my $brocken  = Brocken->new( platform => $platform );
    my $module   = $brocken->compile($source);
    my $funcs    = $brocken->codegen->emit_functions( $module->functions );
    my $linker   = Brocken::Jenny::Linker::ELF64->new;
    my $output   = $brocken->tmpdir . '/eh_register_' . ( $triple =~ /haiku/ ? 'haiku' : $triple =~ /netbsd/ ? 'netbsd' : 'linux' );
    $linker->write_executable( $output, $funcs, $platform );
    my $raw = _raw_file($output);
    return ( $linker, $raw, $platform );
}

subtest 'NetBSD registers .eh_frame from the entry stub' => sub {
    my ( $linker, $raw, $platform ) = _build('x86_64-unknown-netbsd');
    my $text = $linker->layout->get('.text');
    my $eh   = $linker->layout->get('.eh_frame');
    my $stub = substr( $raw, $text->{off}, $linker->entry_stub_len($platform) );
    my $at   = index( $stub, pack( 'C5', 0x49, 0x89, 0xFC, 0x48, 0x8D ) );
    ok $at >= 0, 'the stub preserves rdi and loads .eh_frame';

    if ( $at >= 0 ) {
        my $lea_disp = unpack 'l<', substr( $stub, $at + 6, 4 );
        is $text->{rva} + $at + 10 + $lea_disp, $eh->{rva}, 'the lea target is .eh_frame';
        my $call_disp = unpack 'l<', substr( $stub, $at + 12, 4 );
        is $text->{rva} + $at + 16 + $call_disp, $linker->import_rva('__register_frame'),
            'the indirect call targets the __register_frame GOT slot';
    }
    is length($stub), $linker->entry_stub_len($platform), 'the real stub matches the fixed entry_stub_len';
    is substr( $raw, $eh->{off} + $eh->{size} - 4, 4 ), "\0\0\0\0", '.eh_frame ends with a zero-length terminator';
    ok index( $raw, "__register_frame\0" ) >= 0, '__register_frame is imported';
    ok index( $raw, "libgcc_s.so.1\0" ) >= 0, 'libgcc_s is linked for the unwinder';
};

subtest 'Haiku registers .eh_frame from the entry stub' => sub {
    my ( $linker, $raw, $platform ) = _build('x86_64-pc-haiku-elf');
    my $text = $linker->layout->get('.text');
    my $eh   = $linker->layout->get('.eh_frame');
    my $stub = substr( $raw, $text->{off}, $linker->entry_stub_len($platform) );
    my $at   = index( $stub, pack( 'C5', 0x49, 0x89, 0xFC, 0x48, 0x8D ) );
    ok $at >= 0, 'the stub preserves rdi and loads .eh_frame';
    is length($stub), $linker->entry_stub_len($platform), 'the real stub matches the fixed entry_stub_len';
    is substr( $raw, $eh->{off} + $eh->{size} - 4, 4 ), "\0\0\0\0", '.eh_frame ends with a zero-length terminator';
    ok index( $raw, "__register_frame\0" ) >= 0, '__register_frame is imported';
};

subtest 'other ELF targets leave the entry stub alone' => sub {
    my ( $linker, $raw, $platform ) = _build('x86_64-pc-linux-gnu');
    my $text = $linker->layout->get('.text');
    my $stub = substr( $raw, $text->{off}, $linker->entry_stub_len($platform) );
    is index( $stub, pack( 'C5', 0x49, 0x89, 0xFC, 0x48, 0x8D ) ), -1, 'no registration block on Linux';
    is index( $raw, "__register_frame\0" ),                        -1, 'no __register_frame import on Linux';
};

done_testing;
