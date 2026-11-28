use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

# Compile the public fiber intrinsics from source and run the native image. Capturing stdout directly is deliberate:
# exit codes alone cannot distinguish a wide payload that was truncated from one that was preserved.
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
    my $exe   = $brocken->tmpdir . '/fiber_api_' . $label . $brocken->ext;
    $brocken->linker->write_executable( $exe, $funcs, $brocken->platform );

    my $stdout = `$exe`;
    my $raw    = $?;
    $stdout =~ s/\r\n/\n/g;
    is( $raw & 127, 0, "$label is not killed by a signal" );
    is( $raw >> 8, $want_exit, "$label exit code" );
    is( $stdout, $want_stdout, "$label stdout" );
    unlink $exe if -e $exe;
    return;
}

sub expect_compile_error ( $label, $src, $pattern ) {
    my $ok  = eval { Brocken->new->compile($src); 1 };
    my $err = $@;
    ok( !$ok, "$label is rejected" );
    like( $err, $pattern, "$label has the expected diagnostic" );
    return;
}

sub find_function ( $module, $name ) {
    for my $fn ( $module->functions->@* ) {
        return $fn if $fn->name eq $name;
    }
    return undef;
}

subtest 'fiber_call carries values both ways, including i128::MIN' => sub {
    run_source(
        'wide_round_trip',
        <<'BROCKEN',
use feature 'brocken_native_types';
my $f = Brocken::fiber_create(sub {
    my i128 $w = -170141183460469231731687303715884105728;
    my $sent = Brocken::fiber_yield($w);
    return $sent;
});
my $first  = Brocken::fiber_call($f, 0);
my $second = Brocken::fiber_call($f, 7);
my i128 $got  = $first;
my i64  $back = $second;
say($got);
say($back);
exit 0;
BROCKEN
        0,
        "-170141183460469231731687303715884105728\n7\n"
    );
};

subtest 'return is the last result and later calls are undef' => sub {
    run_source(
        'termination',
        <<'BROCKEN',
my $f = Brocken::fiber_create(sub {
    Brocken::fiber_yield(11);
    return 22;
});
my $r1 = Brocken::fiber_call($f, 0);
my $r2 = Brocken::fiber_call($f, 0);
my $r3 = Brocken::fiber_call($f, 0);
say($r1);
say($r2);
say(defined($r3) ? 'defined' : 'undef');
exit 0;
BROCKEN
        0,
        "11\n22\nundef\n"
    );
};

subtest 'fiber_await drains the fiber and returns a wide u128' => sub {
    run_source(
        'wide_await',
        <<'BROCKEN',
use feature 'brocken_native_types';
my $f = Brocken::fiber_create(sub {
    my u128 $w = 340282366920938463463374607431768211455;
    Brocken::fiber_yield($w);
    return $w;
});
my $yielded = Brocken::fiber_call($f, 0);
my $final   = Brocken::fiber_await($f);
say($yielded);
say($final);
exit 0;
BROCKEN
        0,
        "340282366920938463463374607431768211455\n340282366920938463463374607431768211455\n"
    );
};

subtest 'nested fiber_await resumes the awaiting fiber' => sub {
    run_source(
        'nested_await',
        <<'BROCKEN',
use feature 'brocken_native_types';
our ptr $target = 0;
my $inner = Brocken::fiber_create(sub {
    Brocken::fiber_yield(0);
    return 41;
});
my $awaiter = Brocken::fiber_create(sub {
    my i64 $value = Brocken::fiber_await($target);
    say('awaiter resumed');
    return $value + 1;
});
$target = $inner;
Brocken::fiber_call($inner, 0);
my i64 $final = Brocken::fiber_call($awaiter, 0);
say('final');
say($final);
exit($final == 42 ? 0 : 1);
BROCKEN
        0,
        "awaiter resumed\nfinal\n42\n"
    );
};

subtest 'frontend lowers all four public intrinsics' => sub {
    my $module = Brocken->new->compile(<<'BROCKEN');
my $f = Brocken::fiber_create(sub {
    Brocken::fiber_yield(1);
    return 2;
});
my $value = Brocken::fiber_call($f, 0);
my $final = Brocken::fiber_await($f);
exit 0;
BROCKEN
    my $text = $module->as_string;
    like $text, qr/fiber_create \@__fiber_0/, 'fiber_create names the synthesized wrapper';
    like $text, qr/fiber_return/,              'body return lowers to fiber_return';
    like $text, qr/fiber_yield/,               'fiber_yield lowers to fiber_yield';
    like $text, qr/fiber_transfer/,            'fiber_call and fiber_await lower to fiber_transfer';
    like $text, qr/fiber_done/,                'fiber_await lowers to fiber_done';
};

subtest 'the hidden fiber record frees its native allocation on destruction' => sub {
    my $module = eval { Brocken->new->compile(<<'BROCKEN') };
my $f = Brocken::fiber_create(sub { return 1; });
exit 0;
BROCKEN
    if ($@) {
        fail('fiber record program compiles');
        diag($@);
        return;
    }
    pass('fiber record program compiles');

    my $destroy = find_function( $module, '__BrockenFiberRecord::DESTROY' );
    ok( $destroy, 'hidden fiber record has DESTROY' ) or return;
    my $text = $destroy->as_string;
    like $text, qr/getelementptr %__BrockenFiberRecord, ptr %self/,
        'DESTROY reads the FCB from the record field';
    like $text, qr/sub ptr \S+, i64 65536/,
        'DESTROY recovers the allocation base by subtracting the stack size';
    like $text, qr/\bcall void \@free\(ptr /,
        'DESTROY frees the combined stack and FCB block';

    my $reclaim = find_function( $module, '__BrockenFiberRecord::__destroy' );
    ok( $reclaim, 'hidden fiber record has a reclaim thunk' ) or return;
    my $reclaim_text = $reclaim->as_string;
    like $reclaim_text, qr/\bcall void \@__BrockenFiberRecord::DESTROY\(/,
        'reclaim thunk runs DESTROY before freeing the record';
    like $reclaim_text, qr/\bcall void \@Brocken::Runtime::free_obj\(/,
        'reclaim thunk frees the managed record itself';
};

subtest 'frontend rejects unsupported fiber bodies' => sub {
    expect_compile_error(
        'captured body',
        <<'BROCKEN',
my $x = 1;
my $f = Brocken::fiber_create(sub { say($x); });
BROCKEN
        qr/Captured variables in a fiber body are not supported yet/
    );
    expect_compile_error(
        'parameterized body',
        <<'BROCKEN',
my $f = Brocken::fiber_create(sub (i64 $x) { return $x; });
BROCKEN
        qr/Fiber body parameters are not supported yet/
    );
    expect_compile_error(
        'wrong arity',
        <<'BROCKEN',
my $f = Brocken::fiber_create(sub { return 1; }, 2);
BROCKEN
        qr/Brocken::fiber_create expects one anonymous sub/
    );
};

subtest 'fiber bodies can create and call another fiber' => sub {
    run_source(
        'nested_create',
        <<'BROCKEN',
my $outer = Brocken::fiber_create(sub {
    my $inner = Brocken::fiber_create(sub { return 41; });
    my i64 $got = Brocken::fiber_call($inner, 0);
    return $got + 1;
});
my i64 $final = Brocken::fiber_call($outer, 0);
say('outer resumed');
say($final);
exit($final == 42 ? 0 : 1);
BROCKEN
        0,
        "outer resumed\n42\n"
    );
};

subtest 'a closure nested in a fiber body can create a fiber' => sub {
    run_source(
        'nested_closure_create',
        <<'BROCKEN',
my $outer = Brocken::fiber_create(sub {
    my $make = sub { return Brocken::fiber_create(sub { return 7; }); };
    my $inner = $make();
    my i64 $got = Brocken::fiber_call($inner, 0);
    return $got + 1;
});
my i64 $final = Brocken::fiber_call($outer, 0);
say($final);
exit($final == 8 ? 0 : 1);
BROCKEN
        0,
        "8\n"
    );
};

subtest 'a helper called from a fiber body can create a fiber' => sub {
    run_source(
        'nested_helper_create',
        <<'BROCKEN',
sub make_inner() {
    return Brocken::fiber_create(sub { return 9; });
}
my $outer = Brocken::fiber_create(sub {
    my $inner = make_inner();
    my i64 $got = Brocken::fiber_call($inner, 0);
    return $got + 1;
});
my i64 $final = Brocken::fiber_call($outer, 0);
say($final);
exit($final == 10 ? 0 : 1);
BROCKEN
        0,
        "10\n"
    );
};

subtest 'repeated nested fiber creation stays stable' => sub {
    run_source(
        'nested_create_stress',
        <<'BROCKEN',
my $outer = Brocken::fiber_create(sub {
    my i64 $total = 0;
    my i64 $i     = 0;
    while ($i < 256) {
        my $inner = Brocken::fiber_create(sub { return 7; });
        my i64 $got = Brocken::fiber_call($inner, 0);
        $total = $total + $got;
        $i = $i + 1;
    }
    return $total;
});
my i64 $final = Brocken::fiber_call($outer, 0);
say($final);
exit($final == 1792 ? 0 : 1);
BROCKEN
        0,
        "1792\n"
    );
};

subtest 'nested fiber creation under explicit GC pressure stays stable' => sub {
    run_source(
        'nested_create_gc_pressure',
        <<'BROCKEN',
use feature 'brocken_native_types';
my i64 $final = 0;
{
    my $outer = Brocken::fiber_create(sub {
        my ptr $hb    = Brocken::heap_base();
        my i64 $total = 0;
        my i64 $i     = 0;
        while ($i < 128) {
            my $inner = Brocken::fiber_create(sub { return 7; });
            Brocken::Runtime::gc_drain($hb);
            my i64 $got = Brocken::fiber_call($inner, 0);
            $total = $total + $got;
            $i = $i + 1;
        }
        return $total;
    });
    $final = Brocken::fiber_call($outer, 0);
}
say($final);
exit($final == 896 ? 0 : 1);
BROCKEN
        0,
        "896\n"
    );
};

done_testing;
