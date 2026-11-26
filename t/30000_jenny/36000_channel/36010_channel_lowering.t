use v5.42;
use Test2::V0;
use blib;
use Brocken::Katsuro;
use Brocken::Lindsay::IR;
use Brocken::Lindsay::IR::Builder;
use Brocken::Jenny::Lowerer::X86_64;
use Brocken::Jenny::Lowerer::ARM64;
use Brocken::Jenny::Lowerer::RISCV64;
use Brocken::Jenny::Lowerer::Wasm;
no warnings qw[experimental::class];
use feature qw[class];
my $i64  = Brocken::Lindsay::IR::Type::i64();
my $ptr  = Brocken::Lindsay::IR::Type::ptr();
my $void = Brocken::Lindsay::IR::Type::void();

# Helper: build a function with all seven channel ops, lower it, and collect the runtime callees.
sub build_and_lower {
    my ( $lowerer, $platform_str ) = @_;
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i64 );
    $b->position_at_end( $main->append_block('entry') );
    my $ch = $b->build_chan_create( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 16 ), '%ch' );
    my $shared = $b->build_chan_create_shared( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 4 ), '%shared' );
    $b->build_chan_send( $ch, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 42 ) );
    $b->build_chan_recv( $ch, '%rv' );
    $b->build_chan_close($ch);
    $b->build_chan_close($shared);
    $b->build_chan_try_send( $ch, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 99 ), '%ts' );
    $b->build_chan_try_recv( $ch, '%tr' );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );
    my $l;

    if ( $lowerer eq 'Brocken::Jenny::Lowerer::Wasm' ) {
        $l = $lowerer->new();
    }
    else {
        my $plat = Brocken::Katsuro::Platform::parse($platform_str);
        $l = $lowerer->new( platform => $plat );
    }
    my $mf = $l->lower($main);
    my @calls;
    for my $mbb ( $mf->blocks->@* ) {
        for my $inst ( $mbb->instructions->@* ) {
            push @calls, $inst->operands->[0]->value
                if $inst->opcode eq 'call_func'
                && $inst->operands->[0]
                && $inst->operands->[0]->kind eq 'func';
        }
    }
    return \@calls;
}

my @expected = map { "Brocken::Runtime::$_" } qw[
    chan_create chan_create_shared chan_send chan_recv chan_close chan_try_send chan_try_recv
];

for my $case (
    [ X86_64 => 'Brocken::Jenny::Lowerer::X86_64', 'x86_64-unknown-linux-gnu' ],
    [ ARM64  => 'Brocken::Jenny::Lowerer::ARM64',  'aarch64-unknown-linux-gnu' ],
    [ RISCV64 => 'Brocken::Jenny::Lowerer::RISCV64', 'riscv64-unknown-linux-gnu' ],
    [ Wasm   => 'Brocken::Jenny::Lowerer::Wasm',   'wasm32-unknown-unknown' ],
    ) {
    my ( $label, $lowerer, $platform ) = @$case;
    my $calls = build_and_lower( $lowerer, $platform );
    for my $fn (@expected) {
        ok( grep( $_ eq $fn, @$calls ), "$label: lowers to $fn" );
    }
}
done_testing;
