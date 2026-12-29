use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;
use Test2::Tools::Brocken qw[wasm_platform temp_path run_exec];
no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

sub expect_compile_error ( $label, $src, $pattern ) {
    my $ok  = eval { Brocken->new->compile($src); 1 };
    my $err = $@;
    ok( !$ok, "$label is rejected" );
    like( $err, $pattern, "$label has the expected diagnostic" );
    return;
}
subtest 'all six atomic intrinsics require the shared-thread feature' => sub {
    my @cases = (
        [ 'atomic_load_i64',      "my i64 \$v = Brocken::atomic_load_i64(Brocken::heap_base(), 'acquire');" ],
        [ 'atomic_store_i64',     "Brocken::atomic_store_i64(Brocken::heap_base(), 1, 'release');" ],
        [ 'atomic_exchange_i64',  "my i64 \$v = Brocken::atomic_exchange_i64(Brocken::heap_base(), 1, 'acq_rel');" ],
        [ 'atomic_cmpxchg_i64',   "my i64 \$v = Brocken::atomic_cmpxchg_i64(Brocken::heap_base(), 1, 2, 'seq_cst');" ],
        [ 'atomic_fetch_add_i64', "my i64 \$v = Brocken::atomic_fetch_add_i64(Brocken::heap_base(), 1, 'relaxed');" ],
        [ 'atomic_fence',         "Brocken::atomic_fence('seq_cst');" ]
    );
    for my $case (@cases) {
        my ( $name, $body ) = @$case;
        expect_compile_error(
            $name,
            "use feature 'brocken_native_types';\n$body\n",
            qr/Brocken::$name requires use feature 'brocken_shared_threads'/
        );
    }
};
subtest 'orders are string literals and match the operation' => sub {
    my $head = "use feature 'brocken_native_types';\nuse feature 'brocken_shared_threads';\nmy shared \$cell = Brocken::heap_base();\n";
    expect_compile_error(
        'load release',
        $head . "my i64 \$v = Brocken::atomic_load_i64(\$cell, 'release');\n",
        qr/Unknown memory order 'release' for Brocken::atomic_load_i64/
    );
    expect_compile_error(
        'store acquire',
        $head . "Brocken::atomic_store_i64(\$cell, 1, 'acquire');\n",
        qr/Unknown memory order 'acquire' for Brocken::atomic_store_i64/
    );
    expect_compile_error(
        'exchange unknown order',
        $head . "my i64 \$v = Brocken::atomic_exchange_i64(\$cell, 1, 'bogus');\n",
        qr/Unknown memory order 'bogus' for Brocken::atomic_exchange_i64/
    );
    expect_compile_error(
        'fence relaxed is accepted but bogus is not',
        $head . "Brocken::atomic_fence('bogus');\n",
        qr/Unknown memory order 'bogus' for Brocken::atomic_fence/
    );
    expect_compile_error(
        'non-literal order',
        $head . "my \$o = 'seq_cst';\nBrocken::atomic_fence(\$o);\n",
        qr/Brocken::atomic_fence expects a string literal memory order/
    );
};
subtest 'atomic cells must be typed shared handles' => sub {
    my $head = "use feature 'brocken_native_types';\nuse feature 'brocken_shared_threads';\n";
    expect_compile_error(
        'ordinary ptr cell',
        $head . "my ptr \$p = Brocken::heap_base();\nBrocken::atomic_store_i64(\$p, 1, 'release');\n",
        qr/Brocken::atomic_store_i64 expects a typed shared cell/
    );
    expect_compile_error(
        'integer cell',
        $head . "Brocken::atomic_store_i64(7, 1, 'release');\n",
        qr/Brocken::atomic_store_i64 expects a typed shared cell/
    );
    expect_compile_error(
        'shared value operand',
        $head . "my shared \$cell = Brocken::heap_base();\nBrocken::atomic_store_i64(\$cell, \$cell, 'release');\n",
        qr/Brocken::atomic_store_i64 expects a 64-bit-or-narrow integer value/
    );
    expect_compile_error(
        'argument count',
        $head . "my shared \$cell = Brocken::heap_base();\nBrocken::atomic_fetch_add_i64(\$cell, 1);\n",
        qr/Brocken::atomic_fetch_add_i64 expects 3 argument\(s\)/
    );
    my $offset_ok = eval {
        Brocken->new->compile(
            $head . "my shared \$cell = Brocken::ptr_add(Brocken::heap_base(), 16);\n" . "Brocken::atomic_store_i64(\$cell, 1, 'release');\n" );
        1;
    };
    ok( $offset_ok, 'ptr_add preserves the shared source type' ) or diag($@);
};
subtest 'every atomic intrinsic emits a CAP_SHARED_MEMORY check' => sub {
    my $module = Brocken->new->compile(<<'BROCKEN');
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub store_it(shared $cell) { Brocken::atomic_store_i64($cell, 1, 'release'); }
sub load_it(shared $cell) :returns(i64) { return Brocken::atomic_load_i64($cell, 'acquire'); }
sub exchange_it(shared $cell) :returns(i64) { return Brocken::atomic_exchange_i64($cell, 1, 'acq_rel'); }
sub cas_it(shared $cell) :returns(i64) { return Brocken::atomic_cmpxchg_i64($cell, 1, 2, 'seq_cst'); }
sub add_it(shared $cell) :returns(i64) { return Brocken::atomic_fetch_add_i64($cell, 1, 'relaxed'); }
sub fence_it() { Brocken::atomic_fence('seq_cst'); }
my shared $cell = Brocken::heap_base();
store_it($cell);
my i64 $v = load_it($cell) + exchange_it($cell) + cas_it($cell) + add_it($cell);
fence_it();
exit 0;
BROCKEN
    my $text   = $module->as_string;
    my @blocks = grep {/^cap_violation_\d+:/} split /\n/, $text;
    ok( @blocks >= 6, 'all six atomics lower a capability check' );
    like( $text, qr/and i64 \%\d+, 128/, 'the check masks CAP_SHARED_MEMORY (bit 128)' );
};
subtest 'clearing the shared capability gates blocks atomic_store_i64 at runtime' => sub {
    my $host = Brocken->new->platform;
SKIP: {
        skip 'runtime capability check needs a native x86-64 host', 2 unless $host->is_native && $host->is_x64 && !$host->is_solaris;
        my $brocken = Brocken->new( capabilities => $Brocken::default_capabilities & ~$Brocken::CAP_SHARED_CAPABILITIES );
        my $module  = eval { $brocken->compile(<<'BROCKEN') };
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub attempt(shared $cell) { Brocken::atomic_store_i64($cell, 1, 'seq_cst'); }
my shared $cell = Brocken::heap_base();
attempt($cell);
my ptr $hb = Brocken::heap_base();
my i64 $err = Brocken::load_i64(Brocken::ptr_add($hb, 72));
exit($err);
BROCKEN
        ok( $module, 'compiles with the shared capability gates removed' ) or diag($@);
        if ($module) {
            my $funcs = $brocken->codegen->emit_functions( $module->functions );
            my $exe   = temp_path('atomic_cap') . $brocken->ext;
            $brocken->linker->write_executable( $exe, $funcs, $brocken->platform );
            run_exec( $exe, expected_exit => 3, name => 'atomic capability violation sets err_code=3' );
        }
        else {
            ok( 0, 'atomic capability violation sets err_code=3' );
        }
    }
};
subtest 'Wasm rejects all six source intrinsics with the shared-thread diagnostic' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    my @cases   = (
        [ 'atomic_load_i64',      "my i64 \$v = Brocken::atomic_load_i64(Brocken::heap_base(), 'acquire');" ],
        [ 'atomic_store_i64',     "Brocken::atomic_store_i64(Brocken::heap_base(), 1, 'release');" ],
        [ 'atomic_exchange_i64',  "my i64 \$v = Brocken::atomic_exchange_i64(Brocken::heap_base(), 1, 'acq_rel');" ],
        [ 'atomic_cmpxchg_i64',   "my i64 \$v = Brocken::atomic_cmpxchg_i64(Brocken::heap_base(), 1, 2, 'seq_cst');" ],
        [ 'atomic_fetch_add_i64', "my i64 \$v = Brocken::atomic_fetch_add_i64(Brocken::heap_base(), 1, 'relaxed');" ],
        [ 'atomic_fence',         "Brocken::atomic_fence('seq_cst');" ]
    );
    for my $case (@cases) {
        my ( $name, $body ) = @$case;
        my $src = "use feature 'brocken_native_types';\nuse feature 'brocken_shared_threads';\n$body\n";
        my $ok  = eval { $brocken->compile($src); 1 };
        my $err = $@;
        ok( !$ok, "Wasm rejects $name" );
        like( $err, qr/^Shared-memory threads are not supported on Wasm targets at /, "$name uses the exact diagnostic prefix" );
    }
};
done_testing;
