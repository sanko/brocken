use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;
use Brocken::Katsuro::Platform;
use Brocken::Lindsay::IR;
use Brocken::Lindsay::IR::Builder;
use Brocken::Jenny::Codegen::X86_64;
use Brocken::Jenny::Lowerer::X86_64;
use Brocken::Jenny::Lowerer::ARM64;
use Brocken::Jenny::Lowerer::RISCV64;
use Test2::Tools::Brocken qw[answers wasm_platform];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];
my $MIR_SOURCE = <<'BROCKEN';
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my shared $cell = Brocken::Runtime::ffi_malloc(16);
Brocken::atomic_store_i64($cell, 2, 'seq_cst');
my i64 $loaded = Brocken::atomic_load_i64($cell, 'acquire');
my i64 $exchanged = Brocken::atomic_exchange_i64($cell, 9, 'acq_rel');
my i64 $cas = Brocken::atomic_cmpxchg_i64($cell, 9, 11, 'seq_cst');
my i64 $added = Brocken::atomic_fetch_add_i64($cell, 1, 'relaxed');
Brocken::atomic_fence('seq_cst');
exit( ( $loaded + $exchanged + $cas + $added ) ? 1 : 0 );
BROCKEN

sub skip_reason {
    my $host = Brocken->new->platform;
    return 'hardware atomics run only on native x86-64 hosts' unless $host->is_native && $host->is_x64 && !$host->is_solaris;
    return undef;
}

sub mir_comments ($mf) {
    return map { $_->comment // '' } map { $_->instructions->@* } $mf->blocks->@*;
}

sub atomic_comments ( $platform, $hardware ) {
    my $brocken = Brocken->new( platform => $platform, output => { hardware_atomics => $hardware } );
    my $module  = $brocken->compile($MIR_SOURCE);
    my $lowerer = Brocken::Jenny::Lowerer::X86_64->new( platform => $platform, output => $brocken->output );
    my @comments;
    for my $func ( $module->functions->@* ) {
        next unless $func->as_string =~ /atomic_/;
        push @comments, mir_comments( $lowerer->lower($func) );
    }
    return @comments;
}

sub typed_atomic_function ( $type, $op ) {
    my $builder = Brocken::Lindsay::IR::Builder->new();
    my $func    = Brocken::Lindsay::IR::Function->new( name => 'probe', return_type => Brocken::Lindsay::IR::Type::i64() );
    $builder->position_at_end( $func->append_block('entry') );
    my $state = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
    my $cell  = $builder->build_alloca( $type, '%cell', undef, 1, 1 );
    my $one   = Brocken::Lindsay::IR::Constant->new( type => $type, value => 1 );
    if ( $op eq 'exchange' ) {
        $builder->build_atomic_exchange( $state, $cell, $one, $type, 'seq_cst', '%result', 1, 1 );
    }
    elsif ( $op eq 'cmpxchg' ) {
        $builder->build_atomic_cmpxchg( $state, $cell, $one, $one, $type, 'seq_cst', '%result', 1, 1 );
    }
    elsif ( $op eq 'fetch_add' ) {
        $builder->build_atomic_fetch_add( $state, $cell, $one, $type, 'seq_cst', '%result', 1, 1 );
    }
    $builder->build_ret( Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 ) );
    return $func;
}

sub typed_atomic_code ( $platform, $type, $op ) {
    my $codegen = Brocken::Jenny::Codegen::X86_64->new( platform => $platform, output => { hardware_atomics => 1 } );
    return $codegen->emit_function( typed_atomic_function( $type, $op ) );
}
subtest 'hardware atomics are opt-in and default to the shared mutex' => sub {
    is( Brocken->new->output->{hardware_atomics},                                        0, 'hardware atomics are off by default' );
    is( Brocken->new( output => { hardware_atomics => 1 } )->output->{hardware_atomics}, 1, 'the hardware atomic flag can be enabled per compiler' );
    my @comments = atomic_comments( Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu'), 0 );
    ok( grep( {/pthread_mutex_lock arg/} @comments ),   'default x86-64 lowering still takes the process mutex' );
    ok( grep( {/pthread_mutex_unlock arg/} @comments ), 'default x86-64 lowering still releases the process mutex' );
    ok( !grep( {/hardware/} @comments ),                'default x86-64 lowering emits no hardware atomics' );
};
subtest 'opt-in x86-64 lowering emits hardware sequences without the process mutex' => sub {
    for my $triple ( 'x86_64-unknown-linux-gnu', 'x86_64-unknown-windows-msvc' ) {
        my $platform = Brocken::Katsuro::Platform::parse($triple);
        my @comments = atomic_comments( $platform, 1 );
        ok( grep( {/hardware load/} @comments ),          "$triple uses a hardware load" );
        ok( grep( {/seq_cst hardware store/} @comments ), "$triple uses a locked store for seq_cst" );
        ok( grep( {/hardware exchange/} @comments ),      "$triple uses LOCK XCHG" );
        ok( grep( {/hardware cmpxchg/} @comments ),       "$triple uses LOCK CMPXCHG" );
        ok( grep( {/hardware fetch_add/} @comments ),     "$triple uses LOCK XADD" );
        ok( grep( {/hardware fence/} @comments ),         "$triple uses a hardware fence" );
        ok(
            !grep( {/pthread_mutex_lock arg|AcquireSRWLockExclusive arg/} @comments ),
            "$triple does not take the process mutex for supported atomics"
        );
        ok( !grep( {/lock address/} @comments ), "$triple does not derive a lock address for supported atomics" );
    }
};
subtest 'x86-64 hardware widths use the matching RMW and extension bytes' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $i8       = typed_atomic_code( $platform, Brocken::Lindsay::IR::Type::i8(),  'exchange' );
    my $u8       = typed_atomic_code( $platform, Brocken::Lindsay::IR::Type::u8(),  'exchange' );
    my $i16      = typed_atomic_code( $platform, Brocken::Lindsay::IR::Type::i16(), 'exchange' );
    my $i32      = typed_atomic_code( $platform, Brocken::Lindsay::IR::Type::i32(), 'exchange' );
    my $i64      = typed_atomic_code( $platform, Brocken::Lindsay::IR::Type::i64(), 'exchange' );
    my $ptr      = typed_atomic_code( $platform, Brocken::Lindsay::IR::Type::ptr(), 'exchange' );
    like( $i8,  qr/\xF0[\x40-\x4F]\x86/,     'i8 XCHG uses the byte opcode' );
    like( $i8,  qr/\x0F\xBE/,                'signed i8 results are sign-extended' );
    like( $u8,  qr/\x0F\xB6/,                'unsigned u8 results are zero-extended' );
    like( $i16, qr/\xF0\x66[\x40-\x4F]\x87/, 'i16 XCHG carries an operand-size prefix' );
    like( $i16, qr/\x0F\xBF/,                'signed i16 results are sign-extended' );
    like( $i32, qr/\xF0[\x40-\x4F]\x87/,     'i32 XCHG uses the dword form' );
    like( $i64, qr/\xF0[\x48-\x4F]\x87/,     'i64 XCHG uses the qword form' );
    like( $ptr, qr/\xF0[\x48-\x4F]\x87/,     'ptr XCHG uses the qword form' );
    like( typed_atomic_code( $platform, Brocken::Lindsay::IR::Type::i8(), 'fetch_add' ), qr/\xF0[\x40-\x4F]\x0F\xC0/, 'i8 XADD is byte-sized' );
    like( typed_atomic_code( $platform, Brocken::Lindsay::IR::Type::i8(), 'cmpxchg' ),   qr/\xF0[\x40-\x4F]\x0F\xB0/, 'i8 CMPXCHG is byte-sized' );
    like(
        typed_atomic_code( $platform, Brocken::Lindsay::IR::Type::i16(), 'fetch_add' ),
        qr/\xF0\x66[\x40-\x4F]\x0F\xC1/,
        'i16 XADD carries an operand-size prefix'
    );
    like(
        typed_atomic_code( $platform, Brocken::Lindsay::IR::Type::i16(), 'cmpxchg' ),
        qr/\xF0\x66[\x40-\x4F]\x0F\xB1/,
        'i16 CMPXCHG carries an operand-size prefix'
    );
};
subtest 'unsupported widths and non-x86-64 backends keep the process mutex' => sub {
    my $x86         = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $x86_lowerer = Brocken::Jenny::Lowerer::X86_64->new( platform => $x86, output => { hardware_atomics => 1 } );
    for my $type ( Brocken::Lindsay::IR::Type::i1(), Brocken::Lindsay::IR::Type::i128() ) {
        my @comments = mir_comments( $x86_lowerer->lower( typed_atomic_function( $type, 'exchange' ) ) );
        ok( grep( {/pthread_mutex_lock arg/} @comments ), $type->as_string . ' keeps the process mutex' );
        ok( !grep( {/hardware/} @comments ),              $type->as_string . ' emits no hardware sequence' );
    }
    my @backends = ( [ 'ARM64', 'aarch64-unknown-linux-gnu' ], [ 'RISCV64', 'riscv64-unknown-linux-gnu' ] );
    for my $backend (@backends) {
        my ( $name, $triple ) = @$backend;
        my $platform = Brocken::Katsuro::Platform::parse($triple);
        my $class    = 'Brocken::Jenny::Lowerer::' . $name;
        my $lowerer  = $class->new( platform => $platform );
        my @comments = mir_comments( $lowerer->lower( typed_atomic_function( Brocken::Lindsay::IR::Type::i64(), 'exchange' ) ) );
        ok( grep( {/pthread_mutex_lock arg/} @comments ), "$triple keeps the process mutex" );
        ok( !grep( {/hardware/} @comments ),              "$triple emits no hardware sequence" );
    }
};
subtest 'unsupported atomic widths keep the process mutex' => sub {
    my $source = <<'BROCKEN';
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my Atomic<bool> $flag = Brocken::Runtime::ffi_malloc(8);
Brocken::atomic_store($flag, true, 'release');
my bool $old = Brocken::atomic_exchange($flag, false, 'acq_rel');
exit( $old ? 1 : 0 );
BROCKEN
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $brocken  = Brocken->new( platform => $platform, output => { hardware_atomics => 1 } );
    my $module   = $brocken->compile($source);
    my $lowerer  = Brocken::Jenny::Lowerer::X86_64->new( platform => $platform, output => $brocken->output );
    my @comments = map { mir_comments($_) } map { $lowerer->lower($_) } $module->functions->@*;
    ok( grep( {/pthread_mutex_lock arg/} @comments ), 'Atomic<bool> keeps the mutex path' );
    ok( !grep( {/hardware/} @comments ),              'Atomic<bool> emits no hardware atomic sequence' );
};
subtest 'Wasm still rejects atomics with the option enabled' => sub {
    my $brocken = Brocken->new( platform => wasm_platform(), output => { hardware_atomics => 1 } );
    my $ok      = eval { $brocken->compile($MIR_SOURCE); 1 };
    ok( !$ok, 'Wasm rejects atomics even when hardware atomics are enabled' ) or diag($@);
    like( $@, qr/Shared-memory thread(?:s| types) are not supported on Wasm targets/, 'the rejection keeps its gate diagnostic' );
};
subtest 'the shared-runtime ABI is unchanged by hardware atomics' => sub {
    require Brocken::Jenny::Codegen;
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $module = Brocken->new( output => { hardware_atomics => 1 } )->compile(<<'BROCKEN');
sub helper() :returns(i64) {
    return 42;
}
exit helper();
BROCKEN
    is( scalar $module->functions->@*, 352, 'the compiled runtime function count is unchanged' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( {/thread|shared_heap|atomic|mutex|condvar|rwlock|barrier|once|semaphore/} @$exports ),
        'no synchronization helper becomes a default runtime export' );
};
subtest 'hardware atomics agree on one shared cell' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers(
            <<'BROCKEN', 0, 'all six atomics agree with hardware instructions', basename => 'atomic_hardware_main', output => { hardware_atomics => 1 }, targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my shared $cell = Brocken::Runtime::ffi_malloc(16);
Brocken::atomic_store_i64($cell, 2, 'seq_cst');
my i64 $exchanged = Brocken::atomic_exchange_i64($cell, 9, 'acq_rel');
my i64 $cas1 = Brocken::atomic_cmpxchg_i64($cell, 9, 11, 'seq_cst');
my i64 $cas2 = Brocken::atomic_cmpxchg_i64($cell, 9, 13, 'relaxed');
my i64 $added = Brocken::atomic_fetch_add_i64($cell, 1, 'acq_rel');
Brocken::atomic_fence('seq_cst');
my i64 $final = Brocken::atomic_load_i64($cell, 'acquire');
exit( ( $exchanged == 2 && $cas1 == 9 && $cas2 == 11 && $added == 11 && $final == 12 ) ? 0 : 1 );
BROCKEN
    }
};
subtest 'hardware atomics serialize workers on one counter' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers(
            <<'BROCKEN', 0, 'two workers increment one cell with locked RMW', basename => 'atomic_hardware_workers', output => { hardware_atomics => 1 }, targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(shared $counter) :returns(i64) {
    my i64 $old = Brocken::atomic_fetch_add_i64($counter, 1, 'acq_rel');
    Brocken::atomic_fence('seq_cst');
    return $old;
}
my shared $counter = Brocken::Runtime::ffi_malloc(16);
Brocken::atomic_store_i64($counter, 0, 'seq_cst');
my thread $t1 = Brocken::thread_create(worker, $counter);
my thread $t2 = Brocken::thread_create(worker, $counter);
my i64 $a = Brocken::thread_join($t1);
my i64 $b = Brocken::thread_join($t2);
my i64 $final = Brocken::atomic_load_i64($counter, 'acquire');
exit( ( $a + $b == 1 && $final == 2 ) ? 0 : 1 );
BROCKEN
    }
};
subtest 'typed 64-bit atomics use hardware instructions in a worker' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers(
            <<'BROCKEN', 0, 'typed Atomic<i64> keeps its result with hardware RMW', basename => 'atomic_hardware_typed', output => { hardware_atomics => 1 }, targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(Atomic<i64> $counter) :returns(i64) {
    return Brocken::atomic_fetch_add($counter, 1, 'acq_rel');
}
my Atomic<i64> $counter = Brocken::Runtime::ffi_malloc(8);
Brocken::atomic_store($counter, 10, 'seq_cst');
my thread $t1 = Brocken::thread_create(worker, $counter);
my thread $t2 = Brocken::thread_create(worker, $counter);
my i64 $a = Brocken::thread_join($t1);
my i64 $b = Brocken::thread_join($t2);
my i64 $final = Brocken::atomic_load($counter, 'acquire');
exit( ( $a + $b == 21 && $final == 12 ) ? 0 : 1 );
BROCKEN
    }
};
done_testing;
