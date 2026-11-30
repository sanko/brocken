use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;
use Brocken::Katsuro::Platform;
use Brocken::Jenny::Codegen;
use Test2::Tools::Brocken qw[wasm_platform];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];
my $HANDOFF = <<'BROCKEN';
handoff (2, i64 $state = 7) {
    say($state + 1);
}
exit 0;
BROCKEN

sub run_source ( $label, $src, $want_exit, $want_stdout ) {
    my $brocken = Brocken->new;
    my $module  = eval { $brocken->compile($src) };
    if ($@) {
        fail("$label compiles");
        diag($@);
        return;
    }
    pass("$label compiles");
    my $funcs = $brocken->codegen->emit_functions( $module->functions );
    my $exe   = $brocken->tmpdir . '/guarded_handoff_' . $label . $brocken->ext;
    $brocken->linker->write_executable( $exe, $funcs, $brocken->platform );
    my $stdout = `$exe`;
    my $raw    = $?;
    $stdout =~ s/\r\n/\n/g;
    is( $raw & 127, 0,            "$label is not killed by a signal" );
    is( $raw >> 8,  $want_exit,   "$label exit code" );
    is( $stdout,    $want_stdout, "$label stdout" );
    unlink $exe if -e $exe;
    return;
}

sub expect_compile_error ( $label, $src, $pattern, %opts ) {
    my $brocken = $opts{platform} ? Brocken->new( platform => $opts{platform} ) : Brocken->new;
    my $ok      = eval { $brocken->compile($src); 1 };
    my $err     = $@;
    ok( !$ok, "$label is rejected" ) or diag($err);
    like( $err, $pattern, "$label has the expected diagnostic" );
    return;
}

sub skip_reason {
    my $host = Brocken->new->platform;
    return 'guarded handoff uses native isolate workers (not Solaris)' unless $host->is_native && $host->is_x64 && !$host->is_solaris;
    return undef;
}
subtest 'handoff evaluates one seed and copies it through a guarded channel' => sub {
    my $program = Brocken->new->parse($HANDOFF);
    is( $program->features->{'brocken_shared_threads'}, 1, 'generated internals opt into the shared-thread gate' );
    my ($scope) = grep {
        $_->isa('Brocken::Katsuro::AST::Stmt::Block') &&
            grep( { $_->isa('Brocken::Katsuro::AST::Stmt::TryCatch') } $_->statements->@* )
    } $program->statements->@*;
    ok( $scope, 'handoff is represented by a generated block' ) or return;
    my @statements = $scope->statements->@*;
    is( scalar @statements, 5, 'channel, guarded seed, two workers, and cleanup are emitted' );
    my $chan = $statements[0];
    ok( $chan->isa('Brocken::Katsuro::AST::Stmt::VarDecl'), 'a hidden channel is created' );
    is( $chan->name,                   '__bkn_handoff_chan_0', 'channel gets a stable hidden name' );
    is( $chan->type,                   'chan',                 'handoff carries state through a typed channel' );
    is( $chan->init->name,             'chan_create',          'the deep-copy channel path is used' );
    is( $chan->init->args->[0]->value, 2,                      'channel capacity matches the worker count' );
    my $guard = $statements[1];
    ok( $guard && $guard->isa('Brocken::Katsuro::AST::Stmt::Block'), 'the seed is copied under a parent guard' ) or return;
    my ( $lock_decl, $lock ) = $guard->statements->@*;
    ok( $lock_decl && $lock_decl->isa('Brocken::Katsuro::AST::Stmt::VarDecl'), 'guard declares a hidden mutex' );
    is( $lock_decl->type,       'mutex',        'hidden handle keeps the typed mutex spelling' );
    is( $lock_decl->init->name, 'mutex_create', 'hidden mutex is created by the existing intrinsic' );
    ok( $lock && $lock->isa('Brocken::Katsuro::AST::Stmt::Lock'), 'seed copies happen inside the lock' );
    is( $lock->mode, 'mutex', 'the guard uses exclusive mutex mode' );
    my @protected = $lock->body->statements->@*;
    my $seed      = $protected[0];
    ok( $seed && $seed->isa('Brocken::Katsuro::AST::Stmt::VarDecl'), 'the initializer is evaluated once' );
    is( $seed->name,            '__bkn_handoff_seed_0', 'seed gets a stable hidden name' );
    is( $seed->type,            'i64',                  'seed keeps the payload type' );
    is( 0 + $seed->init->value, 7,                      'seed preserves the initializer value' );
    my @sends = grep { $_->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && $_->name eq 'chan_send' } @protected;
    is( scalar @sends,              2,                      'one copy of the seed is sent per worker' );
    is( $sends[0]->args->[1]->name, '__bkn_handoff_seed_0', 'sends reuse the evaluated seed' );
    my @handles = grep { $_->isa('Brocken::Katsuro::AST::Stmt::VarDecl') && $_->name =~ /^__bkn_handoff_isolate_0_\d+$/ } @statements;
    is( scalar @handles,         2,                'one isolate worker is created per member' );
    is( $handles[0]->init->name, 'isolate_create', 'workers are share-nothing isolates' );
    my $cleanup = $statements[-1];
    ok( $cleanup->isa('Brocken::Katsuro::AST::Stmt::TryCatch'), 'joins and close live in hidden cleanup' );
    ok( !defined $cleanup->catch_body,                          'handoff cleanup has no catch body' );
    my @finally = $cleanup->finally_body->statements->@*;
    is( scalar @finally,   3,              'cleanup joins both workers and closes the channel' );
    is( $finally[0]->name, 'isolate_join', 'first worker is joined' );
    is( $finally[1]->name, 'isolate_join', 'second worker is joined' );
    is( $finally[2]->name, 'chan_close',   'channel is closed after the joins' );
};
subtest 'handoff generates a capture-free worker with an owned lexical payload' => sub {
    my $program = Brocken->new->parse($HANDOFF);
    my @workers = grep { $_->isa('Brocken::Katsuro::AST::Stmt::SubDecl') && $_->name =~ /^__bkn_handoff_worker_\d+$/ } $program->statements->@*;
    is( scalar @workers, 1, 'one static worker serves the whole group' ) or return;
    my $worker = $workers[0];
    is( scalar $worker->params->@*, 1,      'worker takes only the implicit channel' );
    is( $worker->params->[0]{type}, 'chan', 'channel arrives as a typed boundary argument' );
    is( $worker->return_type,       'i64',  'worker keeps the isolate ABI word' );
    my @body = $worker->body->statements->@*;
    ok( $body[0]->isa('Brocken::Katsuro::AST::Stmt::VarDecl'), 'worker receives before binding the payload' );
    is( $body[0]->name,       '__bkn_handoff_recv_0', 'receive uses a hidden local' );
    is( $body[0]->init->name, 'chan_recv',            'receive uses the deep-copy channel path' );
    ok( $body[1]->isa('Brocken::Katsuro::AST::Stmt::VarDecl'), 'received copy is bound to the source name' );
    is( $body[1]->name,       'state',                'payload keeps its source name in the worker' );
    is( $body[1]->type,       'i64',                  'payload keeps its scalar type' );
    is( $body[1]->init->name, '__bkn_handoff_recv_0', 'payload is initialized from the received copy' );
    ok( !grep( { $_->isa('Brocken::Katsuro::AST::Stmt::Lock') } @body ), 'worker does not request a shared-thread mutex' );
};
subtest 'handoff lowers to channel, isolate, and parent-guard IR with finally cleanup' => sub {
    my $text = Brocken->new->compile($HANDOFF)->as_string;
    like( $text, qr/chan_create i64 2\b/, 'channel capacity comes from the handoff count' );
    my $sends = () = $text =~ /chan_send ptr /g;
    is( $sends, 2, 'both copies are sent in IR' );
    my $creates = () = $text =~ /isolate_create \@__isolate_\d+/g;
    is( $creates, 2, 'both isolate workers are created' );
    like( $text, qr/chan_recv ptr /,                                       'worker receives the payload' );
    like( $text, qr/mutex_create\b/,                                       'parent guard creates its mutex' );
    like( $text, qr/mutex_acquire ptr /,                                   'parent guard acquires the mutex' );
    like( $text, qr/finally_\d+:.*?mutex_release ptr /s,                   'the parent mutex is released in a hidden finally' );
    like( $text, qr/finally_\d+:(?:(?!finally_\d+:).)*isolate_join i64 /s, 'joins live in a hidden finally' );
    like( $text, qr/finally_\d+:(?:(?!finally_\d+:).)*chan_close ptr /s,   'close lives in a hidden finally' );
    my ($worker_fn) = $text =~ /(define i64 \@__bkn_handoff_worker_0\(.*?\n\})/s;
    ok( defined $worker_fn, 'generated worker is emitted as a static function' ) or return;
    unlike( $worker_fn, qr/mutex_/, 'the isolate worker contains no shared-thread mutex' );
};
subtest 'handoff validates its header' => sub {
    expect_compile_error( 'missing type',        "handoff (\$state = 0) { }\nexit 0;\n",     qr/handoff requires an explicit scalar type/ );
    expect_compile_error( 'managed payload',     "handoff (Any \$state = 0) { }\nexit 0;\n", qr/handoff supports only immediate scalar types/ );
    expect_compile_error( 'missing initializer', "handoff (i64 \$state) { }\nexit 0;\n",     qr/Expected '=' initializer in handoff/ );
    expect_compile_error( 'non-scalar payload',  "handoff (i64 \@state = 0) { }\nexit 0;\n", qr/handoff expects a scalar variable/ );
    expect_compile_error( 'zero members', "handoff (0, i64 \$state = 0) { }\nexit 0;\n", qr/handoff expects a positive integer literal group size/ );
    expect_compile_error(
        'runtime member count',
        "my i64 \$n = 2;\nhandoff (\$n, i64 \$state = 0) { }\nexit 0;\n",
        qr/handoff requires an explicit scalar type/
    );
    expect_compile_error( 'oversized group', "handoff (65, i64 \$state = 0) { }\nexit 0;\n", qr/handoff count must not exceed 64/ );
};
subtest 'handoff payload stays lexical to the worker body' => sub {
    expect_compile_error(
        'read after the scope',
        "handoff (i64 \$state = 0) { }\nsay \$state;\nexit 0;\n",
        qr/Guarded variable '\$state' is only visible inside its guard block/
    );
    expect_compile_error(
        'shadowing an existing lexical',
        "my i64 \$state = 1;\nhandoff (i64 \$state = 2) { }\nexit 0;\n",
        qr/handoff payload '\$state' shadows an existing lexical/
    );
    expect_compile_error(
        'later declaration',
        "handoff (i64 \$state = 2) { }\nmy i64 \$state = 1;\nexit 0;\n",
        qr/Variable '\$state' shadows a guarded state payload/
    );
};
subtest 'Wasm rejects handoff through the parent mutex guard' => sub {
    expect_compile_error( 'handoff on Wasm', $HANDOFF, qr/Shared-memory thread types are not supported on Wasm targets/,
        platform => wasm_platform() );
};
subtest 'handoff adds no runtime exports or ABI churn' => sub {
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( {/thread|shared_heap|atomic|mutex|barrier/} @$exports ), 'handoff exports no concurrency helpers' );
};
subtest 'guarded state crosses into each worker and is used locally' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 4 if $why;
        run_source( 'guarded_handoff', $HANDOFF, 0, "8\n8\n" );
    }
};
done_testing;
