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

my $HANDLE_DIAG    = qr/Brocken::(?:semaphore_wait|semaphore_post|permit) expects a typed semaphore handle/;
my $WASM_DIAG      = qr/^Shared-memory threads are not supported on Wasm targets at /;
my $WASM_TYPE_DIAG = qr/^Shared-memory thread types are not supported on Wasm targets \('semaphore'\)/;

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
    return 'shared-memory semaphores run only on native x86-64 hosts'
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

subtest 'semaphore type and intrinsics are feature-gated' => sub {
    expect_compile_error(
        'semaphore type without the shared-thread feature',
        "use feature 'brocken_native_types';\nmy semaphore \$s;\n",
        qr/Expected variable name after 'my'/
    );
    expect_compile_error(
        'permit without the shared-thread feature',
        "my \$s;\npermit (\$s) { }\n",
        qr/permit requires use feature 'brocken_shared_threads'/
    );
    for my $name (qw[semaphore_create semaphore_wait semaphore_post]) {
        my $args = $name eq 'semaphore_create' ? '1' : '$p';
        expect_compile_error(
            "$name without the shared-thread feature",
            "use feature 'brocken_native_types';\nmy ptr \$p;\n"
                . "Brocken::$name($args);\n",
            qr/Brocken::$name requires use feature 'brocken_shared_threads'/
        );
    }
    expect_compile_ok(
        'typed semaphore creation under the feature gate',
        $HEADER . "my semaphore \$s = Brocken::semaphore_create(1);\nexit 0;\n"
    );
};

subtest 'semaphore handles and counts are statically checked' => sub {
    expect_compile_error(
        'const semaphore is forbidden',
        $HEADER . "const semaphore \$s = 1;\n",
        qr/const \$s cannot hold a raw semaphore value/
    );
    expect_compile_error(
        'wait rejects an untyped pointer',
        $HEADER . "my ptr \$p = Brocken::Runtime::ffi_malloc(144);\n"
            . "Brocken::semaphore_wait(\$p);\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'post rejects a shared cell',
        $HEADER . "my shared \$s = Brocken::Runtime::ffi_malloc(144);\n"
            . "Brocken::semaphore_post(\$s);\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'permit rejects a dynamic value',
        $HEADER . "my \$s = 7;\npermit (\$s) { }\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'create rejects a missing count',
        $HEADER . "my semaphore \$s = Brocken::semaphore_create();\n",
        qr/Brocken::semaphore_create expects one count/
    );
    expect_compile_error(
        'create rejects extra arguments',
        $HEADER . "my semaphore \$s = Brocken::semaphore_create(1, 2);\n",
        qr/Brocken::semaphore_create expects one count/
    );
    expect_compile_error(
        'create rejects a non-integer count',
        $HEADER . "my semaphore \$s = Brocken::semaphore_create(\"x\");\n",
        qr/Brocken::semaphore_create expects a 64-bit-or-narrow integer count/
    );
    expect_compile_error(
        'create rejects a negative constant count',
        $HEADER . "my semaphore \$s = Brocken::semaphore_create(-1);\n",
        qr/Brocken::semaphore_create initial permits cannot be negative/
    );
    expect_compile_error(
        'wait rejects extra arguments',
        $HEADER . "my semaphore \$s = Brocken::semaphore_create(1);\n"
            . "Brocken::semaphore_wait(\$s, 1);\n",
        qr/Brocken::semaphore_wait expects one semaphore handle/
    );
    expect_compile_error(
        'managed values cannot be assigned to a semaphore slot',
        $HEADER . "my \$box = 7;\nmy semaphore \$s = \$box;\n",
        qr/Brocken::shared storage cannot hold a managed box, object, or aggregate/
    );
};

subtest 'permit rejects fiber suspension while a permit is held' => sub {
    for my $op (qw[fiber_yield fiber_call fiber_await]) {
        my $arg = $op eq 'fiber_yield' ? '0' : '$f';
        expect_compile_error(
            "$op inside permit",
            $HEADER . "my semaphore \$s = Brocken::semaphore_create(1);\n"
                . "my \$f = Brocken::fiber_create(sub { return 0; });\n"
                . "permit (\$s) { Brocken::$op($arg); }\n",
            qr/^$op cannot suspend while a semaphore permit is active/
        );
    }
    expect_compile_ok(
        'fiber suspension is still allowed outside permit',
        $HEADER . "my semaphore \$s = Brocken::semaphore_create(1);\n"
            . "my \$f = Brocken::fiber_create(sub { return 0; });\n"
            . "Brocken::fiber_yield(0);\n"
            . "permit (\$s) { }\n"
            . "Brocken::fiber_yield(0);\n"
            . "exit 0;\n"
    );
};

subtest 'semaphore source lowers to distinct IR with a capability check and cleanup' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $src = $HEADER . <<'BROCKEN';
my semaphore $s = Brocken::semaphore_create(1);
my i64 $counter = 0;
permit ($s) {
    $counter = $counter + 1;
}
Brocken::semaphore_wait($s);
Brocken::semaphore_post($s);
exit($counter == 1 ? 0 : 1);
BROCKEN
    my $text = Brocken->new( platform => $platform )->compile($src)->as_string;

    like( $text, qr/alloca ptr[^\n]*type="semaphore"/, 'semaphore variable keeps its source type in IR metadata' );
    like( $text, qr/\bsemaphore_create\b/, 'create has a distinct IR opcode' );
    like( $text, qr/semaphore_wait ptr /, 'wait carries the typed handle' );
    like( $text, qr/semaphore_post ptr /, 'post carries the typed handle' );
    like( $text, qr/and i64 %\d+, 128/, 'semaphore operations check CAP_SHARED_MEMORY' );
    like( $text, qr/try_body_\d+:/, 'permit installs a hidden try body' );
    like( $text, qr/finally_\d+:/, 'permit installs a hidden finalizer' );
    my $waits = () = $text =~ /semaphore_wait ptr /g;
    cmp_ok( $waits, '>=', 2, 'the permit prologue and explicit wait both wait on the handle' );
    my $posts = () = $text =~ /semaphore_post ptr /g;
    cmp_ok( $posts, '>=', 2, 'the permit finalizer and explicit post both post to the handle' );
};

subtest 'semaphore IR builders derive from SemaphoreOp and render distinctly' => sub {
    my $b   = Brocken::Lindsay::IR::Builder->new();
    my $ptr = Brocken::Lindsay::IR::Type::ptr();
    my $i64 = Brocken::Lindsay::IR::Type::i64();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i64 );
    $b->position_at_end( $main->append_block('entry') );
    my $handle = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
    my $one    = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 );

    my $create = $b->build_semaphore_create( $one, '%s', 1, 1 );
    my $wait   = $b->build_semaphore_wait( $handle, 2, 2 );
    my $post   = $b->build_semaphore_post( $handle, 3, 3 );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

    for my $inst ( $create, $wait, $post ) {
        ok( $inst->isa('Brocken::Lindsay::IR::Instruction::SemaphoreOp'), $inst->opcode . ' derives from SemaphoreOp' );
    }
    is( $create->type->as_string, 'ptr',  'create yields a pointer handle' );
    is( $wait->type->as_string,   'void', 'wait yields no value' );
    is( $post->type->as_string,   'void', 'post yields no value' );
    like( $create->render, qr/%s = semaphore_create i64 1/, 'create renders its count' );
    like( $wait->render,   qr/semaphore_wait ptr 0/,         'wait renders its operand' );
    like( $post->render,   qr/semaphore_post ptr 0/,         'post renders its operand' );
};

subtest 'Wasm rejects semaphore source calls and hand-built IR' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    {
        my $src = $HEADER . "my \$s = Brocken::semaphore_create(1);\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, 'Wasm rejects semaphore_create' );
        like( $@, $WASM_DIAG, 'semaphore_create uses the exact shared-memory diagnostic prefix' );
    }
    {
        my $src = $HEADER . "my semaphore \$s;\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, 'Wasm rejects the semaphore source type' );
        like( $@, $WASM_TYPE_DIAG, 'semaphore type uses the shared-memory type diagnostic' );
    }
    {
        my $src = $HEADER . "my \$s = Brocken::Runtime::ffi_malloc(144);\npermit (\$s) { }\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, 'Wasm rejects the permit scope' );
        like( $@, $WASM_DIAG, 'permit uses the exact shared-memory diagnostic prefix' );
    }

    my $zero = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
    my $one  = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 );
    my @cases = (
        [ 'semaphore_create', sub { shift->build_semaphore_create( $one, '%s', 4, 1 ) }, qr/line 4, col 1, %s/ ],
        [ 'semaphore_wait',   sub { shift->build_semaphore_wait( $zero, 5, 2 ) },        qr/line 5, col 2/ ],
        [ 'semaphore_post',   sub { shift->build_semaphore_post( $zero, 6, 3 ) },        qr/line 6, col 3/ ],
    );
    for my $case (@cases) {
        my ( $label, $build, $where ) = @$case;
        my $err = wasm_lower_error($build);
        like( $err, $WASM_DIAG, "Wasm rejects hand-built $label IR with the shared-memory prefix" );
        like( $err, $where, "hand-built $label IR keeps its source location in the diagnostic" );
    }
};

subtest 'all native backends lower semaphore IR to platform primitives' => sub {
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
        my $one = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 );
        my $s   = $b->build_semaphore_create( $one, '%s', 1, 1 );
        $b->build_semaphore_wait( $s, 2, 2 );
        $b->build_semaphore_post( $s, 3, 3 );
        $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

        my $platform = Brocken::Katsuro::Platform::parse($triple);
        my $lowerer  = $class->new( platform => $platform );
        my @mir      = map { $lowerer->lower($_) } ($func);
        my @comments = map { mir_comments($_) } @mir;
        ok( grep( { /semaphore_create: bump_alloc/ } @comments ), "$label allocates semaphore storage from the shared arena" );
        ok( !grep( { /semaphore_create: malloc/ } @comments ), "$label does not malloc semaphore storage" );
        ok( !grep( { /sem_(?:init|wait|post)|CreateSemaphore/ } @comments ),
            "$label uses no unavailable native semaphore primitive" );
        if ($posix) {
            ok( grep( { /semaphore_create pthread_mutex_init arg0/ } @comments ), "$label initializes a mutex" );
            ok( grep( { /semaphore_create pthread_cond_init arg0/ } @comments ),  "$label initializes a condvar" );
            ok( grep( { /semaphore_wait pthread_mutex_lock arg0/ } @comments ),   "$label locks the count" );
            ok( grep( { /semaphore wait pthread_cond_wait arg0/ } @comments ), "$label waits for a permit" );
            ok( grep( { /semaphore post .*pthread_cond_signal arg0/ } @comments ), "$label signals a posted permit" );
        }
        else {
            ok( grep( { /semaphore_create InitializeConditionVariable arg0/ } @comments ), "$label initializes a Windows condvar" );
            ok( grep( { /semaphore_wait AcquireSRWLockExclusive arg0/ } @comments ),       "$label locks the count" );
            ok( grep( { /semaphore wait SleepConditionVariableSRW arg0/ } @comments ), "$label waits for a permit" );
            ok( grep( { /semaphore post .*WakeConditionVariable arg0/ } @comments ),     "$label signals a posted permit" );
        }
    }
};

subtest 'the shared-runtime ABI is not changed by semaphore objects' => sub {
    require Brocken::Jenny::Codegen;
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( { /thread|shared_heap|atomic|mutex|semaphore/ } @$exports ),
        'semaphore helpers remain client-owned' );
};

subtest 'permit consumes one permit and returns it on scope exit' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'a permit scope waits, runs, and posts', basename => 'semaphore_permit', targets => [ [ 'host', undef ] ] );
my semaphore $s = Brocken::semaphore_create(1);
my i64 $x = 0;
permit ($s) {
    $x = $x + 1;
}
Brocken::semaphore_wait($s);
Brocken::semaphore_post($s);
exit( $x == 1 ? 0 : 1 );
BROCKEN
    }
};

subtest 'a producer post releases a waiting permit' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'a waiting permit sees a producer post', basename => 'semaphore_producer', targets => [ [ 'host', undef ] ] );
my semaphore $s = Brocken::semaphore_create(0);
my i64 $ran = 0;
sub producer(semaphore $s) :returns(i64) {
    Brocken::thread_sleep(5);
    Brocken::semaphore_post($s);
    return 0;
}
my thread $t = Brocken::thread_create(producer, $s);
permit ($s) {
    $ran = 1;
}
Brocken::thread_join($t);
exit( $ran == 1 ? 0 : 1 );
BROCKEN
    }
};

subtest 'a thrown permit scope posts before propagating the exception' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'the permit finalizer posts and the throw escapes', basename => 'semaphore_throw', targets => [ [ 'host', undef ] ] );
my semaphore $s = Brocken::semaphore_create(1);
my i64 $caught = 0;
try {
    permit ($s) {
        throw 'boom';
    }
} catch ($e) {
    $caught = $caught + 1;
}
Brocken::semaphore_wait($s);
Brocken::semaphore_post($s);
exit( $caught == 1 ? 0 : 1 );
BROCKEN
    }
};

done_testing;
