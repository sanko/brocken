use v5.42;
use Test2::V0;
use blib;
use Brocken;
use Brocken::Lindsay::IR;
use File::Temp            qw[tempdir];
use Scalar::Util          qw[weaken];
use Test2::Tools::Brocken qw[answers];

# This test measures in-process lowering reuse; isolate it from any ambient/default disk snapshot cache.
BEGIN {
    $ENV{BROCKEN_CACHE_DIR} = tempdir( CLEANUP => 1 );
    delete $ENV{BROCKEN_NO_DISK_CACHE};
}

sub find_function {
    my ( $mod, $name ) = @_;
    for my $f ( $mod->functions->@* ) {
        return $f if $f->name eq $name;
    }
    return undef;
}
subtest 'the runtime AST is lowered once and reused by later compiles' => sub {
    my $c = Brocken->new;
    is( $c->core_lowerings, 0, 'nothing lowered before the first compile' );
    my $first = $c->compile("exit 1;\n");
    is( $c->core_lowerings, 1, 'the first compile lowers the runtime' );
    my $second = $c->compile("exit 2;\n");
    is( $c->core_lowerings, 1, 'the second compile reuses the snapshot' );
    my $first_count = scalar $first->functions->@*;
    ok( $first_count > 200, 'the first module carries the runtime functions' );
    is( scalar $second->functions->@*, $first_count, 'the second module carries the same runtime functions' );
    ok( find_function( $second, 'Brocken::Runtime::bump_alloc' ), 'runtime allocator is in the second module' );
};
subtest 'dropping one module leaves the shared core IR intact' => sub {
    my $c          = Brocken->new;
    my $first      = $c->compile("say(\"first\"); exit 0;\n");
    my $weak_entry = find_function( $first, '_BROCKEN_ENTRY' );
    weaken($weak_entry);
    undef $first;
    ok( !defined $weak_entry, 'the dropped module entry is collected without a release call' );
    my $second    = $c->compile("say(\"second\"); exit 0;\n");
    my $allocator = find_function( $second, 'Brocken::Runtime::bump_alloc' );
    ok( $allocator && $allocator->blocks->@*, 'shared core function still has its blocks' );
    my $own = find_function( $second, '_BROCKEN_ENTRY' );
    ok( $own && $own->blocks->@*, 'the new module still has its own freshly lowered entry' );
};
subtest 'lowering-relevant configuration gets its own snapshot' => sub {
    my $before = $Brocken::core_lowerings;
    Brocken->new( fuel => 1234 )->compile("exit 0;\n");
    is( $Brocken::core_lowerings, $before + 1, 'a different fuel budget lowers the runtime again' );
    Brocken->new( fuel => 1234 )->compile("exit 0;\n");
    is( $Brocken::core_lowerings, $before + 1, 'the same configuration reuses that snapshot' );
};
subtest 'class dispatch is regenerated for each program' => sub {
    my $c   = Brocken->new;
    my $one = eval { $c->compile(<<'BROCKEN') };
class Alpha {
    field i64 $x :param;
}
my ptr $a = Alpha->new(x => 1);
exit $a->x;
BROCKEN
    ok( !$@, 'first class program compiled' ) or diag $@;
    my $two = eval { $c->compile(<<'BROCKEN') };
class Beta {
    field i64 $y :param;
    field i64 $z :param;
}
my ptr $b = Beta->new(y => 2, z => 3);
exit $b->y;
BROCKEN
    ok( !$@, 'second class program compiled' ) or diag $@;
    for my $pair ( [ $one, 'Alpha' ], [ $two, 'Beta' ] ) {
        my ( $mod, $label ) = @$pair;
        my $dispatch = find_function( $mod, 'Brocken::Runtime::gc_scan_class' );
        ok( $dispatch && $dispatch->blocks->@*, "$label has its own class dispatch" );
    }
};
subtest 'programs still run after a snapshot has been reused' => sub {
    answers( "exit 3;\n", 3, 'plain program' );
    answers( <<'BROCKEN', 9, 'class program' );
class Box {
    field i64 $v :param;
}
my ptr $b = Box->new(v => 9);
exit $b->v;
BROCKEN
};
done_testing;
