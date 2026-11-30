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

my $HANDLE_DIAG = qr/Brocken::barrier_wait expects a typed barrier handle/;
my $WASM_DIAG   = qr/^Shared-memory threads are not supported on Wasm targets at /;
my $WASM_TYPE_DIAG = qr/^Shared-memory thread types are not supported on Wasm targets \('barrier'\)/;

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
    return 'barriers run only on native x86-64 hosts (not Solaris)'
        unless $host->is_native && $host->is_x64 && !$host->is_solaris;
    return undef;
}

sub mir_comments ($mf) {
    return map { $_->comment // '' } map { $_->instructions->@* } $mf->blocks->@*;
}

sub wasm_lower_error ($build) {
    my $i64 = Brocken::Lindsay::IR::Type::i64();
    my $b   = Brocken::Lindsay::IR::Builder->new();
    my $func = Brocken::Lindsay::IR::Function->new( name => 'probe', return_type => $i64 );
    $b->position_at_end( $func->append_block('entry') );
    $build->($b);
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );
    return eval { Brocken::Jenny::Lowerer::Wasm->new->lower($func); 1 } ? '' : $@;
}

subtest 'barrier type and intrinsics are feature-gated' => sub {
    expect_compile_error(
        'barrier type without the shared-thread feature',
        "use feature 'brocken_native_types';\nmy barrier \$bar;\n",
        qr/Expected variable name after 'my'/
    );
    expect_compile_error(
        'barrier_create without the shared-thread feature',
        "my ptr \$bar = Brocken::barrier_create(3);\n",
        qr/Brocken::barrier_create requires use feature 'brocken_shared_threads'/
    );
    expect_compile_error(
        'barrier_wait without the shared-thread feature',
        "my ptr \$bar;\nBrocken::barrier_wait(\$bar);\n",
        qr/Brocken::barrier_wait requires use feature 'brocken_shared_threads'/
    );
    expect_compile_ok(
        'typed barrier creation under the feature gate',
        $HEADER . "my barrier \$bar = Brocken::barrier_create(3);\nexit 0;\n"
    );
};

subtest 'barrier handles and counts are statically checked' => sub {
    expect_compile_error(
        'const barrier is forbidden',
        $HEADER . "const barrier \$bar = 1;\n",
        qr/const \$bar cannot hold a raw barrier value/
    );
    expect_compile_error(
        'barrier_wait rejects an untyped pointer',
        $HEADER . "my ptr \$p = Brocken::Runtime::ffi_malloc(128);\n"
            . "Brocken::barrier_wait(\$p);\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'barrier_wait rejects a shared cell',
        $HEADER . "my shared \$s = Brocken::Runtime::ffi_malloc(128);\n"
            . "Brocken::barrier_wait(\$s);\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'create rejects a missing count',
        $HEADER . "my barrier \$bar = Brocken::barrier_create();\n",
        qr/Brocken::barrier_create expects one count/
    );
    expect_compile_error(
        'create rejects extra arguments',
        $HEADER . "my barrier \$bar = Brocken::barrier_create(1, 2);\n",
        qr/Brocken::barrier_create expects one count/
    );
    expect_compile_error(
        'create rejects a non-integer count',
        $HEADER . "my barrier \$bar = Brocken::barrier_create(\"x\");\n",
        qr/Brocken::barrier_create expects a 64-bit-or-narrow integer count/
    );
    expect_compile_error(
        'create rejects a non-positive constant count',
        $HEADER . "my barrier \$bar = Brocken::barrier_create(0);\n",
        qr/Brocken::barrier_create count must be positive/
    );
    expect_compile_error(
        'managed values cannot be assigned to a barrier slot',
        $HEADER . "my \$box = 7;\nmy barrier \$bar = \$box;\n",
        qr/Brocken::shared storage cannot hold a managed box, object, or aggregate/
    );
};

subtest 'macOS lowers barriers to a mutex/condvar fallback' => sub {
    my $mac = Brocken::Katsuro::Platform::parse('x86_64-apple-darwin');
    my $src = $HEADER . "my barrier \$bar = Brocken::barrier_create(3);\nBrocken::barrier_wait(\$bar);\n";
    my $ok = eval { Brocken->new( platform => $mac )->compile($src); 1 };
    ok( $ok, 'macOS compiles the barrier source calls' ) or diag($@);

    my $i64 = Brocken::Lindsay::IR::Type::i64();
    my $b   = Brocken::Lindsay::IR::Builder->new();
    my $func = Brocken::Lindsay::IR::Function->new( name => 'probe', return_type => $i64 );
    $b->position_at_end( $func->append_block('entry') );
    my $count = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 3 );
    my $bar   = $b->build_barrier_create( $count, '%bar', 1, 1 );
    $b->build_barrier_wait( $bar, 2, 2 );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

    my $lowerer  = Brocken::Jenny::Lowerer::X86_64->new( platform => $mac );
    my @mir      = map { $lowerer->lower($_) } ($func);
    my @comments = map { mir_comments($_) } @mir;
    ok( !grep( { /pthread_barrier_/ } @comments ), 'macOS does not emit unavailable POSIX barrier calls' );
    ok( grep( { /barrier_create: bump_alloc/ } @comments ), 'macOS fallback allocates barrier storage from the shared arena' );
    ok( !grep( { /barrier_create: malloc/ } @comments ), 'macOS fallback does not malloc barrier storage' );
    ok( grep( { /barrier_create\.barrier\.zero\[0\]/ } @comments ), 'macOS fallback zeroes barrier storage' );
    ok( grep( { /barrier_create\.barrier mutex/ } @comments ), 'macOS fallback builds a mutex address' );
    ok( grep( { /barrier_create\.barrier condvar/ } @comments ), 'macOS fallback builds a condvar address' );
    ok( grep( { /barrier_create pthread_mutex_init arg0/ } @comments ), 'macOS fallback initializes a mutex' );
    ok( grep( { /barrier_create pthread_cond_init arg0/ } @comments ), 'macOS fallback initializes a condvar' );
    ok( grep( { /barrier_create\.barrier participants/ } @comments ), 'macOS fallback stores the participant count' );
    ok( grep( { /barrier_wait pthread_mutex_lock arg0/ } @comments ), 'macOS wait locks the fallback mutex' );
    ok( grep( { /barrier_wait pthread_cond_wait arg0/ } @comments ), 'macOS wait passes the fallback condvar' );
    ok( grep( { /barrier_wait pthread_cond_wait arg1/ } @comments ), 'macOS wait passes the fallback mutex' );
    ok( grep( { /barrier_wait pthread_cond_broadcast arg0/ } @comments ), 'macOS wait broadcasts the generation change' );
    ok( grep( { /barrier_wait pthread_mutex_unlock arg0/ } @comments ), 'macOS wait unlocks the fallback mutex' );
    ok( grep( { /barrier_wait.*wait: loop/ } @comments ), 'macOS wait rechecks the generation in a loop' );
};

subtest 'barrier source lowers to distinct IR with a capability check' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $src = $HEADER . <<'BROCKEN';
my barrier $bar = Brocken::barrier_create(3);
Brocken::barrier_wait($bar);
exit 0;
BROCKEN
    my $text = Brocken->new( platform => $platform )->compile($src)->as_string;

    like( $text, qr/alloca ptr[^\n]*type="barrier"/, 'barrier variable keeps its source type in IR metadata' );
    like( $text, qr/%\d+ = barrier_create i64 3\b/, 'create carries the participant count' );
    like( $text, qr/barrier_wait ptr /,               'wait carries the typed handle' );
    my $checks = () = $text =~ /and i64 %\d+, 128/g;
    cmp_ok( $checks, '>=', 2, 'barrier operations check CAP_SHARED_MEMORY' );
};

subtest 'barrier IR builders derive from BarrierOp and render distinctly' => sub {
    my $b   = Brocken::Lindsay::IR::Builder->new();
    my $ptr = Brocken::Lindsay::IR::Type::ptr();
    my $i64 = Brocken::Lindsay::IR::Type::i64();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i64 );
    $b->position_at_end( $main->append_block('entry') );
    my $count  = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 3 );
    my $handle = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );

    my $create = $b->build_barrier_create( $count, '%bar', 1, 1 );
    my $wait   = $b->build_barrier_wait( $handle, 2, 2 );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

    ok( $create->isa('Brocken::Lindsay::IR::Instruction::BarrierOp'), 'create derives from BarrierOp' );
    ok( $wait->isa('Brocken::Lindsay::IR::Instruction::BarrierOp'),   'wait derives from BarrierOp' );
    is( $create->type->as_string, 'ptr',  'create yields a pointer handle' );
    is( $wait->type->as_string,   'void', 'wait yields no value' );
    like( $create->render, qr/%bar = barrier_create i64 3/, 'create renders its operand' );
    like( $wait->render,   qr/barrier_wait ptr 0/,           'wait renders its operand' );
};

subtest 'Wasm rejects barrier source calls and hand-built IR' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    for my $op (qw[create wait]) {
        my $src = $HEADER . "my \$bar = Brocken::barrier_create(3);\n";
        $src .= "Brocken::barrier_wait(\$bar);\n" if $op eq 'wait';
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, "Wasm rejects barrier_$op" );
        like( $@, $WASM_DIAG, "barrier_$op uses the exact shared-memory diagnostic prefix" );
    }
    {
        my $src = $HEADER . "my barrier \$bar;\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, 'Wasm rejects the barrier source type' );
        like( $@, $WASM_TYPE_DIAG, 'barrier type uses the shared-memory type diagnostic' );
    }

    my $i64   = Brocken::Lindsay::IR::Type::i64();
    my $count = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 3 );
    my $zero  = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
    my @cases = (
        [ 'barrier_create', sub { shift->build_barrier_create( $count, '%bar', 4, 1 ) }, qr/line 4, col 1, %bar/ ],
        [ 'barrier_wait',   sub { shift->build_barrier_wait( $zero, 5, 2 ) },              qr/line 5, col 2/ ],
    );
    for my $case (@cases) {
        my ( $label, $build, $where ) = @$case;
        my $err = wasm_lower_error($build);
        like( $err, $WASM_DIAG, "Wasm rejects hand-built $label IR with the shared-memory prefix" );
        like( $err, $where, "hand-built $label IR keeps its source location in the diagnostic" );
    }
};

subtest 'all native backends lower barrier IR to platform primitives' => sub {
    my @cases = (
        [ linux_x86_64  => 'x86_64-unknown-linux-gnu',   'Brocken::Jenny::Lowerer::X86_64',  'posix',
            'pthread_barrier_init', 'pthread_barrier_wait' ],
        [ windows_x64   => 'x86_64-pc-windows-msvc',     'Brocken::Jenny::Lowerer::X86_64',  'windows',
            'InitializeSynchronizationBarrier', 'EnterSynchronizationBarrier' ],
        [ macos_x64     => 'x86_64-apple-darwin',        'Brocken::Jenny::Lowerer::X86_64',  'macos' ],
        [ linux_aarch64 => 'aarch64-unknown-linux-gnu',  'Brocken::Jenny::Lowerer::ARM64',   'posix',
            'pthread_barrier_init', 'pthread_barrier_wait' ],
        [ macos_arm64   => 'aarch64-apple-darwin',       'Brocken::Jenny::Lowerer::ARM64',   'macos' ],
        [ linux_riscv64 => 'riscv64-unknown-linux-gnu',  'Brocken::Jenny::Lowerer::RISCV64', 'posix',
            'pthread_barrier_init', 'pthread_barrier_wait' ],
    );
    for my $case (@cases) {
        my ( $label, $triple, $class, $kind, $init, $wait ) = @$case;
        my $b = Brocken::Lindsay::IR::Builder->new();
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        my $func = Brocken::Lindsay::IR::Function->new( name => 'probe', return_type => $i64 );
        $b->position_at_end( $func->append_block('entry') );
        my $count = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 3 );
        my $bar   = $b->build_barrier_create( $count, '%bar', 1, 1 );
        $b->build_barrier_wait( $bar, 2, 2 );
        $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

        my $platform = Brocken::Katsuro::Platform::parse($triple);
        my $lowerer  = $class->new( platform => $platform );
        my @mir      = map { $lowerer->lower($_) } ( $func );
        my @comments = map { mir_comments($_) } @mir;
        my @insts    = map { $_->instructions->@* } map { $_->blocks->@* } @mir;
        ok( grep( { /barrier_create: bump_alloc/ } @comments ), "$label allocates barrier storage from the shared arena" );
        ok( !grep( { /barrier_create: malloc/ } @comments ), "$label does not malloc barrier storage" );
        ok( grep( { /barrier_create\.barrier\.zero\[0\]/ } @comments ), "$label zeroes barrier storage" );
        if ( $kind eq 'windows' ) {
            ok( !grep( { /pthread_barrier_/ } @comments ), "$label does not emit POSIX barrier calls" );
            ok( grep( { /\Q$init\E arg1/ } @comments ), "$label calls $init with the count" );
            ok( grep( { /\Q$wait\E arg0/ } @comments ), "$label passes the barrier to $wait" );
            my ($flags) = grep { ( $_->comment // '' ) =~ /\Q$wait\E arg1/ } @insts;
            ok( $flags, "$label passes an explicit flags word to $wait" );
            if ($flags) {
                my $value = $flags->operands->[1];
                is( $value->kind, 'imm', "$label flags word is an immediate" );
                is( $value->value, 0, "$label flags word is zero, not a leaked argument" );
            }
        }
        elsif ( $kind eq 'macos' ) {
            ok( !grep( { /pthread_barrier_/ } @comments ), "$label does not emit unavailable POSIX barrier calls" );
            ok( grep( { /barrier_create pthread_mutex_init arg0/ } @comments ), "$label initializes a fallback mutex" );
            ok( grep( { /barrier_create pthread_cond_init arg0/ } @comments ), "$label initializes a fallback condvar" );
            ok( grep( { /barrier_wait pthread_cond_wait arg1/ } @comments ), "$label waits on a mutex-held condvar" );
            ok( grep( { /barrier_wait pthread_cond_broadcast arg0/ } @comments ), "$label broadcasts the generation change" );
            ok( grep( { /barrier_wait pthread_mutex_unlock arg0/ } @comments ), "$label releases the fallback mutex" );
        }
        else {
            ok( grep( { /\Q$init\E arg2/ } @comments ), "$label calls $init with the count" );
            ok( grep( { /\Q$wait\E arg0/ } @comments ), "$label calls $wait with the barrier only" );
            ok( !grep( { /\Q$wait\E arg1/ } @comments ), "$label does not invent a POSIX wait flag" );
        }
    }
};

subtest 'the shared-runtime ABI is not changed by barriers' => sub {
    require Brocken::Jenny::Codegen;
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( { /thread|shared_heap|atomic|mutex|barrier/ } @$exports ), 'barrier helpers remain client-owned' );
};

subtest 'a timed three-worker rendezvous proves barrier_wait blocks' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'all workers observe every arrival', basename => 'barrier_rendezvous', targets => [ [ 'host', undef ] ] );
my barrier $bar = Brocken::barrier_create(3);
my Atomic<i64> $state = Brocken::Runtime::ffi_malloc(8);
Brocken::atomic_store($state, 0, 'relaxed');
sub worker(barrier $bar, Atomic<i64> $state, i64 $delay) :returns(i64) {
    Brocken::atomic_fetch_add($state, 1, 'acq_rel');
    if ($delay > 0) {
        Brocken::thread_sleep($delay);
    }
    Brocken::barrier_wait($bar);
    return Brocken::atomic_load($state, 'acquire');
}
my thread $a = Brocken::thread_create(worker, $bar, $state, 0);
my thread $b = Brocken::thread_create(worker, $bar, $state, 10);
my thread $c = Brocken::thread_create(worker, $bar, $state, 20);
my i64 $ra = Brocken::thread_join($a);
my i64 $rb = Brocken::thread_join($b);
my i64 $rc = Brocken::thread_join($c);
exit( ( $ra == 3 && $rb == 3 && $rc == 3 ) ? 0 : 1 );
BROCKEN
    }
};

done_testing;
