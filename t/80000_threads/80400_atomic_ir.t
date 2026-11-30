use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;
use Brocken::Katsuro::Platform;
use Brocken::Lindsay::IR;
use Brocken::Lindsay::IR::Builder;
use Brocken::Jenny::Lowerer::Wasm;
use Brocken::Jenny::Lowerer::X86_64;
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];
my $i64           = Brocken::Lindsay::IR::Type::i64();
my $ptr           = Brocken::Lindsay::IR::Type::ptr();
my $ATOMIC_SOURCE = <<'BROCKEN';
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my shared $cell = Brocken::Runtime::ffi_malloc(16);
Brocken::atomic_store_i64($cell, 3, 'release');
my i64 $loaded = Brocken::atomic_load_i64($cell, 'acquire');
my i64 $exchanged = Brocken::atomic_exchange_i64($cell, 5, 'acq_rel');
my i64 $cas = Brocken::atomic_cmpxchg_i64($cell, 5, 7, 'seq_cst');
my i64 $added = Brocken::atomic_fetch_add_i64($cell, 1, 'relaxed');
Brocken::atomic_fence('seq_cst');
exit( $loaded + $exchanged + $cas + $added == 20 ? 0 : 1 );
BROCKEN

sub mir_comments ($mf) {
    return map { $_->comment // '' } map { $_->instructions->@* } $mf->blocks->@*;
}

sub wasm_lower_error ($build) {
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $func = Brocken::Lindsay::IR::Function->new( name => 'probe', return_type => $i64 );
    $b->position_at_end( $func->append_block('entry') );
    $build->( $b, $func );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );
    return eval { Brocken::Jenny::Lowerer::Wasm->new->lower($func); 1 } ? '' : $@;
}
subtest 'IR builders produce six distinct atomic instruction classes' => sub {
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i64 );
    $b->position_at_end( $main->append_block('entry') );
    my $state = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
    my $cell  = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 16 );
    my $one   = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 );
    my $load  = $b->build_atomic_load_i64( $state, $cell, 'acquire', '%load', 1, 1 );
    my $store = $b->build_atomic_store_i64( $state, $cell, $one, 'release', 2, 2 );
    my $xchg  = $b->build_atomic_exchange_i64( $state, $cell, $one, 'acq_rel', '%xchg', 3, 3 );
    my $cas   = $b->build_atomic_cmpxchg_i64( $state, $cell, $one, $one, 'seq_cst', '%cas', 4, 4 );
    my $add   = $b->build_atomic_fetch_add_i64( $state, $cell, $one, 'relaxed', '%add', 5, 5 );
    my $fence = $b->build_atomic_fence( $state, 'seq_cst', 6, 6 );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

    for my $inst ( $load, $store, $xchg, $cas, $add, $fence ) {
        ok( $inst->isa('Brocken::Lindsay::IR::Instruction::AtomicOp'), $inst->opcode . ' derives from AtomicOp' );
    }
    ok( $load->isa('Brocken::Lindsay::IR::Instruction::AtomicLoadI64'),     'load has its own IR class' );
    ok( $store->isa('Brocken::Lindsay::IR::Instruction::AtomicStoreI64'),   'store has its own IR class' );
    ok( $xchg->isa('Brocken::Lindsay::IR::Instruction::AtomicExchangeI64'), 'exchange has its own IR class' );
    ok( $cas->isa('Brocken::Lindsay::IR::Instruction::AtomicCmpxchgI64'),   'cmpxchg has its own IR class' );
    ok( $add->isa('Brocken::Lindsay::IR::Instruction::AtomicFetchAddI64'),  'fetch_add has its own IR class' );
    ok( $fence->isa('Brocken::Lindsay::IR::Instruction::AtomicFence'),      'fence has its own IR class' );
    is( $load->order,  'acquire', 'load order is stored on the IR' );
    is( $store->order, 'release', 'store order is stored on the IR' );
    is( $fence->order, 'seq_cst', 'fence order is stored on the IR' );
    like( $load->render,  qr/%load = atomic_load_i64 acquire, ptr /, 'load renders its order and state operand' );
    like( $store->render, qr/atomic_store_i64 release, ptr /,        'store renders its order and state operand' );
    like( $xchg->render,  qr/%xchg = atomic_exchange_i64 acq_rel/,   'exchange renders its order' );
    like( $cas->render,   qr/%cas = atomic_cmpxchg_i64 seq_cst/,     'cmpxchg renders its order' );
    like( $add->render,   qr/%add = atomic_fetch_add_i64 relaxed/,   'fetch_add renders its order' );
    like( $fence->render, qr/atomic_fence seq_cst/,                  'fence renders its order' );
};
subtest 'Wasm IR lowering rejects all six atomic ops before the isolate stubs' => sub {
    my $zero  = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
    my $one   = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 );
    my @cases = (
        [   'atomic_load_i64',
            sub { my ($b) = @_; $b->build_atomic_load_i64( $zero, $zero, 'acquire', '%v', 3, 7 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 3, col 7, %v/
        ],
        [   'atomic_store_i64',
            sub { my ($b) = @_; $b->build_atomic_store_i64( $zero, $zero, $one, 'release', 4, 2 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 4, col 2/
        ],
        [   'atomic_exchange_i64',
            sub { my ($b) = @_; $b->build_atomic_exchange_i64( $zero, $zero, $one, 'acq_rel', '%v', 5, 4 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 5, col 4, %v/
        ],
        [   'atomic_cmpxchg_i64',
            sub { my ($b) = @_; $b->build_atomic_cmpxchg_i64( $zero, $zero, $one, $one, 'seq_cst', '%v', 6, 5 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 6, col 5, %v/
        ],
        [   'atomic_fetch_add_i64',
            sub { my ($b) = @_; $b->build_atomic_fetch_add_i64( $zero, $zero, $one, 'relaxed', '%v', 7, 6 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 7, col 6, %v/
        ],
        [   'atomic_fence',
            sub { my ($b) = @_; $b->build_atomic_fence( $zero, 'seq_cst', 8, 1 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 8, col 1/
        ]
    );
    for my $case (@cases) {
        my ( $label, $build, $pattern ) = @$case;
        my $err = wasm_lower_error($build);
        like( $err, $pattern, "Wasm IR lowering rejects $label with the exact diagnostic prefix and location" );
    }
    my $err = wasm_lower_error(
        sub {
            my ( $b, $f ) = @_;
            my $iso = $b->build_isolate_create( $f, [], '%iso', 9, 1 );
            $b->build_isolate_join( $iso, '%rv', 9, 2 );
        }
    );
    is( $err, '', 'ordinary isolate ops still lower on Wasm' );
};
subtest 'native source emits all six atomic IR shapes with their orders' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $module   = Brocken->new( platform => $platform )->compile($ATOMIC_SOURCE);
    my $text     = $module->as_string;
    like( $text, qr/atomic_store_i64 release, ptr /,                        'store carries release' );
    like( $text, qr/atomic_load_i64 acquire, ptr /,                         'load carries acquire' );
    like( $text, qr/atomic_exchange_i64 acq_rel, ptr /,                     'exchange carries acq_rel' );
    like( $text, qr/atomic_cmpxchg_i64 seq_cst, ptr /,                      'cmpxchg carries seq_cst' );
    like( $text, qr/atomic_fetch_add_i64 relaxed, ptr /,                    'fetch_add carries relaxed' );
    like( $text, qr/atomic_fence seq_cst/,                                  'fence carries seq_cst' );
    like( $text, qr/call ptr \@Brocken::Runtime::thread_shared_state_init/, 'atomics publish the process state block' );
};
subtest 'native lowering serializes atomics through the shared process lock' => sub {
    my @cases = (
        [ 'x86_64-unknown-linux-gnu',    'pthread_mutex_lock',      'pthread_mutex_unlock' ],
        [ 'x86_64-unknown-windows-msvc', 'AcquireSRWLockExclusive', 'ReleaseSRWLockExclusive' ]
    );
    for my $case (@cases) {
        my ( $triple, $lock, $unlock ) = @$case;
        my $platform = Brocken::Katsuro::Platform::parse($triple);
        my $module   = Brocken->new( platform => $platform )->compile($ATOMIC_SOURCE);
        my $lowerer  = Brocken::Jenny::Lowerer::X86_64->new( platform => $platform );
        my @comments = map { mir_comments($_) } map { $lowerer->lower($_) } $module->functions->@*;
        ok( grep( {/\Q$lock\E arg/} @comments ),   "$triple emits $lock for atomic entry" );
        ok( grep( {/\Q$unlock\E arg/} @comments ), "$triple emits $unlock for atomic exit" );
        ok( grep( {/lock address/} @comments ),    "$triple derives the lock from the shared state operand" );
    }
};
subtest 'the shared-runtime ABI is not changed by atomics' => sub {
    require Brocken::Jenny::Codegen;
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( {/thread|shared_heap|atomic/} @$exports ), 'thread and atomic helpers remain client-owned' );
};
done_testing;
