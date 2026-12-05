use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Katsuro::Platform;
use Brocken::Lindsay;
use Brocken::Jenny::Lowerer::ARM64;
use Brocken::Jenny::Codegen::ARM64;
use Brocken::Jenny::Codegen::ARM64::Encodings qw[FMOV_F2GP_64];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

# Windows' ARM64 ABI does not use the SIMD/floating-point registers for a call to a variadic function: every
# argument, named or variable, is allocated as though to a stack whose first 64 bytes are loaded into x0-x7.
# Brocken's only variadic callee is the C `sprintf` that `_stringify` builds for a float, so a float that was
# placed in v2 (the AAPCS64 behaviour) reached the callee with x2 holding something unrelated.  `va_arg` reads
# the integer home area, so `say(1.0 / 3.0)` printed `0.0` on Windows on ARM while printing `0.3` elsewhere.
#
# The caller now passes such a float as its raw bit pattern in the general register file: a literal is built
# there with `mov`, and a computed value is moved across from its FP register with `fmov_f2gp`.  These
# assertions pin both paths and the encoding.  They are platform-independent once the Windows ARM64 platform
# object is in hand, so they run on every host.

my $i64 = Brocken::Lindsay::IR::Type::i64();
my $i32 = Brocken::Lindsay::IR::Type::i32();
my $ptr = Brocken::Lindsay::IR::Type::ptr();
my $f64 = Brocken::Lindsay::IR::Type::f64();

sub build_main {
    my ($computed) = @_;
    my $b  = Brocken::Lindsay::IR::Builder->new();
    my $p0 = Brocken::Lindsay::IR::Value->new( type => $ptr, name => 'buf' );
    my $p1 = Brocken::Lindsay::IR::Value->new( type => $ptr, name => 'fmt' );
    my $callee = Brocken::Lindsay::IR::Function->new(
        name        => 'sprintf',
        return_type => $i32,
        variadic    => 1,
        params      => [ $p0, $p1 ]
    );
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i64, params => [] );
    $b->position_at_end( $main->append_block('entry') );
    my $arg;
    if ($computed) {
        my $one = Brocken::Lindsay::IR::Constant->new( type => $f64, value => 1.0 );
        my $two = Brocken::Lindsay::IR::Constant->new( type => $f64, value => 2.0 );
        $arg = $b->build_binop( 'fadd', $one, $two, undef, 0, 0 );
    }
    else {
        $arg = Brocken::Lindsay::IR::Constant->new( type => $f64, value => 0.5 );
    }
    my $buf = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
    my $fmt = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
    $b->build_call( $callee, [ $buf, $fmt, $arg ], '%r' );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );
    return $main;
}

sub lower_main {
    my ( $triple, $computed ) = @_;
    my $platform = Brocken::Katsuro::Platform::parse($triple);
    my $lowerer  = Brocken::Jenny::Lowerer::ARM64->new( platform => $platform );
    return $lowerer->lower( build_main($computed) );
}

# The instruction that sets up argument $idx, identified by the lowerer's `arg N` marker.
sub arg_inst {
    my ( $mf, $idx ) = @_;
    for my $bb ( $mf->blocks->@* ) {
        for my $inst ( $bb->instructions->@* ) {
            my $comment = $inst->comment // '';
            return $inst if $comment =~ /^arg \Q$idx\E\b/;
        }
    }
    return undef;
}

subtest 'a Windows ARM64 variadic float literal is built in the integer register' => sub {
    my $mf   = lower_main( 'aarch64-pc-windows-gnu', 0 );
    my $inst = arg_inst( $mf, 2 );
    ok $inst, 'argument 2 has a setup instruction';
    is $inst->opcode, 'mov', 'the literal bit pattern is loaded with mov';
    my ( $dst, $src ) = $inst->operands->@*;
    is $dst->kind,  'phys_reg', 'the destination is a physical register';
    is $dst->value, 'x2',       'the third argument goes in x2, not v2';
    is $src->kind,  'imm',      'the source is the literal bit pattern';
    is $src->value, unpack( 'Q', pack( 'd', 0.5 ) ), 'the bits are the f64 representation of 0.5';
};

subtest 'a Windows ARM64 variadic computed float is moved to the integer register' => sub {
    my $mf   = lower_main( 'aarch64-pc-windows-gnu', 1 );
    my $inst = arg_inst( $mf, 2 );
    ok $inst, 'argument 2 has a setup instruction';
    is $inst->opcode, 'fmov_f2gp', 'the computed value is copied from FP to GP registers';
    my ( $dst, $src ) = $inst->operands->@*;
    is $dst->value, 'x2', 'the third argument goes in x2, not v2';
    is $src->kind,  'virt_reg', 'the source is the value computed in an FP register';
    ok $src->type && $src->type->kind eq 'float', 'the source keeps its float type for the move width';
};

subtest 'an AAPCS64 target still passes a variadic float in v0' => sub {
    my $mf   = lower_main( 'aarch64-unknown-linux-gnu', 1 );
    my $inst = arg_inst( $mf, 2 );
    ok $inst, 'argument 2 has a setup instruction';
    is $inst->opcode, 'fmov', 'the value is copied straight between FP registers';
    my ( $dst, $src ) = $inst->operands->@*;
    is $dst->value, 'v0', 'the third argument goes in v0, as AAPCS64 requires';
};

subtest 'the fp-to-gp move encodes as FMOV Xd, Dn' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('aarch64-pc-windows-gnu');
    my $codegen  = Brocken::Jenny::Codegen::ARM64->new( platform => $platform );
    my $funcs    = $codegen->emit_functions( [ build_main(1) ] );
    my ($main)   = grep { $_->{name} eq 'main' } $funcs->@*;
    ok $main, 'main was emitted';

    my $sig = 0xFFFFFC00;    # only the register fields vary
    my @hits;
    for ( my $off = 0; $off + 4 <= length $main->{bytes}; $off += 4 ) {
        my $w = unpack( 'V', substr( $main->{bytes}, $off, 4 ) );
        push @hits, $w if ( $w & $sig ) == ( FMOV_F2GP_64 & $sig );
    }
    ok scalar(@hits), 'the emitted code contains an FMOV Xd, Dn';
    is +( $hits[0] & 0x1F ), 2, 'the move writes x2';
};

done_testing;
