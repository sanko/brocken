use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;

# The Perceus pass is a middle-end rewrite: it consumes the RC instructions and lexical loads emitted by Katsuro and
# records the ownership facts it inferred on the module. These tests pin the shape of that rewrite without depending
# on a particular host allocator or on native execution.
sub find_function {
    my ( $mod, $name ) = @_;
    for my $f ( $mod->functions->@* ) {
        return $f if $f->name eq $name;
    }
    return undef;
}

sub opcode_count {
    my ( $ir, $opcode ) = @_;
    my $n = () = $ir =~ /^\s*\Q$opcode\E\b/mg;
    return $n;
}
subtest 'a terminal owned local becomes an affine move on return' => sub {
    my $m = Brocken->new->compile(<<'BROCKEN');
sub mk() :returns(Any) { my Any $u = 7; return $u; }
exit mk();
BROCKEN
    ok( !$@, 'compiled the returning function' ) or diag $@;
    my $mk = find_function( $m, 'mk' );
    ok( $mk, 'found mk' );
    my $ir = $mk->as_string;
    is( opcode_count( $ir, 'incref' ), 1, 'the initial box still takes the local reference' );
    is( opcode_count( $ir, 'decref' ), 0, 'the paired return-time release is elided' );
    my $ann = $m->perceus_annotations->{mk};
    ok( $ann, 'mk has ownership annotations' );
    cmp_ok( $ann->{elided_rc_pairs},                 '>=', 1, 'one net-zero RC pair was removed' );
    cmp_ok( scalar keys %{ $ann->{terminal_moves} }, '>=', 1, 'the returned slot is recorded as a terminal move' );
};
subtest 'a call before the return does not block the terminal move' => sub {
    my $m = Brocken->new->compile(<<'BROCKEN');
sub peek(Any $v) :returns(i64) { return 0; }
sub f() :returns(Any) { my Any $a = 7; peek($a); return $a; }
exit f();
BROCKEN
    ok( !$@, 'compiled the value-use function' ) or diag $@;
    my $f  = find_function( $m, 'f' );
    my $ir = $f->as_string;
    is( opcode_count( $ir, 'incref' ), 1, 'only the local reference remains' );
    is( opcode_count( $ir, 'decref' ), 0, 'the return-time release is elided after the call' );
    cmp_ok( $m->perceus_annotations->{f}{elided_rc_pairs}, '>=', 1, 'the pair after the call was cancelled' );
};
subtest 'an unchanged parameter is inferred as borrowed' => sub {
    my $m = Brocken->new->compile(<<'BROCKEN');
sub use_it(Any $v) :returns(Any) { return $v; }
exit use_it(7);
BROCKEN
    ok( !$@, 'compiled the borrowing function' ) or diag $@;
    my $ann = $m->perceus_annotations->{use_it};
    ok( $ann,                          'use_it has ownership annotations' );
    ok( $ann->{borrowed_params}{'%v'}, "v keeps the caller's borrow" );
};
subtest 'an overwritten parameter is not inferred as borrowed' => sub {
    my $m = Brocken->new->compile(<<'BROCKEN');
sub replace(Any $v) :returns(Any) { my Any $fresh = 7; $v = $fresh; return $v; }
exit replace(1);
BROCKEN
    ok( !$@, 'compiled the overwriting function' ) or diag $@;
    my $ann = $m->perceus_annotations->{replace};
    ok( $ann,                           'replace has ownership annotations' );
    ok( !$ann->{borrowed_params}{'%v'}, 'v no longer borrows its original argument' );
};
subtest 'a non-return RC pair is kept for weak ownership semantics' => sub {
    my $m = Brocken->new->compile(<<'BROCKEN');
my ptr $hb = Brocken::heap_base();
{
    my $tmp = 88;
    my Any $x :weak = $tmp;
    builtin::unweaken($x);
}
exit Brocken::Runtime::suspect_count($hb);
BROCKEN
    ok( !$@, 'compiled the unweaken program' ) or diag $@;
    my $entry = find_function( $m, '_BROCKEN_ENTRY' );
    my $ir    = $entry->as_string;
    is( opcode_count( $ir, 'incref' ), 2, 'the local and the unweaken each take a reference' );
    is( opcode_count( $ir, 'decref' ), 2, 'both references are still released at scope exit' );
    is( $m->perceus_annotations->{_BROCKEN_ENTRY}{elided_rc_pairs}, 0, 'a net-zero pair without a return is left observable to suspect tracking' );
};
done_testing;
