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
my $CANCEL_AST = <<'BROCKEN';
cancellation ($token) {
    parallel (2) { }
}
exit 0;
BROCKEN
my $CANCEL_LOOP = <<'BROCKEN';
cancellation ($token) {
    parallel (2) {
        cancel();
        my i64 $i = 0;
        while ($i < 100000) {
            $i = $i + 1;
        }
    }
}
say("done");
exit 0;
BROCKEN
my $CANCEL_CALL = <<'BROCKEN';
sub bad() {
    say("bad");
    return 0;
}
cancellation ($token) {
    parallel (1) {
        cancel();
        bad();
    }
}
say("done");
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
    my $exe   = $brocken->tmpdir . '/structured_cancel_' . $label . $brocken->ext;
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
    return 'structured cancellation uses native shared threads (not Solaris)' unless $host->is_native && $host->is_x64 && !$host->is_solaris;
    return undef;
}
subtest 'cancellation creates a typed atomic token and scope markers' => sub {
    my $program = Brocken->new->parse($CANCEL_AST);
    is( $program->features->{'brocken_shared_threads'}, 1, 'generated internals opt into the shared-thread gate' );
    my ($scope) = grep {
        $_->isa('Brocken::Katsuro::AST::Stmt::Block') &&
            grep( { $_->isa('Brocken::Katsuro::AST::Stmt::VarDecl') && $_->type eq 'Atomic<i64>' } $_->statements->@* )
    } $program->statements->@*;
    ok( $scope, 'cancellation is represented by a generated block' ) or return;
    my @statements = $scope->statements->@*;
    is( scalar @statements, 4, 'token declaration, enter marker, body, and leave marker are emitted' );
    my $decl = $statements[0];
    ok( $decl->isa('Brocken::Katsuro::AST::Stmt::VarDecl'), 'the token is a lexical declaration' );
    is( $decl->name,       'token',                 'the source name is bound to the token' );
    is( $decl->type,       'Atomic<i64>',           'the token is a typed atomic cell' );
    is( $decl->init->name, '__cancel_token_create', 'the token uses an internal allocator intrinsic' );

    for my $index ( 1, 3 ) {
        ok( $statements[$index]->isa('Brocken::Katsuro::AST::Stmt::Block'), "marker $index is a generated block" );
        my ($marker) = $statements[$index]->statements->@*;
        ok( $marker->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall'), "marker $index is an intrinsic" );
    }
    is( $statements[1]->statements->[0]->name, '__cancel_scope_enter', 'body pushes the active token' );
    is( $statements[3]->statements->[0]->name, '__cancel_scope_leave', 'body pops the active token' );
    ok( $statements[2]->isa('Brocken::Katsuro::AST::Stmt::Block'), 'the original body stays a block' );
};
subtest 'cancellation flows into parallel workers but not isolates' => sub {
    my $program = Brocken->new->parse($CANCEL_AST);
    my @workers = grep { $_->isa('Brocken::Katsuro::AST::Stmt::SubDecl') && $_->name =~ /^__bkn_parallel_worker_\d+$/ } $program->statements->@*;
    is( scalar @workers, 1, 'one static worker serves the group' ) or return;
    my $worker = $workers[0];
    is( scalar $worker->params->@*, 2,             'the worker receives the barrier and the cancellation token' );
    is( $worker->params->[1]{type}, 'Atomic<i64>', 'the token crosses as a typed boundary argument' );
    is( $worker->params->[1]{name}, 'token',       'the worker sees the source token name' );
    my @body = $worker->body->statements->@*;
    is( scalar @body,   3,                      'worker body has enter, leave, and return around the empty user body' );
    is( $body[0]->name, '__cancel_scope_enter', 'worker installs its token before user statements' );
    is( $body[1]->name, '__cancel_scope_leave', 'worker removes its token after user statements' );
    ok( $body[2]->isa('Brocken::Katsuro::AST::Stmt::Return'), 'worker still returns the thread ABI word' );
};
subtest 'cancellation lowers to atomic safepoints with cooperative exit' => sub {
    my $text = Brocken->new->compile($CANCEL_LOOP)->as_string;
    like( $text, qr/atomic_store_i64 release,.*i64 1\b/s, 'cancel publishes the token with release order' );
    my $loads = () = $text =~ /atomic_load_i64 acquire/g;
    ok( $loads >= 1, 'safepoints acquire the token' );
    like( $text, qr/br i1 .*label %cancel_exit_\d+/,                                   'a requested token branches to a cooperative exit' );
    like( $text, qr/atomic_load_i64 acquire(?:(?!thread_create).)*?thread_create \@/s, 'thread creation checks the token before spawning a worker' );
    like( $text, qr/cancel_exit_\d+:(?:(?!cancel_exit_\d+:).)*store i64 7, ptr /s,     'the cooperative exit records ERR_CANCELLED' );
    like( $text, qr/cancel_exit_\d+:\n(?:\s+[^\n]*\n)*?\s+br label %entry_fuel_exit_\d+/, 'the cooperative exit reuses the ordinary function exit' );
    my ($worker_fn) = $text =~ /(define i64 \@__bkn_parallel_worker_0\(.*?\n\})/s;
    ok( defined $worker_fn, 'generated worker is emitted as a static function' ) or return;
    like( $worker_fn, qr/atomic_load_i64 acquire/, 'the worker observes the token at its loop safepoint' );
    unlike( $worker_fn, qr/thread_create/, 'the worker cannot spawn a nested cancellation group' );
};
subtest 'cancellation validates its scope' => sub {
    expect_compile_error( 'cancel outside a scope', "cancel();\nexit 0;\n", qr/cancel requires an active cancellation scope/ );
    expect_compile_error(
        'unknown explicit token',
        "my i64 \$other = 0;\ncancel(\$other);\nexit 0;\n",
        qr/cancel token '\$other' is not an active cancellation scope/
    );
    expect_compile_error(
        'shadowing an existing lexical',
        "my i64 \$token = 1;\ncancellation (\$token) { }\nexit 0;\n",
        qr/cancellation token 'token' shadows an existing lexical/
    );
    expect_compile_error(
        'handoff inside cancellation',
        "cancellation (\$token) { handoff (2, i64 \$state = 0) { } }\nexit 0;\n",
        qr/handoff cannot observe a cancellation scope because isolates are share-nothing/
    );
    expect_compile_error(
        'cancellation inside handoff',
        "handoff (2, i64 \$state = 0) { cancellation (\$token) { } }\nexit 0;\n",
        qr/cancellation cannot run in a handoff isolate because isolates are share-nothing/
    );
};
subtest 'channel operations are cancellation safepoints' => sub {
    my $src = <<'BROCKEN';
cancellation ($token) {
    my chan $queue = Brocken::chan_create(1);
    cancel();
    Brocken::chan_send($queue, 7);
    Brocken::chan_close($queue);
}
exit 0;
BROCKEN
    my $text = Brocken->new->compile($src)->as_string;
    like( $text, qr/atomic_load_i64 acquire.*?chan_send ptr /s,  'send checks the token first' );
    like( $text, qr/atomic_load_i64 acquire.*?chan_close ptr /s, 'close checks the token first' );
};
subtest 'Wasm rejects cancellation through the shared-thread guard' => sub {
    expect_compile_error(
        'cancellation on Wasm',
        $CANCEL_AST,
        qr/Shared-memory thread types are not supported on Wasm targets/,
        platform => wasm_platform()
    );
};
subtest 'cancellation adds no runtime exports or ABI churn' => sub {
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( {/thread|shared_heap|atomic|mutex|barrier|cancel/} @$exports ), 'cancellation exports no concurrency helpers' );
};
subtest 'cancellation stops loops and calls cooperatively' => sub {
    my $why = skip_reason();
SKIP: {
        skip $why, 8 if $why;
        run_source( 'cancel_loop', $CANCEL_LOOP, 0, "done\n" );
        run_source( 'cancel_call', $CANCEL_CALL, 0, "done\n" );
    }
};
done_testing;
