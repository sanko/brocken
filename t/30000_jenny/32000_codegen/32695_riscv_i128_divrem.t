use v5.42;
use Test2::V0 '!subtest';
use blib;
use Brocken;
use Brocken::Katsuro;
use Brocken::Lindsay;
use Brocken::Jenny;
use Brocken::Jenny::Lowerer::RISCV64;
use Brocken::Katsuro::Platform;
use Math::BigInt;
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

my $riscv = Brocken::Katsuro::Platform::parse('riscv64-unknown-linux-gnu');
my $i128  = sub { Brocken::Lindsay::IR::Type::i128() };
my $const = sub { Brocken::Lindsay::IR::Constant->new( type => $i128->(), value => $_[0] ) };
my $two64  = Math::BigInt->new(2)->bpow(64);
my $two100 = Math::BigInt->new(2)->bpow(100);
my $two127 = Math::BigInt->new(2)->bpow(127);

sub build_function ( $op, $lhs, $rhs ) {
    my $func = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i128->() );
    my $b    = Brocken::Lindsay::IR::Builder->new();
    $b->position_at_end( $func->append_block('entry') );
    my $method = "build_$op";
    $b->build_ret( $b->$method( $const->($lhs), $const->($rhs), '%r' ) );
    return $func;
}

sub lower_insts ( $func ) {
    my $lowerer = Brocken::Jenny::Lowerer::RISCV64->new( platform => $riscv );
    return $lowerer->lower($func)->blocks->[0]->instructions->@*;
}

my @cases = (
    [ 'signed div, narrow',     'div',  42,                              2,                              21 ],
    [ 'signed div, neg divisor','div',  42,                              -2,                             235 ],
    [ 'signed rem, narrow',     'rem',  -42,                             5,                              254 ],
    [ 'signed div, wide',       'div',  $two100->copy->badd(6),          $two100->copy->badd(5),          1 ],
    [ 'signed rem, wide',       'rem',  $two100->copy->badd(6),          $two100->copy->badd(5),          1 ],
    [ 'signed rem, wide neg',   'rem',  $two100->copy->badd(6)->bneg,    $two100->copy->badd(5),          255 ],
    [ 'unsigned div, wide',     'udiv', $two127->copy->badd(6),          $two127->copy->badd(5),          1 ],
    [ 'unsigned rem, wide',     'urem', $two127->copy->badd(6),          $two127->copy->badd(5),          1 ],
);

{
    # -2^63 has magnitude 2^63: it fits an unsigned word but not a signed one, so the abs prologue's result must be
    # divided with divu rather than div.
    my $min_word = Math::BigInt->new(2)->bpow(63)->bneg;
    my @insts    = lower_insts( build_function( 'div', $min_word, 2 ) );
    ok( ( grep { ( $_->comment // '' ) =~ /^i128 div fast / } @insts ), 'signed -2^63: uses the fast path' );
    ok( ( grep { $_->opcode eq 'divu' && ( $_->comment // '' ) =~ /^i128 div fast / } @insts ), 'signed -2^63: fast divide is divu' );
    ok( !( grep { $_->opcode eq 'div' } @insts ), 'signed -2^63: no signed native divide' );
}

for my $case (@cases) {
    my ( $name, $op, $lhs, $rhs ) = @$case;
    my @insts = lower_insts( build_function( $op, $lhs, $rhs ) );
    my $fast  = grep { ( $_->comment // '' ) =~ /^i128 div fast / } @insts;
    my $loop  = grep {
               $_->opcode eq 'label' && ( $_->operands->[0]->value // '' ) =~ /_div_loop\z/
        } @insts;
    my $back  = grep { $_->opcode eq 'bne' && ( $_->comment // '' ) eq 'i128 div loop' } @insts;
    my $unrolled = grep {
        grep { defined $_->value && $_->value =~ /_b(?:127|126|64|0)\z/ } $_->operands->@*
    } @insts;
    my $mag  = ref($lhs) && $lhs->isa('Math::BigInt') ? $lhs->copy->babs : Math::BigInt->new($lhs)->babs;
    my $wide = $mag->bacmp($two64) >= 0;

    if ($wide) {
        ok( $loop,  "$name: uses one compact loop" );
        ok( $back,  "$name: loop has a back edge" );
        ok( !$fast, "$name: wide operands skip the 64-bit fast path" );
    }
    else {
        ok( $fast,  "$name: narrow operands use the 64-bit fast path" );
        ok( !$loop, "$name: fast path needs no loop" );
    }
    ok( !$unrolled, "$name: no unrolled per-bit temporaries" );
    cmp_ok( scalar(@insts), '<', 300, "$name: MIR stays compact (" . scalar(@insts) . " instructions)" );
}

done_testing;
