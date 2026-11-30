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

my $HANDLE_DIAG = qr/Brocken::(?:rwlock_create|rwlock_read_lock|rwlock_read_unlock|rwlock_write_lock|rwlock_write_unlock|read_lock|write_lock) expects a typed rwlock handle/;
my $WASM_DIAG   = qr/^Shared-memory threads are not supported on Wasm targets at /;
my $WASM_TYPE_DIAG = qr/^Shared-memory thread types are not supported on Wasm targets \('rwlock'\)/;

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
    return 'shared-memory rwlocks run only on native x86-64 hosts'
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

subtest 'rwlock type and intrinsics are feature-gated' => sub {
    expect_compile_error(
        'rwlock type without the shared-thread feature',
        "use feature 'brocken_native_types';\nmy rwlock \$rw;\n",
        qr/Expected variable name after 'my'/
    );
    for my $name (qw[rwlock_create rwlock_read_lock rwlock_read_unlock rwlock_write_lock rwlock_write_unlock]) {
        my $args = $name eq 'rwlock_create' ? '' : '$rw';
        expect_compile_error(
            "$name without the shared-thread feature",
            "my ptr \$rw;\nBrocken::$name($args);\n",
            qr/Brocken::$name requires use feature 'brocken_shared_threads'/
        );
    }
    for my $keyword (qw[read_lock write_lock]) {
        expect_compile_error(
            "$keyword without the shared-thread feature",
            "my ptr \$rw;\n$keyword (\$rw) { }\n",
            qr/$keyword requires use feature 'brocken_shared_threads'/
        );
    }
    expect_compile_ok(
        'typed rwlock creation under the feature gate',
        $HEADER . "my rwlock \$rw = Brocken::rwlock_create();\nexit 0;\n"
    );
};

subtest 'rwlock handles are typed and const declarations reject raw values' => sub {
    expect_compile_error(
        'const rwlock is forbidden',
        $HEADER . "const rwlock \$rw = 1;\n",
        qr/const \$rw cannot hold a raw rwlock value/
    );
    expect_compile_error(
        'read_lock rejects an untyped pointer',
        $HEADER . "my ptr \$p = Brocken::Runtime::ffi_malloc(128);\n"
            . "read_lock (\$p) { }\n",
        qr/Brocken::read_lock expects a typed rwlock handle/
    );
    expect_compile_error(
        'write_lock rejects a shared cell',
        $HEADER . "my shared \$s = Brocken::Runtime::ffi_malloc(128);\n"
            . "write_lock (\$s) { }\n",
        qr/Brocken::write_lock expects a typed rwlock handle/
    );
    expect_compile_error(
        'create rejects arguments',
        $HEADER . "my rwlock \$rw = Brocken::rwlock_create(1);\n",
        qr/Brocken::rwlock_create expects no arguments/
    );
    expect_compile_error(
        'read lock intrinsic rejects extra arguments',
        $HEADER . "my rwlock \$rw = Brocken::rwlock_create();\n"
            . "Brocken::rwlock_read_lock(\$rw, 1);\n",
        qr/Brocken::rwlock_read_lock expects one rwlock handle/
    );
    expect_compile_error(
        'write unlock rejects an untyped pointer',
        $HEADER . "my ptr \$p = Brocken::Runtime::ffi_malloc(64);\n"
            . "Brocken::rwlock_write_unlock(\$p);\n",
        $HANDLE_DIAG
    );
    expect_compile_error(
        'managed values cannot be assigned to a rwlock slot',
        $HEADER . "my \$box = 7;\nmy rwlock \$rw = \$box;\n",
        qr/Brocken::shared storage cannot hold a managed box, object, or aggregate/
    );
};

subtest 'scoped read and write locks reject fiber suspension' => sub {
    for my $keyword (qw[read_lock write_lock]) {
        for my $op (qw[fiber_yield fiber_call fiber_await]) {
            my $arg = $op eq 'fiber_yield' ? '0' : '$f';
            expect_compile_error(
                "$op inside $keyword",
                $HEADER . "my rwlock \$rw = Brocken::rwlock_create();\n"
                    . "my \$f = Brocken::fiber_create(sub { return 0; });\n"
                    . "$keyword (\$rw) { Brocken::$op($arg); }\n",
                qr/^$op cannot suspend while a mutex or rwlock lock is active/
            );
        }
    }
    expect_compile_ok(
        'fiber suspension is still allowed outside an rwlock scope',
        $HEADER . "my rwlock \$rw = Brocken::rwlock_create();\n"
            . "my \$f = Brocken::fiber_create(sub { return 0; });\n"
            . "Brocken::fiber_yield(0);\n"
            . "read_lock (\$rw) { }\n"
            . "write_lock (\$rw) { }\n"
            . "Brocken::fiber_yield(0);\n"
            . "exit 0;\n"
    );
};

subtest 'rwlock source lowers to distinct IR with capability checks and cleanup' => sub {
    my $platform = Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu');
    my $src = $HEADER . <<'BROCKEN';
my rwlock $rw = Brocken::rwlock_create();
read_lock ($rw) {
    my i64 $r = 1;
}
write_lock ($rw) {
    my i64 $w = 2;
}
Brocken::rwlock_read_lock($rw);
Brocken::rwlock_read_unlock($rw);
Brocken::rwlock_write_lock($rw);
Brocken::rwlock_write_unlock($rw);
exit 0;
BROCKEN
    my $text = Brocken->new( platform => $platform )->compile($src)->as_string;

    like( $text, qr/alloca ptr[^\n]*type="rwlock"/, 'rwlock variable keeps its source type in IR metadata' );
    like( $text, qr/\brwlock_create\b/,              'create has a distinct IR opcode' );
    like( $text, qr/rwlock_read_lock ptr /,          'read lock carries the typed handle' );
    like( $text, qr/rwlock_read_unlock ptr /,        'read unlock carries the typed handle' );
    like( $text, qr/rwlock_write_lock ptr /,         'write lock carries the typed handle' );
    like( $text, qr/rwlock_write_unlock ptr /,       'write unlock carries the typed handle' );
    my $checks = () = $text =~ /and i64 %\d+, 128/g;
    cmp_ok( $checks, '>=', 8, 'rwlock operations check CAP_SHARED_MEMORY' );
    like( $text, qr/try_body/,  'scoped locks install a hidden try body' );
    like( $text, qr/finally/,   'scoped locks install a hidden finalizer' );
    my $releases = () = $text =~ /rwlock_(?:read|write)_unlock ptr /g;
    cmp_ok( $releases, '>=', 4, 'acquires are paired with finalizer releases' );
};

subtest 'rwlock IR builders derive from RwLockOp and render distinctly' => sub {
    my $b   = Brocken::Lindsay::IR::Builder->new();
    my $ptr = Brocken::Lindsay::IR::Type::ptr();
    my $i64 = Brocken::Lindsay::IR::Type::i64();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i64 );
    $b->position_at_end( $main->append_block('entry') );
    my $handle = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );

    my $create = $b->build_rwlock_create( '%rw', 1, 1 );
    my $read   = $b->build_rwlock_read_lock( $handle, 2, 2 );
    my $reread = $b->build_rwlock_read_unlock( $handle, 3, 3 );
    my $write  = $b->build_rwlock_write_lock( $handle, 4, 4 );
    my $unwrite = $b->build_rwlock_write_unlock( $handle, 5, 5 );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

    for my $inst ( $create, $read, $reread, $write, $unwrite ) {
        ok( $inst->isa('Brocken::Lindsay::IR::Instruction::RwLockOp'), $inst->opcode . ' derives from RwLockOp' );
    }
    is( $create->type->as_string, 'ptr',  'create yields a pointer handle' );
    is( $read->type->as_string,   'void', 'read lock yields no value' );
    like( $create->render,   qr/%rw = rwlock_create/,              'create renders its result' );
    like( $read->render,     qr/rwlock_read_lock ptr 0/,            'read lock renders its operand' );
    like( $reread->render,   qr/rwlock_read_unlock ptr 0/,          'read unlock renders its operand' );
    like( $write->render,    qr/rwlock_write_lock ptr 0/,           'write lock renders its operand' );
    like( $unwrite->render,  qr/rwlock_write_unlock ptr 0/,         'write unlock renders its operand' );
};

subtest 'Wasm rejects rwlock source calls and hand-built IR' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    for my $name (qw[rwlock_create rwlock_read_lock rwlock_read_unlock rwlock_write_lock rwlock_write_unlock]) {
        my $src = $HEADER . "my \$rw = Brocken::rwlock_create();\n";
        $src .= "Brocken::$name(\$rw);\n" unless $name eq 'rwlock_create';
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, "Wasm rejects $name" );
        like( $@, $WASM_DIAG, "$name uses the exact shared-memory diagnostic prefix" );
    }
    for my $keyword (qw[read_lock write_lock]) {
        my $src = $HEADER . "my \$rw = Brocken::rwlock_create();\n$keyword (\$rw) { }\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, "Wasm rejects $keyword" );
        like( $@, $WASM_DIAG, "$keyword uses the exact shared-memory diagnostic prefix" );
    }
    {
        my $src = $HEADER . "my rwlock \$rw;\n";
        my $ok = eval { $brocken->compile($src); 1 };
        ok( !$ok, 'Wasm rejects the rwlock source type' );
        like( $@, $WASM_TYPE_DIAG, 'rwlock type uses the shared-memory type diagnostic' );
    }

    my $zero = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
    my @cases = (
        [ 'rwlock_create',        sub { shift->build_rwlock_create( '%rw', 4, 1 ) },      qr/line 4, col 1, %rw/ ],
        [ 'rwlock_read_lock',     sub { shift->build_rwlock_read_lock( $zero, 5, 2 ) },   qr/line 5, col 2/ ],
        [ 'rwlock_read_unlock',   sub { shift->build_rwlock_read_unlock( $zero, 6, 3 ) }, qr/line 6, col 3/ ],
        [ 'rwlock_write_lock',    sub { shift->build_rwlock_write_lock( $zero, 7, 4 ) },  qr/line 7, col 4/ ],
        [ 'rwlock_write_unlock',  sub { shift->build_rwlock_write_unlock( $zero, 8, 5 ) },qr/line 8, col 5/ ],
    );
    for my $case (@cases) {
        my ( $label, $build, $where ) = @$case;
        my $err = wasm_lower_error($build);
        like( $err, $WASM_DIAG, "Wasm rejects hand-built $label IR with the shared-memory prefix" );
        like( $err, $where, "hand-built $label IR keeps its source location in the diagnostic" );
    }
};

subtest 'all native backends lower rwlock IR to platform primitives' => sub {
    my @cases = (
        [ linux_x86_64 => 'x86_64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::X86_64', 0,
            'pthread_rwlock_init', 'pthread_rwlock_rdlock', 'pthread_rwlock_unlock', 'pthread_rwlock_wrlock' ],
        [ windows_x64 => 'x86_64-pc-windows-msvc', 'Brocken::Jenny::Lowerer::X86_64', 1,
            undef, 'AcquireSRWLockShared', 'ReleaseSRWLockShared', 'AcquireSRWLockExclusive' ],
        [ linux_aarch64 => 'aarch64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::ARM64', 0,
            'pthread_rwlock_init', 'pthread_rwlock_rdlock', 'pthread_rwlock_unlock', 'pthread_rwlock_wrlock' ],
        [ linux_riscv64 => 'riscv64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::RISCV64', 0,
            'pthread_rwlock_init', 'pthread_rwlock_rdlock', 'pthread_rwlock_unlock', 'pthread_rwlock_wrlock' ],
    );
    for my $case (@cases) {
        my ( $label, $triple, $class, $is_windows, $init, $read, $unread, $write ) = @$case;
        my $b = Brocken::Lindsay::IR::Builder->new();
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        my $func = Brocken::Lindsay::IR::Function->new( name => 'probe', return_type => $i64 );
        $b->position_at_end( $func->append_block('entry') );
        my $rw = $b->build_rwlock_create( '%rw', 1, 1 );
        $b->build_rwlock_read_lock( $rw, 2, 2 );
        $b->build_rwlock_read_unlock( $rw, 3, 3 );
        $b->build_rwlock_write_lock( $rw, 4, 4 );
        $b->build_rwlock_write_unlock( $rw, 5, 5 );
        $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );

        my $platform = Brocken::Katsuro::Platform::parse($triple);
        my $lowerer  = $class->new( platform => $platform );
        my @comments = map { mir_comments($_) } map { $lowerer->lower($_) } ( $func );
        ok( grep( { /rwlock_create: bump_alloc/ } @comments ), "$label allocates rwlock storage from the shared arena" );
        ok( !grep( { /rwlock_create: malloc/ } @comments ), "$label does not malloc rwlock storage" );
        ok( grep( { /rwlock_create\.rwlock\.zero\[0\]/ } @comments ), "$label zeroes rwlock storage" );
        if ($is_windows) {
            ok( !grep( { /pthread_rwlock_init/ } @comments ), "$label relies on SRWLOCK_INIT" );
        }
        else {
            ok( grep( { /\Q$init\E arg/ } @comments ), "$label calls $init" );
        }
        ok( grep( { /\Q$read\E arg/ } @comments ),  "$label calls $read" );
        ok( grep( { /\Q$unread\E arg/ } @comments ), "$label calls $unread" );
        ok( grep( { /\Q$write\E arg/ } @comments ), "$label calls $write" );
        my $unwrite = $is_windows ? 'ReleaseSRWLockExclusive' : 'pthread_rwlock_unlock';
        ok( grep( { /\Q$unwrite\E arg/ } @comments ), "$label calls $unwrite" );
    }
};

subtest 'the shared-runtime ABI is not changed by rwlocks' => sub {
    require Brocken::Jenny::Codegen;
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( { /thread|shared_heap|atomic|mutex|rwlock/ } @$exports ), 'rwlock helpers remain client-owned' );
};

subtest 'rwlock intrinsics run on the host' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'create/read/write round-trip', basename => 'rwlock_round_trip', targets => [ [ 'host', undef ] ] );
my rwlock $rw = Brocken::rwlock_create();
Brocken::rwlock_read_lock($rw);
Brocken::rwlock_read_unlock($rw);
Brocken::rwlock_write_lock($rw);
Brocken::rwlock_write_unlock($rw);
exit 0;
BROCKEN
    }
};

subtest 'scoped read/write locks release on every exit path' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 4 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'read lock releases after a normal body', basename => 'rwlock_read_normal', targets => [ [ 'host', undef ] ] );
my rwlock $rw = Brocken::rwlock_create();
my i64 $counter = 0;
read_lock ($rw) {
    $counter = $counter + 1;
}
write_lock ($rw) {
    $counter = $counter + 1;
}
exit( $counter == 2 ? 0 : 1 );
BROCKEN

        answers( $HEADER . <<'BROCKEN', 0, 'write lock releases after return', basename => 'rwlock_write_return', targets => [ [ 'host', undef ] ] );
sub grab(rwlock $rw) :returns(i64) {
    write_lock ($rw) {
        return 11;
    }
    return 0;
}
my rwlock $rw = Brocken::rwlock_create();
my i64 $got = grab($rw);
read_lock ($rw) { }
exit( $got == 11 ? 0 : 1 );
BROCKEN

        answers( $HEADER . <<'BROCKEN', 0, 'read lock releases after last', basename => 'rwlock_read_last', targets => [ [ 'host', undef ] ] );
my rwlock $rw = Brocken::rwlock_create();
my i64 $i = 0;
while ($i < 3) {
    $i = $i + 1;
    read_lock ($rw) {
        last;
    }
}
write_lock ($rw) { }
exit 0;
BROCKEN

        answers( $HEADER . <<'BROCKEN', 0, 'write lock releases during exception unwind', basename => 'rwlock_write_throw', targets => [ [ 'host', undef ] ] );
my rwlock $rw = Brocken::rwlock_create();
my i64 $caught = 0;
try {
    write_lock ($rw) {
        throw 9;
    }
}
catch ($ignored) {
    $caught = 1;
}
read_lock ($rw) { }
exit( $caught == 1 ? 0 : 1 );
BROCKEN
    }
};

subtest 'readers share the lock while a writer waits for them' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $HEADER . <<'BROCKEN', 0, 'two readers overlap before the writer runs', basename => 'rwlock_reader_writer', targets => [ [ 'host', undef ] ] );
my rwlock $rw = Brocken::rwlock_create();
my Atomic<i64> $state = Brocken::Runtime::ffi_malloc(8);
my Atomic<i64> $progress = Brocken::Runtime::ffi_malloc(8);
Brocken::atomic_store($state, 0, 'relaxed');
Brocken::atomic_store($progress, 0, 'relaxed');
sub reader(rwlock $rw, Atomic<i64> $state, Atomic<i64> $progress) :returns(i64) {
    read_lock ($rw) {
        Brocken::atomic_fetch_add($progress, 1, 'acq_rel');
        if (Brocken::atomic_load($progress, 'acquire') >= 2) {
            Brocken::atomic_fetch_add($progress, 65536, 'acq_rel');
        }
        my i64 $spins = 0;
        while (Brocken::atomic_load($progress, 'acquire') < 65536 && $spins < 500) {
            Brocken::thread_sleep(1);
            $spins = $spins + 1;
        }
        if (Brocken::atomic_load($progress, 'acquire') >= 65536) {
            Brocken::atomic_fetch_add($state, 10, 'acq_rel');
        }
        else {
            Brocken::atomic_fetch_add($state, 1, 'acq_rel');
        }
    }
    return 0;
}
sub writer(rwlock $rw, Atomic<i64> $state) :returns(i64) {
    write_lock ($rw) {
        Brocken::atomic_fetch_add($state, 100, 'acq_rel');
    }
    return 0;
}
my thread $a = Brocken::thread_create(reader, $rw, $state, $progress);
my thread $b = Brocken::thread_create(reader, $rw, $state, $progress);
my i64 $spins = 0;
while (Brocken::atomic_load($progress, 'acquire') < 65536 && $spins < 1000) {
    Brocken::thread_sleep(1);
    $spins = $spins + 1;
}
my thread $w = Brocken::thread_create(writer, $rw, $state);
Brocken::thread_join($a);
Brocken::thread_join($b);
Brocken::thread_join($w);
my i64 $final = Brocken::atomic_load($state, 'acquire');
exit($final == 120 ? 0 : 1);
BROCKEN
    }
};

done_testing;
