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

my $HANDLE_DIAG    = qr/Brocken::(?:once_enter|once_finish|once) expects a typed once handle/;
my $WASM_DIAG      = qr/^Shared-memory threads are not supported on Wasm targets at /;
my $WASM_TYPE_DIAG = qr/^Shared-memory thread types are not supported on Wasm targets \('once'\)/;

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
    return 'shared-memory once objects run only on native x86-64 hosts'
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

subtest 'once type and intrinsics are feature-gated' => sub {
    expect_compile_error(
        'once type without the shared-thread feature',
        "use feature 'brocken_native_types';\nmy once \$o;\n",
        qr/Expected variable name after 'my'/
    );
    expect_compile_error(
        'once scope without the shared-thread feature',
        "my \$o;\nonce (\$o) { }\n",
        qr/once requires use feature 'brocken_shared_threads'/
    );
    for my $name (qw[once_create once_enter once_finish]) {
        my $args = $name eq 'once_create' ? '' : $name eq 'once_enter' ? '$p' : '$p, 1';
        expect_compile_error(
            "$name without the shared-thread feature",
            "use feature 'brocken_native_types';\nmy ptr \$p;\n"
                . "Brocken::$name($args);\n",
            qr/Brocken::$name requires use feature 'brocken_shared_threads'/
        );
    }
    expect_compile_ok(
        'typed once creation under the feature gate',
        $HEADER . "my once \$o = Brocken::once_create();\nexit 0;\n"
    );
};

subtest 'once handles and statuses are statically checked' => sub {
    expect_compile_error(
        'const once is forbidden',
        $HEADER . "const once \$o = 1;\n",
        qr/const \$o cannot hold a raw once value/
    );
    expect_compile_error(
        'enter rejects an untyped pointer',
        $HEADER . "my ptr \$p = Brocken::Runtime::ffi_malloc(144);\n"
            . "Brocken::once_enter(\$p);\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'finish rejects a shared cell',
        $HEADER . "my shared \$s = Brocken::Runtime::ffi_malloc(144);\n"
            . "Brocken::once_finish(\$s, 1);\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'once scope rejects a dynamic value',
        $HEADER . "my \$o = 7;\nonce (\$o) { }\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'once_create rejects arguments',
        $HEADER . "my once \$o = Brocken::once_create(1);\n",
        qr/Brocken::once_create expects no arguments/
    );
    expect_compile_error(
        'enter rejects extra arguments',
        $HEADER . "my once \$o = Brocken::once_create();\n"
            . "Brocken::once_enter(\$o, 1);\n",
        qr/Brocken::once_enter expects one once handle/
    );
    expect_compile_error(
        'finish rejects a missing status',
        $HEADER . "my once \$o = Brocken::once_create();\n"
            . "Brocken::once_finish(\$o);\n",
        qr/Brocken::once_finish expects 2 arguments/
    );
    expect_compile_error(
        'finish rejects a non-integer status',
        $HEADER . "my once \$o = Brocken::once_create();\n"
            . "Brocken::once_finish(\$o, \"x\");\n",
        qr/Brocken::once_finish status must be a 64-bit-or-narrow integer/
    );
    expect_compile_error(
        'managed values cannot be assigned to an once slot',
        $HEADER . "my \$box = 7;\nmy once \$o = \$box;\n",
        qr/Brocken::shared storage cannot hold a managed box, object, or aggregate/
    );
};

subtest 'once rejects fiber suspension while initialization is active' => sub {
    for my $op (qw[fiber_yield fiber_call fiber_await]) {
        my $arg = $op eq 'fiber_yield' ? '0' : '$f';
        expect_compile_error(
            "$op inside once",
            $HEADER . "my once \$o = Brocken::once_create();\n"
                . "my \$f = Brocken::fiber_create(sub { return 0; });\n"
                . "once (\$o) { Brocken::$op($arg); }\n",
            qr/^$op cannot suspend while a once initialization is active/
        );
    }
    expect_compile_ok(
        'fiber suspension is still allowed outside once',
        $HEADER . "my once \$o = Brocken::once_create();\n"
            . "my \$f = Brocken::fiber_create(sub { return 0; });\n"
            . "Brocken::fiber_yield(0);\n"
            . "once (\$o) { }\n"
            . "Brocken::fiber_yield(0);\n"
            . "exit 0;\n"
    );
};

subtest 'once source lowers to distinct IR with a claim and cleanup' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $src = $HEADER . <<'BROCKEN';
my once $o = Brocken::once_create();
my i64 $counter = 0;
once ($o) {
    $counter = $counter + 1;
}
exit($counter == 1 ? 0 : 1);
BROCKEN
    my $text = Brocken->new( platform => $platform )->compile($src)->as_string;

    like( $text, qr/alloca ptr[^\n]*type="once"/, 'once variable keeps its source type in IR metadata' );
    like( $text, qr/\bonce_create\b/, 'create has a distinct IR opcode' );
    like( $text, qr/once_enter ptr /, 'enter carries the typed handle' );
    like( $text, qr/once_finish ptr /, 'finish publishes through the typed handle' );
    like( $text, qr/and i64 %\d+, 128/, 'once operations check CAP_SHARED_MEMORY' );
    like( $text, qr/try_body_\d+:/, 'once installs a hidden try body' );
    like( $text, qr/finally_\d+:/, 'once installs a hidden finalizer' );
    like( $text, qr/__bkn_once_status_0/, 'once claim token is kept in a hidden local' );
};

subtest 'once IR builders derive from OnceOp and render distinctly' => sub {
    my $b   = Brocken::Lindsay::IR::Builder->new();
    my $ptr = Brocken::Lindsay::IR::Type::ptr();
    my $i64 = Brocken::Lindsay::IR::Type::i64();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i64 );
    $b->position_at_end( $main->append_block('entry') );
    my $handle = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
    my $one    = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 );

    my $create = $b->build_once_create( '%o', 1, 1 );
    my $enter  = $b->build_once_enter( $handle, '%claim', 2, 2 );
    my $finish = $b->build_once_finish( $handle, $one, 3, 3 );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

    for my $inst ( $create, $enter, $finish ) {
        ok( $inst->isa('Brocken::Lindsay::IR::Instruction::OnceOp'), $inst->opcode . ' derives from OnceOp' );
    }
    is( $create->type->as_string, 'ptr',  'create yields a pointer handle' );
    is( $enter->type->as_string,  'i64',  'enter yields a claim token' );
    is( $finish->type->as_string, 'void', 'finish yields no value' );
    like( $create->render, qr/%o = once_create/,                 'create renders its result' );
    like( $enter->render,  qr/%claim = once_enter ptr 0/,        'enter renders its operand' );
    like( $finish->render, qr/once_finish ptr 0, i64 1/,         'finish renders handle and status' );
};

subtest 'Wasm rejects once source calls and hand-built IR' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    {
        my $src = $HEADER . "my \$o = Brocken::once_create();\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, 'Wasm rejects once_create' );
        like( $@, $WASM_DIAG, 'once_create uses the exact shared-memory diagnostic prefix' );
    }
    {
        my $src = $HEADER . "my once \$o;\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, 'Wasm rejects the once source type' );
        like( $@, $WASM_TYPE_DIAG, 'once type uses the shared-memory type diagnostic' );
    }
    {
        my $src = $HEADER . "my \$o = Brocken::Runtime::ffi_malloc(144);\nonce (\$o) { }\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, 'Wasm rejects the once scope' );
        like( $@, $WASM_DIAG, 'once scope uses the exact shared-memory diagnostic prefix' );
    }

    my $zero = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
    my $one  = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 );
    my @cases = (
        [ 'once_create', sub { shift->build_once_create( '%o', 4, 1 ) },               qr/line 4, col 1, %o/ ],
        [ 'once_enter',  sub { shift->build_once_enter( $zero, '%c', 5, 2 ) },         qr/line 5, col 2/ ],
        [ 'once_finish', sub { shift->build_once_finish( $zero, $one, 6, 3 ) },        qr/line 6, col 3/ ],
    );
    for my $case (@cases) {
        my ( $label, $build, $where ) = @$case;
        my $err = wasm_lower_error($build);
        like( $err, $WASM_DIAG, "Wasm rejects hand-built $label IR with the shared-memory prefix" );
        like( $err, $where, "hand-built $label IR keeps its source location in the diagnostic" );
    }
};

subtest 'all native backends lower once IR to platform primitives' => sub {
    my @cases = (
        [ linux_x86_64  => 'x86_64-unknown-linux-gnu',  'Brocken::Jenny::Lowerer::X86_64',  1 ],
        [ windows_x64   => 'x86_64-pc-windows-msvc',    'Brocken::Jenny::Lowerer::X86_64',  0 ],
        [ macos_x64     => 'x86_64-apple-darwin',       'Brocken::Jenny::Lowerer::X86_64',  1 ],
        [ linux_aarch64 => 'aarch64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::ARM64',   1 ],
        [ linux_riscv64 => 'riscv64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::RISCV64', 1 ],
    );
    for my $case (@cases) {
        my ( $label, $triple, $class, $posix ) = @$case;
        my $b = Brocken::Lindsay::IR::Builder->new();
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        my $func = Brocken::Lindsay::IR::Function->new( name => 'probe', return_type => $i64 );
        $b->position_at_end( $func->append_block('entry') );
        my $o    = $b->build_once_create( '%o', 1, 1 );
        my $one  = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 );
        $b->build_once_enter( $o, '%claim', 2, 2 );
        $b->build_once_finish( $o, $one, 3, 3 );
        $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

        my $platform = Brocken::Katsuro::Platform::parse($triple);
        my $lowerer  = $class->new( platform => $platform );
        my @mir      = map { $lowerer->lower($_) } ($func);
        my @comments = map { mir_comments($_) } @mir;
        ok( grep( { /once_create: bump_alloc/ } @comments ), "$label allocates once storage from the shared arena" );
        ok( !grep( { /once_create: malloc/ } @comments ), "$label does not malloc once storage" );
        ok( !grep( { /pthread_once|sem_(?:init|wait|post)/ } @comments ), "$label uses no unavailable native once primitive" );
        if ($posix) {
            ok( grep( { /once_create pthread_mutex_init arg0/ } @comments ), "$label initializes a mutex" );
            ok( grep( { /once_create pthread_cond_init arg0/ } @comments ),  "$label initializes a condvar" );
            ok( grep( { /once_enter pthread_mutex_lock arg0/ } @comments ),  "$label claims under the mutex" );
            ok( grep( { /once_enter once wait pthread_cond_wait arg0/ } @comments ), "$label waits on the condvar" );
            ok( grep( { /once_finish .*pthread_cond_broadcast arg0/ } @comments ), "$label broadcasts completion" );
        }
        else {
            ok( grep( { /once_create InitializeConditionVariable arg0/ } @comments ), "$label initializes a Windows condvar" );
            ok( grep( { /once_enter AcquireSRWLockExclusive arg0/ } @comments ),       "$label claims under a Windows SRW lock" );
            ok( grep( { /once_finish .*WakeAllConditionVariable arg0/ } @comments ),   "$label wakes Windows waiters" );
        }
    }
};

subtest 'the shared-runtime ABI is not changed by once objects' => sub {
    require Brocken::Jenny::Codegen;
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( { /thread|shared_heap|atomic|mutex|once/ } @$exports ), 'once helpers remain client-owned' );
};

subtest 'once runs its body once and skips waiters' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'only the claiming worker initializes', basename => 'once_claim', targets => [ [ 'host', undef ] ] );
my once $o = Brocken::once_create();
my Atomic<i64> $runs = Brocken::Runtime::ffi_malloc(8);
Brocken::atomic_store($runs, 0, 'relaxed');
sub worker(once $o, Atomic<i64> $runs, i64 $delay) :returns(i64) {
    if ($delay > 0) {
        Brocken::thread_sleep($delay);
    }
    once ($o) {
        Brocken::atomic_store($runs, Brocken::atomic_load($runs, 'acquire') + 1, 'release');
        Brocken::thread_sleep(5);
    }
    return Brocken::atomic_load($runs, 'acquire');
}
my thread $a = Brocken::thread_create(worker, $o, $runs, 0);
my thread $b = Brocken::thread_create(worker, $o, $runs, 5);
my thread $c = Brocken::thread_create(worker, $o, $runs, 10);
my i64 $ra = Brocken::thread_join($a);
my i64 $rb = Brocken::thread_join($b);
my i64 $rc = Brocken::thread_join($c);
exit( ( $ra == 1 && $rb == 1 && $rc == 1 ) ? 0 : 1 );
BROCKEN
    }
};

subtest 'a failed once resets and rethrows so a later caller retries' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'failure is observable and retryable', basename => 'once_retry', targets => [ [ 'host', undef ] ] );
my once $o = Brocken::once_create();
my i64 $attempts = 0;
my i64 $caught = 0;
try {
    once ($o) {
        $attempts = $attempts + 1;
        throw 'boom';
    }
} catch ($e) {
    $caught = $caught + 1;
}
once ($o) {
    $attempts = $attempts + 1;
}
exit( ( $attempts == 2 && $caught == 1 ) ? 0 : 1 );
BROCKEN
    }
};

done_testing;
