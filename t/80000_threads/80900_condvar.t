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

my $HANDLE_DIAG    = qr/Brocken::(?:condvar_create|condvar_wait|condvar_signal|condvar_broadcast|lock) expects a typed condvar handle/;
my $WAIT_MUTEX_DIAG = qr/Brocken::condvar_wait expects a typed mutex handle/;
my $WASM_DIAG      = qr/^Shared-memory threads are not supported on Wasm targets at /;
my $WASM_TYPE_DIAG = qr/^Shared-memory thread types are not supported on Wasm targets \('condvar'\)/;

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
    return 'shared-memory condvars run only on native x86-64 hosts'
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

subtest 'condvar type and intrinsics are feature-gated' => sub {
    expect_compile_error(
        'condvar type without the shared-thread feature',
        "use feature 'brocken_native_types';\nmy condvar \$cv;\n",
        qr/Expected variable name after 'my'/
    );
    for my $name (qw[condvar_create condvar_wait condvar_signal condvar_broadcast]) {
        my $args = $name eq 'condvar_create' ? '' : ( $name eq 'condvar_wait' ? '$p, $p' : '$p' );
        expect_compile_error(
            "$name without the shared-thread feature",
            "use feature 'brocken_native_types';\nmy ptr \$p;\n"
                . "Brocken::$name($args);\n",
            qr/Brocken::$name requires use feature 'brocken_shared_threads'/
        );
    }
    expect_compile_ok(
        'typed condvar creation under the feature gate',
        $HEADER . "my condvar \$cv = Brocken::condvar_create();\nexit 0;\n"
    );
    expect_compile_ok(
        'raw runtime cond intrinsics remain ungated',
        "my ptr \$p = Brocken::Runtime::ffi_malloc(128);\n"
            . "Brocken::cond_init(\$p);\nBrocken::cond_signal(\$p);\nBrocken::cond_broadcast(\$p);\nexit 0;\n"
    );
};

subtest 'condvar handles are typed and const declarations reject raw values' => sub {
    expect_compile_error(
        'const condvar is forbidden',
        $HEADER . "const condvar \$cv = 1;\n",
        qr/const \$cv cannot hold a raw condvar value/
    );
    expect_compile_error(
        'signal rejects an untyped pointer',
        $HEADER . "my ptr \$p = Brocken::Runtime::ffi_malloc(128);\n"
            . "Brocken::condvar_signal(\$p);\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'broadcast rejects a shared cell',
        $HEADER . "my shared \$s = Brocken::Runtime::ffi_malloc(128);\n"
            . "Brocken::condvar_broadcast(\$s);\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'create rejects arguments',
        $HEADER . "my condvar \$cv = Brocken::condvar_create(1);\n",
        qr/Brocken::condvar_create expects no arguments/
    );
    expect_compile_error(
        'signal rejects extra arguments',
        $HEADER . "my condvar \$cv = Brocken::condvar_create();\n"
            . "Brocken::condvar_signal(\$cv, 1);\n",
        qr/Brocken::condvar_signal expects one condvar handle/
    );
    expect_compile_error(
        'managed values cannot be assigned to a condvar slot',
        $HEADER . "my \$box = 7;\nmy condvar \$cv = \$box;\n",
        qr/Brocken::shared storage cannot hold a managed box, object, or aggregate/
    );
};

subtest 'condvar_wait requires the matching active lock handle' => sub {
    my $setup = $HEADER . "my condvar \$cv = Brocken::condvar_create();\n"
        . "my mutex \$mu = Brocken::mutex_create();\n"
        . "my mutex \$other = Brocken::mutex_create();\n"
        . "my rwlock \$rw = Brocken::rwlock_create();\n";
    expect_compile_error(
        'wait outside a lock',
        $setup . "Brocken::condvar_wait(\$cv, \$mu);\n",
        qr/Brocken::condvar_wait requires an active lock scope/
    );
    expect_compile_error(
        'wait rejects an untyped mutex operand',
        $setup . "my ptr \$p = Brocken::Runtime::ffi_malloc(64);\n"
            . "lock (\$mu) { Brocken::condvar_wait(\$cv, \$p); }\n",
        $WAIT_MUTEX_DIAG
    );
    expect_compile_error(
        'wait rejects a different mutex while a lock is active',
        $setup . "lock (\$other) { Brocken::condvar_wait(\$cv, \$mu); }\n",
        qr/Brocken::condvar_wait mutex must be the active lock handle/
    );
    expect_compile_error(
        'wait rejects the lock mutex when another mutex is named',
        $setup . "lock (\$mu) { Brocken::condvar_wait(\$cv, \$other); }\n",
        qr/Brocken::condvar_wait mutex must be the active lock handle/
    );
    for my $keyword (qw[read_lock write_lock]) {
        expect_compile_error(
            "wait rejects a $keyword scope",
            $setup . "$keyword (\$rw) { Brocken::condvar_wait(\$cv, \$mu); }\n",
            qr/Brocken::condvar_wait requires a mutex lock scope/
        );
    }
    expect_compile_ok(
        'wait accepts the matching lock mutex',
        $setup . "lock (\$mu) { Brocken::condvar_wait(\$cv, \$mu); }\nexit 0;\n"
    );
};

subtest 'condvar source lowers to distinct IR with capability checks' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $src = $HEADER . <<'BROCKEN';
my condvar $cv = Brocken::condvar_create();
my mutex $mu = Brocken::mutex_create();
lock ($mu) {
    Brocken::condvar_wait($cv, $mu);
}
Brocken::condvar_signal($cv);
Brocken::condvar_broadcast($cv);
exit 0;
BROCKEN
    my $text = Brocken->new( platform => $platform )->compile($src)->as_string;

    like( $text, qr/alloca ptr[^\n]*type="condvar"/, 'condvar variable keeps its source type in IR metadata' );
    like( $text, qr/\bcondvar_create\b/, 'create has a distinct IR opcode' );
    like( $text, qr/condvar_wait ptr /, 'wait carries the typed condvar handle' );
    like( $text, qr/condvar_signal ptr /, 'signal carries the typed condvar handle' );
    like( $text, qr/condvar_broadcast ptr /, 'broadcast carries the typed condvar handle' );
    my $checks = () = $text =~ /and i64 %\d+, 128/g;
    cmp_ok( $checks, '>=', 4, 'condvar operations check CAP_SHARED_MEMORY' );
};

subtest 'condvar IR builders derive from CondvarOp and render distinctly' => sub {
    my $b   = Brocken::Lindsay::IR::Builder->new();
    my $ptr = Brocken::Lindsay::IR::Type::ptr();
    my $i64 = Brocken::Lindsay::IR::Type::i64();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i64 );
    $b->position_at_end( $main->append_block('entry') );
    my $handle = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );

    my $create    = $b->build_condvar_create( '%cv', 1, 1 );
    my $wait      = $b->build_condvar_wait( $handle, $handle, 2, 2 );
    my $signal    = $b->build_condvar_signal( $handle, 3, 3 );
    my $broadcast = $b->build_condvar_broadcast( $handle, 4, 4 );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

    for my $inst ( $create, $wait, $signal, $broadcast ) {
        ok( $inst->isa('Brocken::Lindsay::IR::Instruction::CondvarOp'), $inst->opcode . ' derives from CondvarOp' );
    }
    is( $create->type->as_string, 'ptr', 'create yields a pointer handle' );
    is( $wait->type->as_string, 'void', 'wait yields no value' );
    like( $create->render,    qr/%cv = condvar_create/,        'create renders its result' );
    like( $wait->render,      qr/condvar_wait ptr 0, ptr 0/,   'wait renders both handles' );
    like( $signal->render,    qr/condvar_signal ptr 0/,        'signal renders its operand' );
    like( $broadcast->render, qr/condvar_broadcast ptr 0/,     'broadcast renders its operand' );
};

subtest 'Wasm rejects condvar source calls and hand-built IR' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    for my $name (qw[condvar_create condvar_wait condvar_signal condvar_broadcast]) {
        my $src = $HEADER . "my \$cv = Brocken::condvar_create();\n";
        if ( $name eq 'condvar_wait' ) {
            $src .= "my \$mu = Brocken::mutex_create();\nBrocken::$name(\$cv, \$mu);\n";
        }
        elsif ( $name ne 'condvar_create' ) {
            $src .= "Brocken::$name(\$cv);\n";
        }
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, "Wasm rejects $name" );
        like( $@, $WASM_DIAG, "$name uses the exact shared-memory diagnostic prefix" );
    }
    {
        my $src = $HEADER . "my condvar \$cv;\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, 'Wasm rejects the condvar source type' );
        like( $@, $WASM_TYPE_DIAG, 'condvar type uses the shared-memory type diagnostic' );
    }

    my $zero = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
    my @cases = (
        [ 'condvar_create',    sub { shift->build_condvar_create( '%cv', 4, 1 ) },            qr/line 4, col 1, %cv/ ],
        [ 'condvar_wait',      sub { shift->build_condvar_wait( $zero, $zero, 5, 2 ) },        qr/line 5, col 2/ ],
        [ 'condvar_signal',    sub { shift->build_condvar_signal( $zero, 6, 3 ) },             qr/line 6, col 3/ ],
        [ 'condvar_broadcast', sub { shift->build_condvar_broadcast( $zero, 7, 4 ) },          qr/line 7, col 4/ ],
    );
    for my $case (@cases) {
        my ( $label, $build, $where ) = @$case;
        my $err = wasm_lower_error($build);
        like( $err, $WASM_DIAG, "Wasm rejects hand-built $label IR with the shared-memory prefix" );
        like( $err, $where, "hand-built $label IR keeps its source location in the diagnostic" );
    }
};

subtest 'all native backends lower condvar IR to platform primitives' => sub {
    my @cases = (
        [ x86_64 => 'x86_64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::X86_64',
            'pthread_cond_init', 'pthread_cond_wait', 'pthread_cond_signal', 'pthread_cond_broadcast' ],
        [ x86_64_windows => 'x86_64-pc-windows-msvc', 'Brocken::Jenny::Lowerer::X86_64',
            'InitializeConditionVariable', 'SleepConditionVariableSRW', 'WakeConditionVariable', 'WakeAllConditionVariable' ],
        [ aarch64 => 'aarch64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::ARM64',
            'pthread_cond_init', 'pthread_cond_wait', 'pthread_cond_signal', 'pthread_cond_broadcast' ],
        [ riscv64 => 'riscv64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::RISCV64',
            'pthread_cond_init', 'pthread_cond_wait', 'pthread_cond_signal', 'pthread_cond_broadcast' ],
    );
    for my $case (@cases) {
        my ( $label, $triple, $class, $init, $wait, $signal, $broadcast ) = @$case;
        my $b = Brocken::Lindsay::IR::Builder->new();
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        my $func = Brocken::Lindsay::IR::Function->new( name => 'probe', return_type => $i64 );
        $b->position_at_end( $func->append_block('entry') );
        my $cv = $b->build_condvar_create( '%cv', 1, 1 );
        $b->build_condvar_wait( $cv, $cv, 2, 2 );
        $b->build_condvar_signal( $cv, 3, 3 );
        $b->build_condvar_broadcast( $cv, 4, 4 );
        $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

        my $platform = Brocken::Katsuro::Platform::parse($triple);
        my $lowerer  = $class->new( platform => $platform );
        my @comments = map { mir_comments($_) } map { $lowerer->lower($_) } ( $func );
        ok( grep( { /condvar_create: bump_alloc/ } @comments ), "$label allocates condvar storage from the shared arena" );
        ok( !grep( { /condvar_create: malloc/ } @comments ), "$label does not malloc condvar storage" );
        ok( grep( { /\Q$init\E arg/ } @comments ),         "$label calls $init" );
        ok( grep( { /\Q$wait\E arg/ } @comments ),         "$label calls $wait" );
        ok( grep( { /\Q$signal\E arg/ } @comments ),       "$label calls $signal" );
        ok( grep( { /\Q$broadcast\E arg/ } @comments ),    "$label calls $broadcast" );
    }
};

subtest 'the shared-runtime ABI is not changed by condvars' => sub {
    require Brocken::Jenny::Codegen;
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( { /thread|shared_heap|atomic|mutex|condvar/ } @$exports ), 'condvar helpers remain client-owned' );
};

subtest 'condvar intrinsics run on the host' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'create/signal/broadcast round-trip', basename => 'condvar_round_trip', targets => [ [ 'host', undef ] ] );
my condvar $cv = Brocken::condvar_create();
Brocken::condvar_signal($cv);
Brocken::condvar_broadcast($cv);
exit 0;
BROCKEN
    }
};

subtest 'condvar_wait wakes a producer consumer pair' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'wait wakes after a release-store and signal', basename => 'condvar_signal', targets => [ [ 'host', undef ] ] );
my condvar $cv = Brocken::condvar_create();
my mutex $mu = Brocken::mutex_create();
my Atomic<i64> $ready = Brocken::Runtime::ffi_malloc(8);
Brocken::atomic_store($ready, 0, 'relaxed');
sub consumer(condvar $cv, mutex $mu, Atomic<i64> $ready) :returns(i64) {
    lock ($mu) {
        while (Brocken::atomic_load($ready, 'acquire') == 0) {
            Brocken::condvar_wait($cv, $mu);
        }
    }
    return 0;
}
sub producer(condvar $cv, mutex $mu, Atomic<i64> $ready) :returns(i64) {
    lock ($mu) {
        Brocken::atomic_store($ready, 1, 'release');
        Brocken::condvar_signal($cv);
    }
    return 0;
}
my thread $c = Brocken::thread_create(consumer, $cv, $mu, $ready);
Brocken::thread_sleep(10);
my thread $p = Brocken::thread_create(producer, $cv, $mu, $ready);
Brocken::thread_join($c);
Brocken::thread_join($p);
my i64 $final = Brocken::atomic_load($ready, 'acquire');
exit($final == 1 ? 0 : 1);
BROCKEN
    }
};

subtest 'condvar_broadcast wakes all waiters' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'broadcast wakes both waiters', basename => 'condvar_broadcast', targets => [ [ 'host', undef ] ] );
my condvar $cv = Brocken::condvar_create();
my mutex $mu = Brocken::mutex_create();
my Atomic<i64> $state = Brocken::Runtime::ffi_malloc(8);
Brocken::atomic_store($state, 0, 'relaxed');
sub waiter(condvar $cv, mutex $mu, Atomic<i64> $state) :returns(i64) {
    lock ($mu) {
        while (Brocken::atomic_load($state, 'acquire') == 0) {
            Brocken::condvar_wait($cv, $mu);
        }
        Brocken::atomic_fetch_add($state, 2, 'acq_rel');
    }
    return 0;
}
sub publisher(condvar $cv, mutex $mu, Atomic<i64> $state) :returns(i64) {
    lock ($mu) {
        Brocken::atomic_store($state, 1, 'release');
        Brocken::condvar_broadcast($cv);
    }
    return 0;
}
my thread $a = Brocken::thread_create(waiter, $cv, $mu, $state);
my thread $b = Brocken::thread_create(waiter, $cv, $mu, $state);
Brocken::thread_sleep(10);
my thread $p = Brocken::thread_create(publisher, $cv, $mu, $state);
Brocken::thread_join($a);
Brocken::thread_join($b);
Brocken::thread_join($p);
my i64 $final = Brocken::atomic_load($state, 'acquire');
exit($final == 5 ? 0 : 1);
BROCKEN
    }
};

done_testing;
