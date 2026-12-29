use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken::Katsuro::Platform;
use Brocken::Lindsay::IR;
use Brocken::Lindsay::IR::Builder;
use Brocken::Jenny::Lowerer::X86_64;
use Brocken::Jenny::Lowerer::ARM64;
use Brocken::Jenny::Lowerer::RISCV64;
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

sub mir_instructions ($mf) {
    return map { $_->instructions->@* } $mf->blocks->@*;
}

sub mir_comments ($mf) {
    return map { $_->comment // '' } mir_instructions($mf);
}

sub shared_alloc_call ($mf) {
    my @calls = grep {
        $_->opcode eq 'call_func'             &&
            $_->operands->@*                  &&
            $_->operands->[0]->kind eq 'func' &&
            $_->operands->[0]->value eq 'Brocken::Runtime::bump_alloc'
    } mir_instructions($mf);
    return @calls == 1 ? $calls[0] : undef;
}

sub argument_movs ( $mf, $platform, $size ) {
    my @regs  = $platform->abi->argument_locations( [ 'int', 'int' ] )->@*;
    my @insts = mir_instructions($mf);
    my @heap  = grep {
        $_->opcode eq 'mov'                       &&
            scalar( $_->operands->@* ) == 2       &&
            $_->operands->[0]->kind eq 'phys_reg' &&
            $_->operands->[0]->value eq $regs[0]  &&
            $_->operands->[1]->kind eq 'virt_reg' &&
            $_->operands->[1]->value eq '%__heap_base'
    } @insts;
    my @sizes = grep {
        $_->opcode eq 'mov'                       &&
            scalar( $_->operands->@* ) == 2       &&
            $_->operands->[0]->kind eq 'phys_reg' &&
            $_->operands->[0]->value eq $regs[1]  &&
            $_->operands->[1]->kind eq 'imm'      &&
            $_->operands->[1]->value == $size
    } @insts;
    return ( scalar(@heap) == 1, scalar(@sizes) == 1 );
}

sub lower_create ( $case, $handle ) {
    my ( $label, $triple, $class ) = @$case;
    my ( $name, $size, $build )    = @$handle;
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $i64  = Brocken::Lindsay::IR::Type::i64();
    my $func = Brocken::Lindsay::IR::Function->new( name => 'probe', return_type => $i64 );
    $b->position_at_end( $func->append_block('entry') );
    $build->( $b, $i64 );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );
    my $platform = Brocken::Katsuro::Platform::parse($triple);
    my $lowerer  = $class->new( platform => $platform );
    my ($mf)     = $lowerer->lower($func);
    return ( $mf, $platform );
}
my @platforms = (
    [ x86_64_linux   => 'x86_64-unknown-linux-gnu',  'Brocken::Jenny::Lowerer::X86_64' ],
    [ x86_64_windows => 'x86_64-pc-windows-msvc',    'Brocken::Jenny::Lowerer::X86_64' ],
    [ x86_64_macos   => 'x86_64-apple-darwin',       'Brocken::Jenny::Lowerer::X86_64' ],
    [ aarch64_linux  => 'aarch64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::ARM64' ],
    [ aarch64_macos  => 'aarch64-apple-darwin',      'Brocken::Jenny::Lowerer::ARM64' ],
    [ riscv64_linux  => 'riscv64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::RISCV64' ]
);
my @handles = (
    [ condvar => 64 => sub { my ( $b, $i64 ) = @_; $b->build_condvar_create( '%cv', 1, 1 ) } ],
    [ rwlock  => 64 => sub { my ( $b, $i64 ) = @_; $b->build_rwlock_create( '%rw', 1, 1 ) } ],
    [   barrier => 128 => sub {
            my ( $b, $i64 ) = @_;
            my $count = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 3 );
            $b->build_barrier_create( $count, '%bar', 1, 1 );
        }
    ],
    [ once => 144 => sub { my ( $b, $i64 ) = @_; $b->build_once_create( '%o', 1, 1 ) } ],
    [   semaphore => 144 => sub {
            my ( $b, $i64 ) = @_;
            my $one = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 );
            $b->build_semaphore_create( $one, '%s', 1, 1 );
        }
    ]
);
for my $case (@platforms) {
    my ( $label, $triple, $class ) = @$case;
    for my $handle (@handles) {
        my ( $name, $size, $build ) = @$handle;
        subtest "$label $name create uses the shared arena" => sub {
            my ( $mf, $platform ) = lower_create( $case, $handle );
            my @comments = mir_comments($mf);
            my $call     = shared_alloc_call($mf);
            ok( defined $call, "$name create calls Brocken::Runtime::bump_alloc exactly once" ) or return;
            like( $call->comment, qr/^\Q$name\E_create: bump_alloc\z/, "$name create tags the bump_alloc call" );
            my $expected = $name eq 'barrier' && $platform->is_macos ? 256 : $size;
            my ( $heap_ok, $size_ok ) = argument_movs( $mf, $platform, $expected );
            ok( $heap_ok,                                                 "$name create passes hidden %__heap_base as bump_alloc arg0" );
            ok( $size_ok,                                                 "$name create passes $expected bytes as bump_alloc arg1" );
            ok( grep( {/\A\Q$name\E_create: shared arena\z/} @comments ), "$name create captures the shared-arena pointer" );
            ok( !grep( {/\A\Q$name\E_create: malloc\z/} @comments ),      "$name create does not use malloc storage" );
        };
    }
}
subtest 'shared-arena sync allocation adds no runtime ABI surface' => sub {
    require Brocken::Jenny::Codegen;
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( {/bump_alloc|sync.*alloc|condvar|rwlock|barrier|once|semaphore/} @$exports ), 'no shared-arena allocation helper is exported' );
};
done_testing;
