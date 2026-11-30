use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use lib 'lib';
use Brocken;

no warnings qw[experimental::class experimental::builtin portable];
use feature qw[class];

sub program ($body) {
    return <<'PRELUDE' . $body;
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $v) :returns(i64) { return $v; }
PRELUDE
}

sub expect_compile_error ( $label, $src, $pattern ) {
    my $ok  = eval { Brocken->new->compile($src); 1 };
    my $err = $@;
    ok( !$ok, "$label is rejected" ) or diag($err);
    like( $err, $pattern, "$label has the expected diagnostic" );
    return;
}

sub compile_ok ( $label, $src ) {
    my $module = eval { Brocken->new->compile($src) };
    ok( $module, "$label compiles" ) or diag($@);
    return $module;
}

my @rejections = (
    [ 'double thread_join', program(<<'BROCKEN'), qr/Brocken::thread_join expects an unconsumed thread handle/ ],
my thread $t = Brocken::thread_create(worker, 1);
my i64 $first = Brocken::thread_join($t);
my i64 $second = Brocken::thread_join($t);
exit 0;
BROCKEN
    [ 'join then checked join', program(<<'BROCKEN'), qr/Brocken::thread_join_result expects an unconsumed thread handle/ ],
my thread $t = Brocken::thread_create(worker, 1);
my i64 $first = Brocken::thread_join($t);
my ($value, $exception) = Brocken::thread_join_result($t);
exit 0;
BROCKEN
    [ 'join then detach', program(<<'BROCKEN'), qr/Brocken::thread_detach expects an unconsumed thread handle/ ],
my thread $t = Brocken::thread_create(worker, 1);
my i64 $first = Brocken::thread_join($t);
Brocken::thread_detach($t);
exit 0;
BROCKEN
    [ 'join then is_alive', program(<<'BROCKEN'), qr/Brocken::thread_is_alive expects an unconsumed thread handle/ ],
my thread $t = Brocken::thread_create(worker, 1);
my i64 $first = Brocken::thread_join($t);
my i64 $alive = Brocken::thread_is_alive($t);
exit 0;
BROCKEN
    [ 'detach then join', program(<<'BROCKEN'), qr/Brocken::thread_join expects an unconsumed thread handle/ ],
my thread $t = Brocken::thread_create(worker, 1);
Brocken::thread_detach($t);
my i64 $first = Brocken::thread_join($t);
exit 0;
BROCKEN
    [ 'detach then is_alive', program(<<'BROCKEN'), qr/Brocken::thread_is_alive expects an unconsumed thread handle/ ],
my thread $t = Brocken::thread_create(worker, 1);
Brocken::thread_detach($t);
my i64 $alive = Brocken::thread_is_alive($t);
exit 0;
BROCKEN
    [ 'checked join then join', program(<<'BROCKEN'), qr/Brocken::thread_join expects an unconsumed thread handle/ ],
my thread $t = Brocken::thread_create(worker, 1);
my ($value, $exception) = Brocken::thread_join_result($t);
my i64 $first = Brocken::thread_join($t);
exit 0;
BROCKEN
    [ 'double detach', program(<<'BROCKEN'), qr/Brocken::thread_detach expects an unconsumed thread handle/ ],
my thread $t = Brocken::thread_create(worker, 1);
Brocken::thread_detach($t);
Brocken::thread_detach($t);
exit 0;
BROCKEN
    [ 'two consumers of a typed parameter', program(<<'BROCKEN'), qr/Brocken::thread_join expects an unconsumed thread handle/ ],
sub consume_twice(thread $t) {
    Brocken::thread_detach($t);
    Brocken::thread_join($t);
}
exit 0;
BROCKEN
    [ 'consume through a typed copy then join the original', program(<<'BROCKEN'), qr/Brocken::thread_join expects an unconsumed thread handle/ ],
my thread $t = Brocken::thread_create(worker, 1);
my thread $u = $t;
my i64 $first = Brocken::thread_join($u);
my i64 $second = Brocken::thread_join($t);
exit 0;
BROCKEN
    [ 'consume the original then query a typed copy', program(<<'BROCKEN'), qr/Brocken::thread_is_alive expects an unconsumed thread handle/ ],
my thread $t = Brocken::thread_create(worker, 1);
my thread $u = $t;
my i64 $first = Brocken::thread_join($t);
my i64 $alive = Brocken::thread_is_alive($u);
exit 0;
BROCKEN
    [ 'use after a mutually exclusive consumption', program(<<'BROCKEN'), qr/Brocken::thread_is_alive expects an unconsumed thread handle/ ],
my thread $t = Brocken::thread_create(worker, 1);
my i64 $flag = 1;
if ($flag == 1) {
    my i64 $first = Brocken::thread_join($t);
}
else {
    Brocken::thread_detach($t);
}
my i64 $alive = Brocken::thread_is_alive($t);
exit 0;
BROCKEN
);

subtest 'a typed thread handle is consumed exactly once' => sub {
    for my $case (@rejections) {
        expect_compile_error( @$case );
    }
};

subtest 'non-consuming observation and fresh handles remain legal' => sub {
    compile_ok(
        'repeated is_alive before one join',
        program(<<'BROCKEN')
my thread $t = Brocken::thread_create(worker, 41);
my i64 $alive = Brocken::thread_is_alive($t);
while ($alive == 1) {
    Brocken::thread_sleep(1);
    $alive = Brocken::thread_is_alive($t);
}
my i64 $result = Brocken::thread_join($t);
exit($result == 41 ? 0 : 1);
BROCKEN
    );

    compile_ok(
        'reassignment installs a fresh handle',
        program(<<'BROCKEN')
my thread $t = Brocken::thread_create(worker, 1);
my i64 $first = Brocken::thread_join($t);
$t = Brocken::thread_create(worker, 2);
my i64 $second = Brocken::thread_join($t);
exit(($first == 1 && $second == 2) ? 0 : 1);
BROCKEN
    );

    compile_ok(
        'fresh assignment clears a typed copy',
        program(<<'BROCKEN')
my thread $t = Brocken::thread_create(worker, 1);
my thread $u = $t;
$u = Brocken::thread_create(worker, 2);
my i64 $second = Brocken::thread_join($u);
my i64 $first = Brocken::thread_join($t);
exit(($first == 1 && $second == 2) ? 0 : 1);
BROCKEN
    );

    compile_ok(
        'mutually exclusive branches consume one handle each',
        program(<<'BROCKEN')
my thread $t = Brocken::thread_create(worker, 1);
my i64 $flag = 1;
if ($flag == 1) {
    my i64 $first = Brocken::thread_join($t);
}
else {
    Brocken::thread_detach($t);
}
exit 0;
BROCKEN
    );

    compile_ok(
        'elsif arms and else consume one handle each',
        program(<<'BROCKEN')
my thread $t = Brocken::thread_create(worker, 1);
my i64 $flag = 1;
if ($flag == 1) {
    my i64 $first = Brocken::thread_join($t);
}
elsif ($flag == 2) {
    Brocken::thread_detach($t);
}
else {
    my ($value, $exception) = Brocken::thread_join_result($t);
}
exit 0;
BROCKEN
    );

    compile_ok(
        'a finally join survives both lowering paths',
        program(<<'BROCKEN')
my thread $t = Brocken::thread_create(worker, 1);
try {
    my i64 $unchanged = 0;
}
finally {
    Brocken::thread_join($t);
}
exit 0;
BROCKEN
    );
};

subtest 'generated parallel joins keep their structured finalizer' => sub {
    my $module = compile_ok(
        'parallel workers are joined in a hidden finally',
        <<'BROCKEN'
parallel (2) {
    rendezvous();
}
exit 0;
BROCKEN
    ) or return;
    my $text = $module->as_string;
    my $joins = () = $text =~ /thread_join ptr /g;
    cmp_ok( $joins, '>=', 2, 'both generated handles are joined' );
    like( $text, qr/finally_\d+:.*?thread_join ptr /s, 'generated joins stay in the hidden finally' );
};

subtest 'compile-time consumption keeps the runtime ABI unchanged' => sub {
    require Brocken::Jenny::Codegen;
    is( Brocken::Jenny::Codegen::runtime_abi_marker(), 'Brocken::Runtime::abi_v1', 'ABI marker stays at v1' );
    my $exports = Brocken::Jenny::Codegen::default_runtime_exports();
    ok( !grep( { /thread|shared_heap|atomic|mutex|condvar|rwlock|barrier|once|semaphore/ } @$exports ),
        'no consumption helper is exported from the runtime' );
};

done_testing;
