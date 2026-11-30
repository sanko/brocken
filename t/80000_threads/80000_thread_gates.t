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

subtest 'all eight thread intrinsics require the shared-thread feature' => sub {
    expect_compile_error(
        'thread_create',
        <<'BROCKEN',
use feature 'brocken_native_types';
sub worker(i64 $v) :returns(i64) { return $v; }
my i64 $t = Brocken::thread_create(worker, 1);
BROCKEN
        qr/Brocken::thread_create requires use feature 'brocken_shared_threads'/
    );
    expect_compile_error(
        'thread_join',
        <<'BROCKEN',
use feature 'brocken_native_types';
my i64 $r = Brocken::thread_join(1);
BROCKEN
        qr/Brocken::thread_join requires use feature 'brocken_shared_threads'/
    );
    expect_compile_error(
        'thread_join_result',
        <<'BROCKEN',
use feature 'brocken_native_types';
my ($value, $exception) = Brocken::thread_join_result(1);
BROCKEN
        qr/Brocken::thread_join_result requires use feature 'brocken_shared_threads'/
    );
    expect_compile_error(
        'thread_detach',
        <<'BROCKEN',
use feature 'brocken_native_types';
Brocken::thread_detach(1);
BROCKEN
        qr/Brocken::thread_detach requires use feature 'brocken_shared_threads'/
    );
    expect_compile_error(
        'thread_id',
        <<'BROCKEN',
use feature 'brocken_native_types';
my i64 $id = Brocken::thread_id();
BROCKEN
        qr/Brocken::thread_id requires use feature 'brocken_shared_threads'/
    );
    expect_compile_error(
        'thread_yield',
        <<'BROCKEN',
use feature 'brocken_native_types';
Brocken::thread_yield();
BROCKEN
        qr/Brocken::thread_yield requires use feature 'brocken_shared_threads'/
    );
    expect_compile_error(
        'thread_sleep',
        <<'BROCKEN',
use feature 'brocken_native_types';
Brocken::thread_sleep(1);
BROCKEN
        qr/Brocken::thread_sleep requires use feature 'brocken_shared_threads'/
    );
    expect_compile_error(
        'thread_is_alive',
        <<'BROCKEN',
use feature 'brocken_native_types';
my i64 $alive = Brocken::thread_is_alive(1);
BROCKEN
        qr/Brocken::thread_is_alive requires use feature 'brocken_shared_threads'/
    );
};

subtest 'join, checked join, detach and is_alive accept only typed thread handles' => sub {
    expect_compile_error(
        'ordinary ptr',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my ptr $p = Brocken::heap_base();
my i64 $r = Brocken::thread_join($p);
BROCKEN
        qr/Brocken::thread_join expects a typed thread handle/
    );
    expect_compile_error(
        'checked join with ordinary ptr',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my ptr $p = Brocken::heap_base();
my ($value, $exception) = Brocken::thread_join_result($p);
BROCKEN
        qr/Brocken::thread_join_result expects a typed thread handle/
    );
    expect_compile_error(
        'untyped Any',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my $any = 7;
Brocken::thread_detach($any);
BROCKEN
        qr/Brocken::thread_detach expects a typed thread handle/
    );
    expect_compile_error(
        'chan handle',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my chan $q = Brocken::chan_create(1);
my i64 $r = Brocken::thread_join($q);
BROCKEN
        qr/Brocken::thread_join expects a typed thread handle/
    );
    expect_compile_error(
        'class instance',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
class Box { field i64 $x; }
my ptr $o = Box->new(x => 1);
Brocken::thread_detach($o);
BROCKEN
        qr/Brocken::thread_detach expects a typed thread handle/
    );
    expect_compile_error(
        'integer literal',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my i64 $r = Brocken::thread_join(7);
BROCKEN
        qr/Brocken::thread_join expects a typed thread handle/
    );
    expect_compile_error(
        'is_alive with ordinary ptr',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my ptr $p = Brocken::heap_base();
my i64 $alive = Brocken::thread_is_alive($p);
BROCKEN
        qr/Brocken::thread_is_alive expects a typed thread handle/
    );
};

subtest 'yield, sleep and is_alive validate their argument shapes' => sub {
    expect_compile_error(
        'yield takes no arguments',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
Brocken::thread_yield(1);
BROCKEN
        qr/Brocken::thread_yield expects no arguments/
    );
    expect_compile_error(
        'sleep needs one duration',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
Brocken::thread_sleep();
BROCKEN
        qr/Brocken::thread_sleep expects one duration argument/
    );
    expect_compile_error(
        'sleep rejects a pointer duration',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my ptr $p = Brocken::heap_base();
Brocken::thread_sleep($p);
BROCKEN
        qr/Brocken::thread_sleep expects a 64-bit-or-narrow integer value/
    );
    expect_compile_error(
        'is_alive needs one handle',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my i64 $alive = Brocken::thread_is_alive();
BROCKEN
        qr/Brocken::thread_is_alive expects one thread handle/
    );
    expect_compile_error(
        'checked join needs one handle',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my ($value, $exception) = Brocken::thread_join_result();
BROCKEN
        qr/Brocken::thread_join_result expects one thread handle/
    );
};

subtest 'checked join produces a list and has no scalar meaning' => sub {
    expect_compile_error(
        'scalar assignment',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $v) :returns(i64) { return $v; }
my thread $t = Brocken::thread_create(worker, 1);
my $pair = Brocken::thread_join_result($t);
BROCKEN
        qr/Brocken::thread_join_result returns a \(value, exception\) pair and must be used in list context/
    );
    expect_compile_error(
        'void context',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $v) :returns(i64) { return $v; }
my thread $t = Brocken::thread_create(worker, 1);
Brocken::thread_join_result($t);
BROCKEN
        qr/Brocken::thread_join_result returns a \(value, exception\) pair and must be used in list context/
    );
};

subtest 'inline thread worker bodies require explicit captures' => sub {
    expect_compile_error(
        'implicit scalar capture',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my i64 $x = 1;
my thread $t = Brocken::thread_create(sub { return $x; });
BROCKEN
        qr/Inline thread worker capture '\$x' must be passed explicitly/
    );
    expect_compile_error(
        'parameterized inline body',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my i64 $x = 1;
my thread $t = Brocken::thread_create(sub (i64 $value) { return $value; }, $x);
BROCKEN
        qr/Inline thread worker bodies do not take parameters/
    );
    expect_compile_error(
        'ordinary pointer capture',
        <<'BROCKEN',
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
my ptr $p = Brocken::heap_base();
my thread $t = Brocken::thread_create(sub { my ptr $q = $p; return 1; }, $p);
BROCKEN
        qr/Thread arguments must be 64-bit-or-narrow integer scalars or typed shared handles/
    );
};

subtest 'every thread intrinsic emits a CAP_THREAD_CREATE check' => sub {
    my $module = Brocken->new->compile(<<'BROCKEN');
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $v) :returns(i64) { return $v; }
sub create_it() :returns(ptr) { my thread $t = Brocken::thread_create(worker, 1); return $t; }
sub join_it(thread $t) :returns(i64) { return Brocken::thread_join($t); }
sub checked_join_it(thread $t) {
    my ($value, $exception) = Brocken::thread_join_result($t);
}
sub detach_it(thread $t) { Brocken::thread_detach($t); }
sub get_id() :returns(i64) { return Brocken::thread_id(); }
sub yield_it() { Brocken::thread_yield(); }
sub sleep_it() { Brocken::thread_sleep(1); }
sub alive_it(thread $t) :returns(i64) { return Brocken::thread_is_alive($t); }
my ptr $handle = create_it();
my i64 $alive = alive_it($handle);
my i64 $sum = join_it($handle) + get_id() + $alive;
checked_join_it($handle);
detach_it($handle);
yield_it();
sleep_it();
exit 0;
BROCKEN
    my $text = $module->as_string;
    my @blocks = grep { /^cap_violation_\d+:/ } split /\n/, $text;
    ok( @blocks >= 8, 'all eight thread intrinsics lower a capability check' );
    like( $text, qr/and i64 \%\d+, 64/, 'the check masks CAP_THREAD_CREATE (bit 64)' );
};

subtest 'clearing the shared capability gates blocks thread_create at runtime' => sub {
    my $host = Brocken->new->platform;
SKIP: {
        skip 'runtime capability check needs a native x86-64 host', 2
            unless $host->is_native && $host->is_x64 && !$host->is_solaris;

        my $brocken = Brocken->new( capabilities => $Brocken::default_capabilities & ~$Brocken::CAP_SHARED_CAPABILITIES );
        my $module = eval { $brocken->compile(<<'BROCKEN') };
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $v) :returns(i64) { return $v + 1; }
sub attempt() :returns(ptr) {
    my thread $t = Brocken::thread_create(worker, 41);
    return $t;
}
my ptr $t = attempt();
my ptr $hb = Brocken::heap_base();
my i64 $err = Brocken::load_i64(Brocken::ptr_add($hb, 72));
exit($err);
BROCKEN
        ok( $module, 'compiles with the shared capability gates removed' ) or diag($@);
        if ($module) {
            my $funcs = $brocken->codegen->emit_functions( $module->functions );
            my $exe   = temp_path('thread_cap') . $brocken->ext;
            $brocken->linker->write_executable( $exe, $funcs, $brocken->platform );
            run_exec( $exe, expected_exit => 3, name => 'capability violation sets err_code=3 before spawning' );
        }
        else {
            ok( 0, 'capability violation sets err_code=3 before spawning' );
        }
    }
};

subtest 'Wasm rejects all eight source intrinsics with the shared-thread diagnostic' => sub {
    my $brocken = Brocken->new( platform => wasm_platform() );
    my @cases = (
        [ 'thread_create',
            <<'BROCKEN' ],
use feature 'brocken_native_types';
use feature 'brocken_shared_threads';
sub worker(i64 $v) :returns(i64) { return $v; }
my i64 $t = Brocken::thread_create(worker, 1);
BROCKEN
        [ 'thread_join',
            <<'BROCKEN' ],
use feature 'brocken_shared_threads';
my i64 $r = Brocken::thread_join(1);
BROCKEN
        [ 'thread_join_result',
            <<'BROCKEN' ],
use feature 'brocken_shared_threads';
my ($value, $exception) = Brocken::thread_join_result(1);
BROCKEN
        [ 'thread_detach',
            <<'BROCKEN' ],
use feature 'brocken_shared_threads';
Brocken::thread_detach(1);
BROCKEN
        [ 'thread_id',
            <<'BROCKEN' ],
use feature 'brocken_shared_threads';
my i64 $id = Brocken::thread_id();
BROCKEN
        [ 'thread_yield',
            <<'BROCKEN' ],
use feature 'brocken_shared_threads';
Brocken::thread_yield();
BROCKEN
        [ 'thread_sleep',
            <<'BROCKEN' ],
use feature 'brocken_shared_threads';
Brocken::thread_sleep(1);
BROCKEN
        [ 'thread_is_alive',
            <<'BROCKEN' ],
use feature 'brocken_shared_threads';
my i64 $alive = Brocken::thread_is_alive(1);
BROCKEN
    );
    for my $case (@cases) {
        my ( $label, $src ) = @$case;
        my $ok = eval { $brocken->compile($src); 1 };
        my $err = $@;
        ok( !$ok, "Wasm rejects $label" );
        like( $err, qr/^Shared-memory threads are not supported on Wasm targets at /, "$label uses the exact diagnostic prefix" );
    }
};

done_testing;
