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
use Brocken::Jenny::Lowerer::ARM64;
use Brocken::Jenny::Lowerer::RISCV64;
use Test2::Tools::Brocken qw[answers wasm_platform];

no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

my $HEADER = <<'BROCKEN';
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
BROCKEN

my $CELL_DIAG = qr/Brocken::atomic_\w+ expects a typed shared cell/;
my $SHARED_DIAG = qr/Brocken::shared storage cannot hold a managed box, object, or aggregate/;

sub expect_compile_error ( $label, $src, $pattern ) {
    my $ok  = eval { Brocken->new->compile($src); 1 };
    my $err = $@;
    ok( !$ok, "$label is rejected" ) or diag($err);
    like( $err, $pattern, "$label has the expected diagnostic" );
    return;
}

sub expect_compile_ok ( $label, $src ) {
    my $ok = eval { Brocken->new->compile($src); 1 };
    ok( $ok, "$label compiles" ) or diag($@);
    return;
}

sub skip_reason {
    my $host = Brocken->new->platform;
    return 'typed shared atomics run only on native x86-64 hosts'
        unless $host->is_native && $host->is_x64 && !$host->is_solaris;
    return undef;
}

sub mir_comments ($mf) {
    return map { $_->comment // '' } map { $_->instructions->@* } $mf->blocks->@*;
}

sub wasm_lower_error ($build) {
    my $i64  = Brocken::Lindsay::IR::Type::i64();
    my $u64  = Brocken::Lindsay::IR::Type::u64();
    my $ptr  = Brocken::Lindsay::IR::Type::ptr();
    my $one  = Brocken::Lindsay::IR::Constant->new( type => $u64, value => 1 );
    my $two  = Brocken::Lindsay::IR::Constant->new( type => $u64, value => 2 );
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $func = Brocken::Lindsay::IR::Function->new( name => 'probe', return_type => $i64 );
    $b->position_at_end( $func->append_block('entry') );
    $build->( $b, $u64, $ptr, $one, $two );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );
    return eval { Brocken::Jenny::Lowerer::Wasm->new->lower($func); 1 } ? '' : $@;
}

subtest 'Atomic<T> source types are feature-gated and immediate' => sub {
    expect_compile_error(
        'Atomic<i64> without the shared-thread feature',
        "use feature 'brocken_native_types';\nmy Atomic<i64> \$cell;\n",
        qr/Atomic<T> requires use feature 'brocken_shared_threads'/
    );
    expect_compile_error(
        'unsupported element type',
        $HEADER . "my Atomic<Any> \$cell;\n",
        qr/Atomic<T> accepts only i64, u64, bool, or ptr/
    );
    expect_compile_error(
        'nested parameterized type',
        $HEADER . "my Atomic<Atomic<i64>> \$cell;\n",
        qr/Atomic<T> accepts only i64, u64, bool, or ptr/
    );
    for my $element (qw[i64 u64 bool ptr]) {
        expect_compile_ok(
            "Atomic<$element> declaration",
            $HEADER . "my Atomic<$element> \$cell = Brocken::Runtime::ffi_malloc(8);\nexit 0;\n"
        );
    }
};

subtest 'generic atomics require typed Atomic<T> cells' => sub {
    for my $element (qw[i64 u64 bool ptr]) {
        my $decl = "my Atomic<$element> \$cell = Brocken::Runtime::ffi_malloc(8);\n";
        expect_compile_ok(
            "Atomic<$element> load and store",
            $HEADER . $decl . "Brocken::atomic_store(\$cell, 1, 'release');\n"
                . "Brocken::atomic_load(\$cell, 'acquire');\nexit 0;\n"
        );
    }
    expect_compile_error(
        'ordinary shared cell is not a typed Atomic<T> cell',
        $HEADER . "my shared \$cell = Brocken::Runtime::ffi_malloc(8);\n"
            . "Brocken::atomic_store(\$cell, 1, 'release');\n",
        $CELL_DIAG
    );
    expect_compile_error(
        'ordinary pointer is not an atomic cell',
        $HEADER . "my ptr \$cell = Brocken::Runtime::ffi_malloc(8);\n"
            . "Brocken::atomic_load(\$cell, 'acquire');\n",
        $CELL_DIAG
    );
    expect_compile_error(
        'legacy i64 intrinsic rejects a u64 cell',
        $HEADER . "my Atomic<u64> \$cell = Brocken::Runtime::ffi_malloc(8);\n"
            . "Brocken::atomic_store_i64(\$cell, 1, 'release');\n",
        $CELL_DIAG
    );
    expect_compile_error(
        'fetch_add rejects Atomic<bool>',
        $HEADER . "my Atomic<bool> \$cell = Brocken::Runtime::ffi_malloc(8);\n"
            . "Brocken::atomic_fetch_add(\$cell, 1, 'relaxed');\n",
        qr/Brocken::atomic_fetch_add requires an Atomic<i64> or Atomic<u64> cell/
    );
    expect_compile_error(
        'fetch_add rejects Atomic<ptr>',
        $HEADER . "my Atomic<ptr> \$cell = Brocken::Runtime::ffi_malloc(8);\n"
            . "Brocken::atomic_fetch_add(\$cell, 1, 'relaxed');\n",
        qr/Brocken::atomic_fetch_add requires an Atomic<i64> or Atomic<u64> cell/
    );
};

subtest 'Atomic<T> boundaries reject managed values' => sub {
    expect_compile_error(
        'managed box stored into an atomic cell',
        $HEADER . "my \$box = 7;\nmy Atomic<i64> \$cell = \$box;\n",
        $SHARED_DIAG
    );
    expect_compile_error(
        'closure stored into an atomic cell',
        $HEADER . "my Atomic<ptr> \$cell = sub { return 1; };\n",
        $SHARED_DIAG
    );
    expect_compile_error(
        'managed value passed to an Atomic<T> parameter',
        $HEADER . "sub accept(Atomic<i64> \$cell) { return 0; }\nmy \$box = 7;\naccept(\$box);\n",
        $SHARED_DIAG
    );
};

subtest 'typed atomics emit typed IR classes and orders' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $src = $HEADER . <<'BROCKEN';
my Atomic<u64> $cell = Brocken::Runtime::ffi_malloc(8);
Brocken::atomic_store($cell, 4294967296, 'release');
my u64 $loaded = Brocken::atomic_load($cell, 'acquire');
my u64 $exchanged = Brocken::atomic_exchange($cell, 7, 'acq_rel');
my u64 $cas = Brocken::atomic_cmpxchg($cell, 7, 9, 'seq_cst');
exit( ( $loaded + $exchanged + $cas == 0 ) ? 0 : 1 );
BROCKEN
    my $module = Brocken->new( platform => $platform )->compile($src);
    my $text   = $module->as_string;

    like( $text, qr/alloca ptr[^\n]*type="Atomic<u64>"/, 'the cell keeps its source type in IR metadata' );
    like( $text, qr/atomic_store\.u64 release/,          'store renders its element type and order' );
    like( $text, qr/atomic_load\.u64 acquire/,           'load renders its element type and order' );
    like( $text, qr/atomic_exchange\.u64 acq_rel/,       'exchange renders its element type and order' );
    like( $text, qr/atomic_cmpxchg\.u64 seq_cst/,        'cmpxchg renders its element type and order' );
    like( $text, qr/call ptr \@Brocken::Runtime::thread_shared_state_init/,
        'typed atomics publish the process state block' );
};

subtest 'typed atomic builders derive from AtomicOp' => sub {
    my $i64 = Brocken::Lindsay::IR::Type::i64();
    my $u64 = Brocken::Lindsay::IR::Type::u64();
    my $ptr = Brocken::Lindsay::IR::Type::ptr();
    my $b   = Brocken::Lindsay::IR::Builder->new();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i64 );
    $b->position_at_end( $main->append_block('entry') );
    my $state = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
    my $cell  = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 16 );
    my $one   = Brocken::Lindsay::IR::Constant->new( type => $u64, value => 1 );

    my $load  = $b->build_atomic_load( $state, $cell, $u64, 'acquire', '%load', 1, 1 );
    my $store = $b->build_atomic_store( $state, $cell, $one, $u64, 'release', 2, 2 );
    my $xchg  = $b->build_atomic_exchange( $state, $cell, $one, $u64, 'acq_rel', '%xchg', 3, 3 );
    my $cas   = $b->build_atomic_cmpxchg( $state, $cell, $one, $one, $u64, 'seq_cst', '%cas', 4, 4 );
    my $add   = $b->build_atomic_fetch_add( $state, $cell, $one, $u64, 'relaxed', '%add', 5, 5 );
    for my $inst ( $load, $store, $xchg, $cas, $add ) {
        ok( $inst->isa('Brocken::Lindsay::IR::Instruction::AtomicOp'), $inst->opcode . ' derives from AtomicOp' );
        is( $inst->value_type->as_string, 'u64', $inst->opcode . ' carries its element type' );
    }
    like( $load->render,  qr/%load = atomic_load\.u64 acquire/,  'typed load renders its element type' );
    like( $store->render, qr/atomic_store\.u64 release/,         'typed store renders its element type' );
    like( $add->render,   qr/%add = atomic_fetch_add\.u64 relaxed/, 'typed fetch_add renders its element type' );
};

subtest 'Wasm rejects typed atomic source calls' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    for my $name (qw[atomic_load atomic_store atomic_exchange atomic_cmpxchg atomic_fetch_add]) {
        my $src = $HEADER . "my Atomic<i64> \$cell = Brocken::heap_base();\n"
            . "Brocken::$name(\$cell, 1, 'seq_cst');\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, "Wasm rejects $name" );
        like( $@, qr/^Shared-memory threads are not supported on Wasm targets at /,
            "$name uses the exact diagnostic prefix" );
    }
};

subtest 'Wasm rejects hand-built typed atomic IR' => sub {
    my @cases = (
        [ 'atomic_load',
            sub { my ( $b, $u64, $ptr ) = @_; $b->build_atomic_load( $ptr, $ptr, $u64, 'acquire', '%v', 2, 3 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 2, col 3, %v/ ],
        [ 'atomic_store',
            sub { my ( $b, $u64, $ptr, $one ) = @_; $b->build_atomic_store( $ptr, $ptr, $one, $u64, 'release', 3, 4 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 3, col 4/ ],
        [ 'atomic_exchange',
            sub { my ( $b, $u64, $ptr, $one ) = @_; $b->build_atomic_exchange( $ptr, $ptr, $one, $u64, 'acq_rel', '%v', 4, 5 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 4, col 5, %v/ ],
        [ 'atomic_cmpxchg',
            sub { my ( $b, $u64, $ptr, $one, $two ) = @_; $b->build_atomic_cmpxchg( $ptr, $ptr, $one, $two, $u64, 'seq_cst', '%v', 5, 6 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 5, col 6, %v/ ],
        [ 'atomic_fetch_add',
            sub { my ( $b, $u64, $ptr, $one ) = @_; $b->build_atomic_fetch_add( $ptr, $ptr, $one, $u64, 'relaxed', '%v', 6, 7 ) },
            qr/^Shared-memory threads are not supported on Wasm targets at line 6, col 7, %v/ ],
    );
    for my $case (@cases) {
        my ( $label, $build, $pattern ) = @$case;
        my $err = wasm_lower_error($build);
        like( $err, $pattern, "Wasm IR lowering rejects typed $label with its location" );
    }
};

subtest 'every native backend serializes typed atomics' => sub {
    my @backends = (
        [ 'x86_64-unknown-linux-gnu',  'Brocken::Jenny::Lowerer::X86_64',  'pthread_mutex_lock' ],
        [ 'x86_64-pc-windows-msvc',    'Brocken::Jenny::Lowerer::X86_64',  'AcquireSRWLockExclusive' ],
        [ 'aarch64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::ARM64',   'pthread_mutex_lock' ],
        [ 'riscv64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::RISCV64', 'pthread_mutex_lock' ],
    );
    my $src = $HEADER . <<'BROCKEN';
my Atomic<u64> $cell = Brocken::Runtime::ffi_malloc(8);
Brocken::atomic_store($cell, 1, 'release');
my u64 $loaded = Brocken::atomic_load($cell, 'acquire');
my u64 $added = Brocken::atomic_fetch_add($cell, 2, 'relaxed');
exit( ( $loaded + $added == 3 ) ? 0 : 1 );
BROCKEN
    for my $spec (@backends) {
        my ( $triple, $class, $lock ) = @$spec;
        my $platform = Brocken::Katsuro::Platform::parse($triple);
        my $module   = Brocken->new( platform => $platform )->compile($src);
        my $lowerer  = $class->new( platform => $platform );
        my @comments = map { mir_comments($_) } map { $lowerer->lower($_) } $module->functions->@*;
        ok( grep( { /\Q$lock\E arg/ } @comments ), "$triple serializes typed atomics with $lock" );
        ok( grep( { /lock address/ } @comments ), "$triple derives the lock from the shared state operand" );
    }
};

subtest 'native main-thread typed atomic lifecycle' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( <<'BROCKEN', 0, 'i64, u64, bool, and ptr cells serialize independently', basename => 'typed_atomic_main', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my Atomic<i64> $signed = Brocken::Runtime::ffi_malloc(64);
my Atomic<u64> $unsigned = Brocken::ptr_add($signed, 8);
my Atomic<bool> $flag = Brocken::ptr_add($signed, 16);
my Atomic<ptr> $address = Brocken::ptr_add($signed, 24);
my ptr $payload = Brocken::Runtime::ffi_malloc(8);
Brocken::atomic_store($signed, 3, 'release');
Brocken::atomic_store($unsigned, 4294967296, 'release');
Brocken::atomic_store($flag, false, 'release');
Brocken::atomic_store($address, $payload, 'release');
my i64 $s0 = Brocken::atomic_fetch_add($signed, 2, 'acq_rel');
my u64 $u0 = Brocken::atomic_load($unsigned, 'acquire');
my bool $f0 = Brocken::atomic_exchange($flag, true, 'acq_rel');
my ptr $p0 = Brocken::atomic_load($address, 'acquire');
my i64 $s1 = Brocken::atomic_cmpxchg($signed, 5, 9, 'seq_cst');
my bool $f1 = Brocken::atomic_cmpxchg($flag, true, false, 'seq_cst');
exit( ( $s0 == 3 && $s1 == 5 && $u0 == 4294967296
    && !$f0 && $f1 && Brocken::ptr_cmp_eq($p0, $payload) ) ? 0 : 1 );
BROCKEN
    }
};

subtest 'typed atomic cells cross a worker boundary' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( <<'BROCKEN', 0, 'an Atomic<i64> parameter keeps its typed behavior in a worker', basename => 'typed_atomic_worker', targets => [ [ 'host', undef ] ] );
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

subtest 'typed atomic cells can be explicit inline-worker captures' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( <<'BROCKEN', 0, 'an inline worker captures one typed atomic cell', basename => 'typed_atomic_inline_capture', targets => [ [ 'host', undef ] ] );
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my Atomic<i64> $counter = Brocken::Runtime::ffi_malloc(8);
Brocken::atomic_store($counter, 0, 'seq_cst');
my thread $t = Brocken::thread_create(sub {
    my i64 $old = Brocken::atomic_fetch_add($counter, 1, 'acq_rel');
    return $old;
}, $counter);
my i64 $old = Brocken::thread_join($t);
my i64 $final = Brocken::atomic_load($counter, 'acquire');
exit( ( $old == 0 && $final == 1 ) ? 0 : 1 );
BROCKEN
    }
};

done_testing;
