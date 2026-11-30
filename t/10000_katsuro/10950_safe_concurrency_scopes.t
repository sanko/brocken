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
my $PARALLEL = <<'BROCKEN';
parallel (3) {
    rendezvous();
}
exit 0;
BROCKEN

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
    return 'structured parallel rendezvous runs only on native x86-64 hosts (not Solaris)'
        unless $host->is_native && $host->is_x64 && !$host->is_solaris;
    return undef;
}
subtest 'channel scope installs a finally close' => sub {
    my $src = <<'BROCKEN';
my chan $c = Brocken::chan_create(2);
channel ($c) {
    Brocken::chan_send($c, 7);
}
exit 0;
BROCKEN
    my $program = Brocken->new->parse($src);
    my ($block) = grep {
        $_->isa('Brocken::Katsuro::AST::Stmt::Block') &&
            grep( { $_->isa('Brocken::Katsuro::AST::Stmt::TryCatch') } $_->statements->@* )
    } $program->statements->@*;
    ok( $block, 'channel scope is represented by a generated block' ) or return;
    my ( $snapshot, $scope ) = $block->statements->@*;
    ok( $snapshot && $snapshot->isa('Brocken::Katsuro::AST::Stmt::VarDecl'), 'handle is snapshotted before the body' ) or return;
    is( $snapshot->name, '__bkn_channel_scope_0', 'snapshot gets a stable hidden name' );
    ok( $snapshot->init->isa('Brocken::Katsuro::AST::Expr::Var'), 'snapshot copies the named handle' );
    is( $snapshot->init->name, 'c', 'snapshot copies the scoped channel' );
    ok( $scope && $scope->isa('Brocken::Katsuro::AST::Stmt::TryCatch'), 'cleanup uses the existing try/finally form' ) or return;
    ok( !defined $scope->catch_body,                                    'channel scope has no catch body' );
    ok( !defined $scope->catch_var,                                     'channel scope has no catch variable' );
    my $finally = $scope->finally_body;
    my $close   = $finally->statements->[0];
    ok( $close && $close->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall'), 'finally holds one intrinsic call' ) or return;
    is( $close->name, 'chan_close', 'finally closes the channel' );
    ok( $close->args->[0]->isa('Brocken::Katsuro::AST::Expr::Var'), 'close takes the named handle' );
    is( $close->args->[0]->name, '__bkn_channel_scope_0', 'finally closes the snapshot, not a reassigned local' );
    my $text = Brocken->new->compile($src)->as_string;
    like( $text, qr/finally_\d+:\s+(?:[^\n]*\n)*?\s*chan_close ptr /, 'close survives into IR finally' );
    my ($entry) = $text =~ /(define i64 \@_BROCKEN_ENTRY.*?\n\})/s;
    ok( defined $entry, 'entry function exists' ) or return;
    like( $entry, qr/\bchan_send\b/, 'channel body is still lowered inside the scope' );
};
subtest 'channel scope rejects expressions that could be evaluated twice' => sub {
    expect_compile_error( 'non-variable handle', "channel (Brocken::chan_create(1)) { }\n", qr/channel expects a simple scalar handle/ );
};
subtest 'parallel derives barrier membership from its worker count' => sub {
    my $program = Brocken->new->parse($PARALLEL);
    my @workers = grep { $_->isa('Brocken::Katsuro::AST::Stmt::SubDecl') && $_->name =~ /^__bkn_parallel_worker_\d+$/ } $program->statements->@*;
    is( scalar @workers,                                1, 'one static worker sub is generated for the group body' ) or return;
    is( $program->features->{'brocken_shared_threads'}, 1, 'the safe construct opts its internals into the gate' );
    my $worker = $workers[0];
    is( $worker->params->[0]{name}, '__bkn_parallel_barrier_0', 'worker receives the implicit barrier' );
    is( $worker->params->[0]{type}, 'barrier',                  'implicit barrier keeps its source type' );
    is( $worker->return_type,       'i64',                      'worker returns the static thread ABI word' );
    my $text = Brocken->new->compile($PARALLEL)->as_string;
    like( $text, qr/alloca ptr[^\n]*type="barrier"/, 'implicit barrier keeps its type in IR metadata' );
    like( $text, qr/barrier_create i64 3\b/,         'barrier count comes from the parallel group size' );
    my $creates = () = $text =~ /thread_create \@__thread_\d+\(ptr /g;
    is( $creates, 3, 'every group member gets a worker' );
    like(
        $text,
        qr/define i64 \@__bkn_parallel_worker_0\(ptr %__heap_base, i64 %__want, ptr %__bkn_parallel_barrier_0\)/,
        'generated worker has one typed barrier parameter'
    );
    like( $text, qr/barrier_wait ptr /, 'rendezvous lowers to the implicit barrier wait' );
    my $joins = () = $text =~ /thread_join ptr /g;
    cmp_ok( $joins, '>=', 3, 'all three handles are joined in the structured scope' );
    like( $text, qr/finally_\d+:.*?thread_join ptr /s, 'joins live in the hidden finally' );
};
subtest 'parallel counts are validated at parse time' => sub {
    expect_compile_error( 'zero members',  "parallel (0) { }\nexit 0;\n",                    qr/parallel expects a positive integer literal count/ );
    expect_compile_error( 'runtime count', "my i64 \$n = 2;\nparallel (\$n) { }\nexit 0;\n", qr/parallel expects a positive integer literal count/ );
    expect_compile_error( 'oversized group',            "parallel (65) { }\nexit 0;\n",      qr/parallel count must not exceed 64/ );
    expect_compile_error( 'rendezvous outside a group', "rendezvous();\n",                   qr/rendezvous requires a parallel scope/ );
};
subtest 'raw barrier primitives still require the advanced shared-thread gate' => sub {
    expect_compile_error( 'raw barrier type', "my barrier \$bar;\n", qr/Expected variable name after 'my'/ );
    expect_compile_error(
        'raw barrier_create',
        "my ptr \$bar = Brocken::barrier_create(2);\n",
        qr/Brocken::barrier_create requires use feature 'brocken_shared_threads'/
    );
};
subtest 'Wasm rejects structured parallelism through the shared-thread guard' => sub {
    expect_compile_error(
        'parallel on Wasm',
        $PARALLEL,
        qr/Shared-memory thread types are not supported on Wasm targets/,
        platform => wasm_platform()
    );
};
subtest 'the safe tier adds no runtime exports or ABI churn' => sub {
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( {/thread|shared_heap|atomic|mutex|barrier/} @$exports ), 'safe scopes export no concurrency helpers' );
};
subtest 'structured rendezvous completes without manual barrier counts' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 1 if $why;
        answers( $PARALLEL, 0, 'all workers rendezvous and are joined', basename => 'safe_parallel_rendezvous', targets => [ [ 'host', undef ] ] );
    }
};
done_testing;
