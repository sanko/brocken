use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[answers wasm_platform wasm_runner];

# Channels run on every target that can execute a Brocken program. Wasm is the portable one in this checkout: it has a
# runner in CI and needs no pthread or isolated-heap setup, while the native cases are covered by the lowering and codegen
# tests. The single-threaded Wasm path still exercises the CCB ring, close handling, and the deep-copy walker.
SKIP: {
    my $runner = wasm_runner();
    skip 'no Wasm runner is available', 1 unless $runner;
    my @targets = ( [ 'wasm32-unknown-wasi', wasm_platform() ] );
    my $run     = sub ( $src, $want, $label ) { answers( $src, $want, $label, targets => \@targets ) };
    subtest 'FIFO order' => sub {
        $run->(
            'my ptr $c = Brocken::chan_create(4);' .
                'Brocken::chan_send($c, 11);' .
                'Brocken::chan_send($c, 22);' .
                'my i64 $a = Brocken::chan_recv($c);' .
                'my i64 $b = Brocken::chan_recv($c);' .
                'exit $a * 10 + $b;',
            132,
            'two sends come back in order'
        );
    };
    subtest 'bounded capacity is visible through try_send' => sub {
        $run->(
            'my ptr $c = Brocken::chan_create(1);' .
                'my i64 $a = Brocken::chan_try_send($c, 7);' .
                'my i64 $b = Brocken::chan_try_send($c, 9);' .
                'my i64 $v = Brocken::chan_try_recv($c);' .
                'exit $a * 100 + $b * 10 + $v;',
            107,
            'the second send is refused until the slot is drained'
        );
    };
    subtest 'a shared channel carries immediates but refuses boxed payloads' => sub {
        $run->(
            'my ptr $c = Brocken::chan_create_shared(1);' . 'Brocken::chan_send($c, 21);' . 'my i64 $v = Brocken::chan_recv($c);' . 'exit $v;',
            21, 'an immediate crosses a shared channel'
        );
        $run->(
            'my Any $x = 123;' .
                'my ptr $c = Brocken::chan_create_shared(1);' .
                'Brocken::chan_send($c, $x);' .
                'my i64 $dropped = Brocken::chan_try_recv($c);' .
                'my i64 $ok = Brocken::chan_try_send($c, $x);' .
                'my i64 $v = Brocken::chan_try_recv($c);' .
                'if ($dropped != 0 || $ok != 0 || $v != 0) { exit 1; }' .
                'exit 0;',
            0,
            'a boxed payload is dropped or refused instead of retaining the sender heap'
        );
    };
    subtest 'close wakes receivers and drains queued values' => sub {
        $run->(
            'my ptr $c = Brocken::chan_create(2);' .
                'Brocken::chan_send($c, 5);' .
                'Brocken::chan_close($c);' .
                'my i64 $a = Brocken::chan_try_recv($c);' .
                'my i64 $b = Brocken::chan_try_recv($c);' .
                'exit $a * 10 + $b;',
            50,
            'the queued value is delivered before recv sees the close'
        );
        $run->(
            'my ptr $c = Brocken::chan_create(1);' . 'Brocken::chan_close($c);' . 'my i64 $v = Brocken::chan_recv($c);' . 'exit $v + 60;',
            60, 'a blocking recv on a closed empty channel returns undef/0'
        );
    };
    subtest 'a received aggregate is copied into the receiving heap' => sub {
        $run->(
            'my Any $x = 5;' .
                'my u64 $p = builtin::refaddr($x);' .
                'my ptr $c = Brocken::chan_create(2);' .
                'Brocken::chan_send($c, $x);' .
                'my u64 $q = Brocken::chan_recv($c);' .
                'if ($p == $q) { exit 1; }' .
                'exit 0;',
            0,
            'the box handed to recv is a fresh allocation'
        );
        $run->(
            'my Any $x = 18446744073709551617;' .
                'my ptr $c = Brocken::chan_create(2);' .
                'Brocken::chan_send($c, $x);' .
                'my ptr $r = Brocken::chan_recv($c);' .
                'my i64 $tag  = Brocken::band(Brocken::shr(Brocken::load_i64($r), 24), 255);' .
                'my i64 $lo   = Brocken::load_i64(Brocken::ptr_add($r, 8));' .
                'my i64 $hi   = Brocken::load_i64(Brocken::ptr_add($r, 16));' .
                'my i64 $size = Brocken::load_i64(Brocken::ptr_add($r, 24));' .
                'if ($tag == 6 && $lo == 1 && $hi == 1 && $size == 32) { exit 0; }' .
                'exit 1;',
            0,
            'a copied tag-6 box keeps both words and its 32-byte size key'
        );
    };
    subtest 'a cyclic aggregate copies without looping' => sub {
        $run->(
            'my %h; %h{"self"} = \%h; %h{"n"} = 7;' .
                'my ptr $c = Brocken::chan_create(2);' .
                'my Any $v = \%h;' .
                'Brocken::chan_send($c, $v);' .
                'my u64 $p = builtin::refaddr($v);' .
                'my u64 $q = Brocken::chan_recv($c);' .
                'if ($p == $q) { exit 1; }' .
                'exit 0;',
            0,
            'the identity map breaks the self-reference'
        );
    };
}
SKIP: {
    my $host = Brocken->new()->platform;
    skip 'channel execution is not validated on illumos', 1 if $host->is_solaris;
    my @targets = ( [ 'host', undef ] );
    my $run     = sub ( $src, $want, $label ) { answers( $src, $want, $label, targets => \@targets ) };
    subtest 'the same operations run natively' => sub {
        $run->(
            'my ptr $c = Brocken::chan_create(4);' .
                'Brocken::chan_send($c, 11);' .
                'Brocken::chan_send($c, 22);' .
                'my i64 $a = Brocken::chan_recv($c);' .
                'my i64 $b = Brocken::chan_recv($c);' .
                'exit $a * 10 + $b;',
            132,
            'FIFO order is preserved'
        );
        $run->(
            'my ptr $c = Brocken::chan_create(1);' .
                'my i64 $a = Brocken::chan_try_send($c, 7);' .
                'my i64 $b = Brocken::chan_try_send($c, 9);' .
                'my i64 $v = Brocken::chan_try_recv($c);' .
                'exit $a * 100 + $b * 10 + $v;',
            107,
            'a full channel refuses a second try_send'
        );
        $run->(
            'my ptr $c = Brocken::chan_create_shared(1);' . 'Brocken::chan_send($c, 21);' . 'my i64 $v = Brocken::chan_recv($c);' . 'exit $v;',
            21, 'an immediate crosses a shared channel'
        );
        $run->(
            'my Any $x = 123;' .
                'my ptr $c = Brocken::chan_create_shared(1);' .
                'Brocken::chan_send($c, $x);' .
                'my i64 $dropped = Brocken::chan_try_recv($c);' .
                'my i64 $ok = Brocken::chan_try_send($c, $x);' .
                'my i64 $v = Brocken::chan_try_recv($c);' .
                'if ($dropped != 0 || $ok != 0 || $v != 0) { exit 1; }' .
                'exit 0;',
            0,
            'a boxed payload is dropped or refused instead of retaining the sender heap'
        );
        $run->(
            'my ptr $c = Brocken::chan_create(2);' .
                'Brocken::chan_send($c, 5);' .
                'Brocken::chan_close($c);' .
                'my i64 $a = Brocken::chan_try_recv($c);' .
                'my i64 $b = Brocken::chan_try_recv($c);' .
                'exit $a * 10 + $b;',
            50,
            'close drains the queued value before signaling EOF'
        );
        $run->(
            'my Any $x = 123;' .
                'my u64 $p = builtin::refaddr($x);' .
                'my ptr $c = Brocken::chan_create(2);' .
                'Brocken::chan_send($c, $x);' .
                'my ptr $q = Brocken::chan_recv($c);' .
                'if ($p == $q) { exit 1; }' .
                'exit Brocken::Runtime::unbox_i64($q);',
            123,
            'a boxed value is copied into the receiving heap'
        );
        $run->(
            'my Any $x = 18446744073709551617;' .
                'my ptr $c = Brocken::chan_create(2);' .
                'Brocken::chan_send($c, $x);' .
                'my ptr $r = Brocken::chan_recv($c);' .
                'my i64 $tag  = Brocken::band(Brocken::shr(Brocken::load_i64($r), 24), 255);' .
                'my i64 $lo   = Brocken::load_i64(Brocken::ptr_add($r, 8));' .
                'my i64 $hi   = Brocken::load_i64(Brocken::ptr_add($r, 16));' .
                'my i64 $size = Brocken::load_i64(Brocken::ptr_add($r, 24));' .
                'if ($tag == 6 && $lo == 1 && $hi == 1 && $size == 32) { exit 0; }' .
                'exit 1;',
            0,
            'a copied tag-6 box keeps both words and its 32-byte size key'
        );
        $run->(
            'my %h; %h{"self"} = \%h; %h{"n"} = 7;' .
                'my ptr $c = Brocken::chan_create(2);' .
                'my Any $v = \%h;' .
                'Brocken::chan_send($c, $v);' .
                'my u64 $p = builtin::refaddr($v);' .
                'my ptr $r = Brocken::chan_recv($c);' .
                'if ($p == $r) { exit 1; }' .
                'exit 0;',
            0,
            'a cyclic aggregate copies without looping'
        );
    };
}
done_testing;
