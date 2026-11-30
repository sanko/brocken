use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# try/catch lowers to setjmp/longjmp, which the Wasm backend does not implement, so the runtime answerss run on every
# executable target except Wasm.
my @targets = grep { $_->[0] !~ /wasm/ } executable_targets();

sub answers ( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@targets] );
}

# F4: a non-local jump out of a `try` body -- `return`, `last`, `next` -- leaves the ICB exception handler stack
# pointing at that try's handler, whose jmp_buf belongs to a frame the jump abandons. A later `throw` then longjmps
# into the stale handler. The lowerer now pops the handlers a jump abandons: `return` pops every try body it is
# inside, and `last`/`next` pop the ones opened inside the loop they target. The pop is the runtime's
# `rt_pop_handler`, the same call try/catch emits on its normal and exceptional exits. Native-EH targets do not dispatch
# through that stack, but they push a marker node so a bare throw can tell an active user `try` from a hidden local
# cleanup region; the marker must be popped too.
subtest 'a return from a try body pops the handler or marker before returning' => sub {
    my $brocken = Brocken->new;
    my $mod     = $brocken->compile(<<'BROCKEN');
sub f() :returns(i64) {
    try {
        return 7;
    } catch ($e) {
        return 0;
    }
    return 2;
}
exit f();
BROCKEN
    my ($f) = grep { $_->name eq 'f' } $mod->functions->@*;
    ok( $f, 'found function f' );
    my $ir = $f->as_string;
    my $eh = Brocken::Jenny::Codegen::_native_eh_kind( $brocken->platform );
    if ($eh) {
        like( $ir, qr/call ptr \@Brocken::Runtime::rt_push_handler\(ptr %\d+\)/, 'native EH pushes a dispatch marker' );
    }
    like(
        $ir,
        qr/load ptr, ptr %\S+\n\s+call void \@Brocken::Runtime::rt_pop_handler\(ptr %\d+\)\n\s+ret i64 7/,
        'the try body drops the handler or marker before it returns 7'
    );
};

# A `next` inside the loop's try leaves the handler pushed. Only the stale-handler path returning 99 can terminate the
# buggy program, so the test is shaped to expose the leak without looping: the outer catch returns 7 when the throw
# reaches it and the inner catch returns 99 if the throw instead lands on the abandoned handler.
subtest 'next out of a try inside a loop pops the handler' => sub {
    answers( <<'BROCKEN', 7, 'a later throw reaches the outer catch, not the abandoned inner one' );
sub g() :returns(i64) {
    my i64 $sum = 0;
    try {
        for my $i (0, 1, 2, 3, 4) {
            try {
                if ($i == 2) { next; }
                $sum = $sum + $i;
            } catch ($e) {
                return 99;
            }
        }
        throw 9;
    } catch ($e) {
        return 7;
    }
    return 0;
}
exit g();
BROCKEN
};
subtest 'last out of a try inside a loop pops the handler' => sub {
    answers( <<'BROCKEN', 7, 'a later throw reaches the outer catch, not the abandoned inner one' );
sub g() :returns(i64) {
    my i64 $sum = 0;
    try {
        for my $i (0, 1, 2, 3, 4, 5) {
            try {
                if ($i == 5) { last; }
                $sum = $sum + $i;
            } catch ($e) {
                return 99;
            }
        }
        throw 9;
    } catch ($e) {
        return 7;
    }
    return 0;
}
exit g();
BROCKEN
};
done_testing;
