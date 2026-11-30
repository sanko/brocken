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

my $HANDLE_DIAG     = qr/Brocken::(?:mutex_acquire|mutex_release|lock) expects a typed mutex handle/;
my $WASM_DIAG       = qr/^Shared-memory threads are not supported on Wasm targets at /;
my $WASM_TYPE_DIAG  = qr/^Shared-memory thread types are not supported on Wasm targets \('mutex'\)/;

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
    return 'shared-memory mutexes run only on native x86-64 hosts'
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

subtest 'mutex type and intrinsics are feature-gated' => sub {
    expect_compile_error(
        'mutex type without the shared-thread feature',
        "use feature 'brocken_native_types';\nmy mutex \$mu;\n",
        qr/Expected variable name after 'my'/
    );
    expect_compile_error(
        'lock without the shared-thread feature',
        "my \$mu;\nlock (\$mu) { }\n",
        qr/lock requires use feature 'brocken_shared_threads'/
    );
    for my $name (qw[mutex_create mutex_acquire mutex_release]) {
        my $args = $name eq 'mutex_create' ? '' : '$p';
        expect_compile_error(
            "$name without the shared-thread feature",
            "use feature 'brocken_native_types';\nmy ptr \$p;\n"
                . "Brocken::$name($args);\n",
            qr/Brocken::$name requires use feature 'brocken_shared_threads'/
        );
    }
    expect_compile_ok(
        'typed mutex creation under the feature gate',
        $HEADER . "my mutex \$mu = Brocken::mutex_create();\nexit 0;\n"
    );
};

subtest 'mutex handles are typed and const declarations reject raw values' => sub {
    expect_compile_error(
        'const mutex is forbidden',
        $HEADER . "const mutex \$mu = 1;\n",
        qr/const \$mu cannot hold a raw mutex value/
    );
    expect_compile_error(
        'acquire rejects an untyped pointer',
        $HEADER . "my ptr \$p = Brocken::Runtime::ffi_malloc(64);\n"
            . "Brocken::mutex_acquire(\$p);\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'release rejects a shared cell',
        $HEADER . "my shared \$s = Brocken::Runtime::ffi_malloc(64);\n"
            . "Brocken::mutex_release(\$s);\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'lock rejects a dynamic value',
        $HEADER . "my \$mu = 7;\nlock (\$mu) { }\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'mutex_create rejects arguments',
        $HEADER . "my mutex \$mu = Brocken::mutex_create(1);\n",
        qr/Brocken::mutex_create expects no arguments/
    );
    expect_compile_error(
        'acquire rejects extra arguments',
        $HEADER . "my mutex \$mu = Brocken::mutex_create();\n"
            . "Brocken::mutex_acquire(\$mu, 1);\n",
        qr/Brocken::mutex_acquire expects one mutex handle/
    );
    expect_compile_error(
        'managed values cannot be assigned to a mutex slot',
        $HEADER . "my \$box = 7;\nmy mutex \$mu = \$box;\n",
        qr/Brocken::shared storage cannot hold a managed box, object, or aggregate/
    );
};

subtest 'lock rejects fiber suspension while the mutex is held' => sub {
    for my $op (qw[fiber_yield fiber_call fiber_await]) {
        my $arg = $op eq 'fiber_yield' ? '0' : '$f';
        expect_compile_error(
            "$op inside lock",
            $HEADER . "my mutex \$mu = Brocken::mutex_create();\n"
                . "my \$f = Brocken::fiber_create(sub { return 0; });\n"
                . "lock (\$mu) { Brocken::$op($arg); }\n",
            qr/^$op cannot suspend while a mutex or rwlock lock is active/
        );
    }
    expect_compile_ok(
        'fiber suspension is still allowed outside a lock',
        $HEADER . "my mutex \$mu = Brocken::mutex_create();\n"
            . "my \$f = Brocken::fiber_create(sub { return 0; });\n"
            . "Brocken::fiber_yield(0);\n"
            . "lock (\$mu) { }\n"
            . "Brocken::fiber_yield(0);\n"
            . "exit 0;\n"
    );
};

subtest 'mutex source lowers to distinct IR with a capability check and cleanup' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $src = $HEADER . <<'BROCKEN';
my mutex $mu = Brocken::mutex_create();
my i64 $counter = 0;
lock ($mu) {
    $counter = $counter + 1;
}
Brocken::mutex_acquire($mu);
Brocken::mutex_release($mu);
exit($counter == 1 ? 0 : 1);
BROCKEN
    my $text = Brocken->new( platform => $platform )->compile($src)->as_string;

    like( $text, qr/alloca ptr[^\n]*type="mutex"/, 'mutex variable keeps its source type in IR metadata' );
    like( $text, qr/\bmutex_create\b/, 'create has a distinct IR opcode' );
    like( $text, qr/mutex_acquire ptr /, 'acquire carries the typed handle' );
    like( $text, qr/mutex_release ptr /, 'release carries the typed handle' );
    like( $text, qr/and i64 %\d+, 128/, 'mutex operations check CAP_SHARED_MEMORY' );
    like( $text, qr/try_body_\d+:/, 'lock installs a hidden try body' );
    like( $text, qr/finally_\d+:/, 'lock installs a hidden finalizer' );
    my $releases = () = $text =~ /mutex_release ptr /g;
    cmp_ok( $releases, '>=', 2, 'the lock finalizer and explicit release both emit cleanup' );
};

subtest 'mutex IR builders derive from MutexOp and render distinctly' => sub {
    my $b   = Brocken::Lindsay::IR::Builder->new();
    my $ptr = Brocken::Lindsay::IR::Type::ptr();
    my $i64 = Brocken::Lindsay::IR::Type::i64();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i64 );
    $b->position_at_end( $main->append_block('entry') );
    my $handle = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );

    my $create  = $b->build_mutex_create( '%mu', 1, 1 );
    my $acquire = $b->build_mutex_acquire( $handle, 2, 2 );
    my $release = $b->build_mutex_release( $handle, 3, 3 );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

    for my $inst ( $create, $acquire, $release ) {
        ok( $inst->isa('Brocken::Lindsay::IR::Instruction::MutexOp'), $inst->opcode . ' derives from MutexOp' );
    }
    is( $create->type->as_string, 'ptr', 'create yields a pointer handle' );
    like( $create->render,  qr/%mu = mutex_create/,        'create renders its result' );
    like( $acquire->render, qr/mutex_acquire ptr 0/,       'acquire renders its operand' );
    like( $release->render, qr/mutex_release ptr 0/,       'release renders its operand' );
};

subtest 'Wasm rejects mutex source calls and hand-built IR' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    for my $name (qw[mutex_create mutex_acquire mutex_release]) {
        my $src = $HEADER . "my \$p = Brocken::mutex_create();\n";
        $src .= "Brocken::$name(\$p);\n" if $name ne 'mutex_create';
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, "Wasm rejects $name" );
        like( $@, $WASM_DIAG, "$name uses the exact shared-memory diagnostic prefix" );
    }
    {
        my $src = $HEADER . "my \$p = Brocken::Runtime::ffi_malloc(64);\n"
            . "lock (\$p) { }\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, 'Wasm rejects lock' );
        like( $@, $WASM_DIAG, 'lock uses the exact shared-memory diagnostic prefix' );
    }
    {
        my $src = $HEADER . "my mutex \$mu;\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, 'Wasm rejects the mutex source type' );
        like( $@, $WASM_TYPE_DIAG, 'mutex type uses the shared-memory type diagnostic' );
    }

    my $zero = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
    my @cases = (
        [ 'mutex_create',  sub { shift->build_mutex_create( '%mu', 4, 1 ) }, qr/line 4, col 1, %mu/ ],
        [ 'mutex_acquire', sub { shift->build_mutex_acquire( $zero, 5, 2 ) }, qr/line 5, col 2/ ],
        [ 'mutex_release', sub { shift->build_mutex_release( $zero, 6, 3 ) }, qr/line 6, col 3/ ],
    );
    for my $case (@cases) {
        my ( $label, $build, $where ) = @$case;
        my $err = wasm_lower_error($build);
        like( $err, $WASM_DIAG, "Wasm rejects hand-built $label IR with the shared-memory prefix" );
        like( $err, $where, "hand-built $label IR keeps its source location in the diagnostic" );
    }
};

subtest 'all native backends lower mutex IR to platform primitives' => sub {
    my @cases = (
        [ x86_64  => 'x86_64-unknown-linux-gnu',  'Brocken::Jenny::Lowerer::X86_64',
            'pthread_mutex_init', 'pthread_mutex_lock', 'pthread_mutex_unlock' ],
        [ x86_64_windows => 'x86_64-pc-windows-msvc', 'Brocken::Jenny::Lowerer::X86_64',
            undef, 'AcquireSRWLockExclusive', 'ReleaseSRWLockExclusive' ],
        [ aarch64 => 'aarch64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::ARM64',
            'pthread_mutex_init', 'pthread_mutex_lock', 'pthread_mutex_unlock' ],
        [ riscv64 => 'riscv64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::RISCV64',
            'pthread_mutex_init', 'pthread_mutex_lock', 'pthread_mutex_unlock' ],
    );
    for my $case (@cases) {
        my ( $label, $triple, $class, $init, $lock, $unlock ) = @$case;
        my $b = Brocken::Lindsay::IR::Builder->new();
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        my $func = Brocken::Lindsay::IR::Function->new( name => 'probe', return_type => $i64 );
        $b->position_at_end( $func->append_block('entry') );
        my $mu = $b->build_mutex_create( '%mu', 1, 1 );
        $b->build_mutex_acquire( $mu, 2, 2 );
        $b->build_mutex_release( $mu, 3, 3 );
        $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

        my $platform = Brocken::Katsuro::Platform::parse($triple);
        my $lowerer  = $class->new( platform => $platform );
        my @comments = map { mir_comments($_) } map { $lowerer->lower($_) } ( $func );
        ok( grep( { /mutex_create: malloc/ } @comments ), "$label allocates mutex storage" );
        ok( !grep( { /mutex_create: bump_alloc/ } @comments ), "$label keeps mutex storage on malloc" );
        if ( defined $init ) {
            ok( grep( { /\Q$init\E arg/ } @comments ), "$label calls $init" );
        }
        else {
            ok( !grep( { /pthread_mutex_init/ } @comments ), "$label uses the zero-initialized SRWLOCK" );
        }
        ok( grep( { /\Q$lock\E arg/ } @comments ),   "$label calls $lock" );
        ok( grep( { /\Q$unlock\E arg/ } @comments ), "$label calls $unlock" );
    }
};

subtest 'the shared-runtime ABI is not changed by mutexes' => sub {
    require Brocken::Jenny::Codegen;
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( { /thread|shared_heap|atomic|mutex/ } @$exports ), 'mutex helpers remain client-owned' );
};

subtest 'mutex intrinsics run on the host' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'create/acquire/release round-trip', basename => 'mutex_round_trip', targets => [ [ 'host', undef ] ] );
my mutex $mu = Brocken::mutex_create();
Brocken::mutex_acquire($mu);
Brocken::mutex_release($mu);
exit 0;
BROCKEN
    }
};

subtest 'lock releases on normal exit, return, loop exit, and exception' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 4 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'lock releases after a normal body', basename => 'mutex_lock_normal', targets => [ [ 'host', undef ] ] );
my mutex $mu = Brocken::mutex_create();
my i64 $counter = 0;
lock ($mu) {
    $counter = $counter + 1;
}
Brocken::mutex_acquire($mu);
Brocken::mutex_release($mu);
exit( $counter == 1 ? 0 : 1 );
BROCKEN

        answers( $HEADER . <<'BROCKEN', 0, 'lock releases after return', basename => 'mutex_lock_return', targets => [ [ 'host', undef ] ] );
sub grab(mutex $mu) :returns(i64) {
    lock ($mu) {
        return 11;
    }
    return 0;
}
my mutex $mu = Brocken::mutex_create();
my i64 $got = grab($mu);
Brocken::mutex_acquire($mu);
Brocken::mutex_release($mu);
exit( $got == 11 ? 0 : 1 );
BROCKEN

        answers( $HEADER . <<'BROCKEN', 0, 'lock releases after last', basename => 'mutex_lock_last', targets => [ [ 'host', undef ] ] );
my mutex $mu = Brocken::mutex_create();
my i64 $i = 0;
while ($i < 3) {
    $i = $i + 1;
    lock ($mu) {
        last;
    }
}
Brocken::mutex_acquire($mu);
Brocken::mutex_release($mu);
exit 0;
BROCKEN

        answers( $HEADER . <<'BROCKEN', 0, 'lock releases during exception unwind', basename => 'mutex_lock_throw', targets => [ [ 'host', undef ] ] );
my mutex $mu = Brocken::mutex_create();
my i64 $caught = 0;
try {
    lock ($mu) {
        throw 9;
    }
}
catch ($ignored) {
    $caught = 1;
}
Brocken::mutex_acquire($mu);
Brocken::mutex_release($mu);
exit( $caught == 1 ? 0 : 1 );
BROCKEN
    }
};

subtest 'mutex serializes a shared counter across threads' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'workers increment a shared counter under one mutex', basename => 'mutex_counter', targets => [ [ 'host', undef ] ] );
my mutex $mu = Brocken::mutex_create();
my Atomic<i64> $counter = Brocken::Runtime::ffi_malloc(8);
Brocken::atomic_store($counter, 0, 'relaxed');
sub worker(mutex $mu, Atomic<i64> $counter) :returns(i64) {
    lock ($mu) {
        my i64 $value = Brocken::atomic_load($counter, 'acquire');
        Brocken::atomic_store($counter, $value + 1, 'release');
    }
    return 0;
}
my thread $a = Brocken::thread_create(worker, $mu, $counter);
my thread $b = Brocken::thread_create(worker, $mu, $counter);
Brocken::thread_join($a);
Brocken::thread_join($b);
my i64 $final = Brocken::atomic_load($counter, 'acquire');
exit( $final == 2 ? 0 : 1 );
BROCKEN
    }
};

done_testing;
