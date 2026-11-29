use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;
use Brocken::Katsuro::Platform;
use Brocken::Jenny::Codegen;
use Test2::Tools::Brocken qw[answers wasm_platform];

no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

my $GUARD = <<'BROCKEN';
my i64 $result = -1;
guard (i64 $state = 7) {
    $state = $state + 1;
    $result = $state;
}
exit($result == 8 ? 0 : 1);
BROCKEN

sub expect_compile_error ( $label, $src, $pattern, %opts ) {
    my $brocken = $opts{platform} ? Brocken->new( platform => $opts{platform} ) : Brocken->new;
    my $ok  = eval { $brocken->compile($src); 1 };
    my $err = $@;
    ok( !$ok, "$label is rejected" ) or diag($err);
    like( $err, $pattern, "$label has the expected diagnostic" );
    return;
}

sub skip_reason {
    my $host = Brocken->new->platform;
    return 'guarded state uses native mutexes (not Solaris)'
        unless $host->is_native && $host->is_x64 && !$host->is_solaris;
    return undef;
}

subtest 'guard lowers to a hidden mutex and a lock-scoped payload' => sub {
    my $program = Brocken->new->parse($GUARD);
    my ($block) = grep {
        $_->isa('Brocken::Katsuro::AST::Stmt::Block')
            && grep( {
                $_->isa('Brocken::Katsuro::AST::Stmt::VarDecl')
                    && $_->name eq '__bkn_guard_lock_0'
            } $_->statements->@* )
    } $program->statements->@*;
    ok( $block, 'guard is represented by a generated block' ) or return;
    is( $program->features->{'brocken_shared_threads'}, 1, 'generated internals opt into the shared-thread gate' );

    my ($handle_decl, $lock) = $block->statements->@*;
    ok( $handle_decl && $handle_decl->isa('Brocken::Katsuro::AST::Stmt::VarDecl'), 'hidden lock handle is declared' )
        or return;
    is( $handle_decl->type, 'mutex', 'hidden handle keeps the typed mutex spelling' );
    ok( $handle_decl->init->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall'), 'hidden handle has a generated initializer' );
    is( $handle_decl->init->name, 'mutex_create', 'hidden handle is created by mutex_create' );

    ok( $lock && $lock->isa('Brocken::Katsuro::AST::Stmt::Lock'), 'payload body is wrapped in a lock node' ) or return;
    is( $lock->mode, 'mutex', 'the generated lock uses the exclusive mutex mode' );
    ok( $lock->expr->isa('Brocken::Katsuro::AST::Expr::Var'), 'lock takes a named handle' );
    is( $lock->expr->name, '__bkn_guard_lock_0', 'lock uses the hidden handle' );

    my ($state_decl) = $lock->body->statements->@*;
    ok( $state_decl && $state_decl->isa('Brocken::Katsuro::AST::Stmt::VarDecl'), 'payload is bound inside the lock' )
        or return;
    is( $state_decl->name, 'state', 'payload keeps its source name inside the block' );
    is( $state_decl->type, 'i64', 'payload keeps its declared scalar type' );
    ok( $state_decl->init->isa('Brocken::Katsuro::AST::Expr::Const'), 'payload initializer is preserved' );
    is( 0 + $state_decl->init->value, 7, 'payload initializer keeps its value' );
    is( scalar $lock->body->statements->@*, 3, 'the user body follows the generated payload declaration' );
};

subtest 'guard emits typed mutex IR with finally cleanup' => sub {
    my $text = Brocken->new->compile($GUARD)->as_string;
    like( $text, qr/alloca ptr[^\n]*type="mutex"/, 'hidden handle keeps its type in IR metadata' );
    like( $text, qr/mutex_create/, 'hidden handle is created in IR' );
    like( $text, qr/mutex_acquire ptr /, 'the payload body is acquired under the hidden mutex' );
    like( $text, qr/finally_\d+:.*?mutex_release ptr /s, 'release lives in the existing finally path' );
};

subtest 'guard validates its header' => sub {
    expect_compile_error(
        'missing type',
        "guard (\$state = 0) { }\nexit 0;\n",
        qr/guard requires an explicit scalar type/
    );
    expect_compile_error(
        'managed payload',
        "guard (Any \$state = 0) { }\nexit 0;\n",
        qr/guard supports only immediate scalar types/
    );
    expect_compile_error(
        'missing initializer',
        "guard (i64 \$state) { }\nexit 0;\n",
        qr/Expected '=' initializer in guard/
    );
    expect_compile_error(
        'non-scalar payload',
        "guard (i64 \@state = 0) { }\nexit 0;\n",
        qr/guard expects a scalar variable/
    );
};

subtest 'guard payload cannot escape its block or shadow an outer lexical' => sub {
    expect_compile_error(
        'read after the block',
        "guard (i64 \$state = 0) { }\nsay \$state;\nexit 0;\n",
        qr/Guarded variable '\$state' is only visible inside its guard block/
    );
    expect_compile_error(
        'shadowing an existing lexical',
        "my i64 \$state = 1;\nguard (i64 \$state = 2) { }\nexit 0;\n",
        qr/guard payload '\$state' shadows an existing lexical/
    );
    expect_compile_error(
        'later declaration',
        "guard (i64 \$state = 2) { }\nmy i64 \$state = 1;\nexit 0;\n",
        qr/Variable '\$state' shadows a guarded state payload/
    );
};

subtest 'guard rejects fiber suspension while the payload is locked' => sub {
    for my $op (qw[fiber_yield fiber_call fiber_await]) {
        my $arg = $op eq 'fiber_yield' ? '0' : '$f';
        expect_compile_error(
            "$op inside guard",
            "my \$f = Brocken::fiber_create(sub { return 0; });\n"
                . "guard (i64 \$state = 0) { Brocken::$op($arg); }\nexit 0;\n",
            qr/cannot suspend while a mutex or rwlock lock is active/
        );
    }
};

subtest 'Wasm rejects guarded state through the shared-thread guard' => sub {
    expect_compile_error(
        'guard on Wasm',
        $GUARD,
        qr/Shared-memory thread types are not supported on Wasm targets/,
        platform => wasm_platform()
    );
};

subtest 'guard adds no runtime exports or ABI churn' => sub {
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( { /thread|shared_heap|atomic|mutex|barrier/ } @$exports ), 'guard exports no concurrency helpers' );
};

subtest 'guarded payload is readable inside the scope and the program works without a feature gate' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $GUARD, 0, 'the guard body runs and its payload stays local', basename => 'guarded_state',
            targets => [ [ 'host', undef ] ] );
    }
};

done_testing;
