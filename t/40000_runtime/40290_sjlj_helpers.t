use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Directly exercises the SJLJ exception handler helpers (lib/Brocken/Runtime/core.brocken) that the lowerer now calls in
# place of the inline push/pop/longjmp sequences: `rt_push_handler`, `rt_pop_handler`, and `rt_throw`. Push/pop only
# move the ICB handler stack and lay out the [next, jmp_buf, has_catch] node, and a `throw` with no catch-capable
# handler installed records ERR_THROW and returns without reaching `longjmp`, so both cases are safe on every
# executable target (native and Wasm). The `longjmp` arm itself needs `setjmp` and is covered native-only by the
# try/catch end-to-end tests.
sub answers ( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [ executable_targets() ] );
}
subtest 'rt_push_handler links the node and rt_pop_handler unlinks it' => sub {
    answers( <<'BROCKEN', 0, 'the ICB head moves onto the new node and back to the old one' );
my ptr $hb    = Brocken::heap_base();
my ptr $start = Brocken::Runtime::get_exception_handler_stack($hb);
if (Brocken::ptr_cmp_eq($start, 0) == 0) { exit 1; }
my ptr $jmp = Brocken::Runtime::rt_push_handler($hb);
if (Brocken::ptr_cmp_eq($jmp, 0)) { exit 2; }
my ptr $head = Brocken::Runtime::get_exception_handler_stack($hb);
if (Brocken::ptr_cmp_eq($head, $start)) { exit 3; }
if (Brocken::ptr_cmp_eq(Brocken::load_i64(Brocken::ptr_add($head, 8)), $jmp) == 0) { exit 4; }
if (Brocken::ptr_cmp_eq(Brocken::load_i64($head), $start) == 0) { exit 5; }
if (Brocken::load_i64(Brocken::ptr_add($head, 16)) != 1) { exit 6; }
Brocken::Runtime::rt_pop_handler($hb);
if (Brocken::ptr_cmp_eq(Brocken::Runtime::get_exception_handler_stack($hb), $start) == 0) { exit 7; }
exit 0;
BROCKEN
};
subtest 'rt_throw with no handler parks the value and records ERR_THROW' => sub {
    answers( <<'BROCKEN', 0, 'no longjmp is taken without a handler' );
my ptr $hb = Brocken::heap_base();
if (Brocken::ptr_cmp_eq(Brocken::Runtime::get_exception_handler_stack($hb), 0) == 0) { exit 1; }
my i64 $status = Brocken::Runtime::rt_throw($hb, 42);
if ($status != 1) { exit 2; }
if (Brocken::Runtime::get_thrown_value($hb) != 42) { exit 3; }
if (Brocken::Runtime::get_err_code($hb) != 5) { exit 4; }
exit 0;
BROCKEN
};
subtest 'a cleanup-only handler alone does not catch a throw' => sub {
    answers( <<'BROCKEN', 0, 'cleanup frames are skipped when no catch-capable handler exists' );
my ptr $hb = Brocken::heap_base();
my ptr $jmp = Brocken::Runtime::rt_push_handler($hb);
my ptr $head = Brocken::Runtime::get_exception_handler_stack($hb);
Brocken::store_i64( Brocken::ptr_add($head, 16), 0 );
my i64 $status = Brocken::Runtime::rt_throw($hb, 42);
if ($status != 1) { exit 1; }
if (Brocken::Runtime::get_err_code($hb) != 5) { exit 2; }
Brocken::Runtime::rt_pop_handler($hb);
exit 0;
BROCKEN
};
done_testing;
