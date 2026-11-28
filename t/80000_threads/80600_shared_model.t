use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;

no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

my $HEADER = <<'BROCKEN';
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
BROCKEN

my $SHARED_DIAG = qr/Brocken::shared storage cannot hold a managed box, object, or aggregate/;

sub expect_compile_error ( $label, $src, $pattern ) {
    my $ok  = eval { Brocken->new->compile($src); 1 };
    my $err = $@;
    ok( !$ok, "$label is rejected" );
    like( $err, $pattern, "$label has the expected diagnostic" );
    return;
}

sub expect_compile_ok ( $label, $src ) {
    my $ok = eval { Brocken->new->compile($src); 1 };
    ok( $ok, "$label compiles" ) or diag($@);
    return;
}

subtest 'typed shared declarations reject managed boxes and aggregates' => sub {
    my @cases = (
        [ 'Any box',
            "my \$value = 7;\nmy shared \$slot = \$value;\n",
            $SHARED_DIAG ],
        [ 'class constructor',
            "class Box { field i64 \$x; }\nmy shared \$slot = Box->new(x => 1);\n",
            $SHARED_DIAG ],
        [ 'class-typed pointer',
            "class Box { field i64 \$x; }\nmy ptr \$box = Box->new(x => 1);\nmy shared \$slot = \$box;\n",
            $SHARED_DIAG ],
        [ 'anonymous sub',
            "my shared \$slot = sub { return 1; };\n",
            $SHARED_DIAG ],
        [ 'scalar reference',
            "my \$value = 7;\nmy \$ref = \\\$value;\nmy shared \$slot = \$ref;\n",
            $SHARED_DIAG ],
        [ 'hash reference',
            "my \%lookup = (a => 1);\nmy shared \$slot = \\\%lookup;\n",
            $SHARED_DIAG ],
        [ 'array variable',
            "my \@values = (1, 2);\nmy shared \$slot = \@values;\n",
            $SHARED_DIAG ],
        [ 'hash variable',
            "my \%lookup = (a => 1);\nmy shared \$slot = \%lookup;\n",
            $SHARED_DIAG ],
    );
    for my $case (@cases) {
        my ( $label, $body, $pattern ) = @$case;
        expect_compile_error( $label, $HEADER . $body, $pattern );
    }
};

subtest 'shared assignments and parameter calls reject managed values' => sub {
    expect_compile_error(
        'assign an Any box',
        $HEADER . "my \$value = 7;\nmy shared \$slot;\n\$slot = \$value;\n",
        $SHARED_DIAG
    );
    expect_compile_error(
        'assign a class instance',
        $HEADER . "class Box { field i64 \$x; }\nmy shared \$slot;\n\$slot = Box->new(x => 1);\n",
        $SHARED_DIAG
    );
    expect_compile_error(
        'call a shared parameter with an Any box',
        $HEADER . "sub accept(shared \$cell) { return 0; }\nmy \$value = 7;\naccept(\$value);\n",
        $SHARED_DIAG
    );
    expect_compile_error(
        'call a shared parameter with a class instance',
        $HEADER . "class Box { field i64 \$x; }\nsub accept(shared \$cell) { return 0; }\naccept(Box->new(x => 1));\n",
        $SHARED_DIAG
    );
};

subtest 'raw handles and scalar cells remain valid shared values' => sub {
    expect_compile_ok(
        'malloc cell',
        $HEADER . "my shared \$cell = Brocken::Runtime::ffi_malloc(16);\n"
            . "Brocken::atomic_store_i64(\$cell, 1, 'release');\n"
            . "exit 0;\n"
    );
    expect_compile_ok(
        'offset into the shared state block',
        $HEADER . "my shared \$base = Brocken::heap_base();\n"
            . "my shared \$cell = Brocken::ptr_add(\$base, 8);\n"
            . "my i64 \$value = Brocken::atomic_fetch_add_i64(\$cell, 1, 'acq_rel');\n"
            . "exit(\$value);\n"
    );
    expect_compile_ok(
        'shared parameter and thread argument',
        $HEADER . "sub worker(shared \$cell) :returns(i64) {\n"
            . "    return Brocken::atomic_exchange_i64(\$cell, 1, 'seq_cst');\n"
            . "}\n"
            . "my shared \$cell = Brocken::Runtime::ffi_malloc(16);\n"
            . "my thread \$t = Brocken::thread_create(worker, \$cell);\n"
            . "my i64 \$value = Brocken::thread_join(\$t);\n"
            . "exit(\$value);\n"
    );
};

subtest 'the v1 boundary adds no IR types or ABI exports' => sub {
    my $module = Brocken->new->compile( $HEADER . "my shared \$cell = Brocken::heap_base();\nexit 0;\n" );
    my $text = $module->as_string;
    like( $text, qr/alloca ptr[^\n]*type="shared"/, 'shared storage still lowers to a typed pointer slot' );
    unlike( $text, qr/shared_box|shared_object_header|shared_alloc/, 'no shared-object representation is emitted' );
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
};

done_testing;
