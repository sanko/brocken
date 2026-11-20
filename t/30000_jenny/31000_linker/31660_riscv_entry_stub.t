use v5.42;
use Test2::V0 '!subtest';
use blib;
use Brocken;
use Brocken::Katsuro::Platform;
use Brocken::Jenny::Linker::ELF64;
use Brocken::ICB;

# RV64 I-type: imm[11:0] | rs1[19:15] | funct3[14:12] | rd[11:7] | opcode[6:0]
sub decode_i ($word) {
    return {
        imm   => $word >> 20,
        rs1   => ( $word >> 15 ) & 0x1F,
        funct => ( $word >> 12 ) & 0x07,
        rd    => ( $word >> 7 ) & 0x1F,
        op    => $word & 0x7F,
    };
}

# RV64 S-type: imm[11:5] | rs2[24:20] | rs1[19:15] | funct3[14:12] | imm[4:0] | opcode[6:0]
sub decode_s ($word) {
    return {
        imm   => ( ( ( $word >> 25 ) & 0x7F ) << 5 ) | ( ( $word >> 7 ) & 0x1F ),
        rs2   => ( $word >> 20 ) & 0x1F,
        rs1   => ( $word >> 15 ) & 0x1F,
        funct => ( $word >> 12 ) & 0x07,
        op    => $word & 0x7F,
    };
}

my $platform = Brocken::Katsuro::Platform::parse('riscv64-unknown-linux-gnu');
my $linker   = Brocken::Jenny::Linker::ELF64->new();
my $stub     = $linker->_build_entry_stub( $platform, {}, 0x1000, 0x4000 );
my @word     = unpack 'V16', $stub;

is length($stub),                      64, 'the RISC-V entry stub is 16 words';
is $linker->entry_stub_len($platform), 64, 'entry_stub_len agrees';

# The process-state capture used to encode `ld s0,0(zero)`: the source register landed in rd and rs1 stayed x0, so the
# first thing every RISC-V executable did was fault at address 0 before reaching user code. `ld t0,0(s0)` is 0x00043283.
is sprintf( '0x%08x', $word[4] ), '0x00043283', 'argc load encodes ld t0, 0(s0)';
my $load = decode_i( $word[4] );
is $load->{op},    0x03, 'argc load: LOAD opcode';
is $load->{funct}, 0x03, 'argc load: LD (64-bit)';
is $load->{rd},    5,    'argc load: destination is t0';
is $load->{rs1},   8,    'argc load: base is s0 (the saved initial stack pointer)';
is $load->{imm},   0,    'argc load: zero displacement';

my $argv = decode_i( $word[5] );
is $argv->{op},    0x13, 'argv addi: OP-IMM opcode';
is $argv->{funct}, 0x00, 'argv addi: ADDI';
is $argv->{rd},    6,    'argv addi: destination is t1';
is $argv->{rs1},   8,    'argv addi: base is s0';
is $argv->{imm},   8,    'argv addi: argv starts just past argc';

my @stores = (
    [ 5, Brocken::ICB::PROCESS_ARGC(), 'argc' ],
    [ 6, Brocken::ICB::PROCESS_ARGV(), 'argv' ],
    [ 0, Brocken::ICB::PROCESS_ENVC(), 'envc' ],
    [ 0, Brocken::ICB::PROCESS_ENVP(), 'envp' ],
);
for my $i ( 0 .. $#stores ) {
    my ( $rs2, $offset, $name ) = @{ $stores[$i] };
    my $store = decode_s( $word[ 6 + $i ] );
    is $store->{op},    0x23,    "$name store: STORE opcode";
    is $store->{funct}, 0x03,    "$name store: SD (64-bit)";
    is $store->{rs1},   13,      "$name store: base is a3 (the ICB pointer)";
    is $store->{rs2},   $rs2,    "$name store: source register";
    is $store->{imm},   $offset, "$name store: ICB offset $offset";
}

done_testing;
