use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[answers executable_targets];
my @targets        = executable_targets();
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } @targets;

sub find_function {
    my ( $module, $name ) = @_;
    for my $f ( $module->functions->@* ) {
        return $f if $f->name eq $name;
    }
    return undef;
}
subtest 'parser stamps one stable slot per state declaration' => sub {
    my $prog = Brocken->new->parse('state i64 $x = 1; state Any $y ||= 2; state $z;');
    my @decl = $prog->statements->@*;
    is( scalar @decl,                     3,                       'three declarations parsed' );
    is( [ map { $_->storage } @decl ],    [qw[state state state]], 'all are state declarations' );
    is( [ map { $_->state_slot } @decl ], [ 0, 1, 2 ],             'slots are stable and consecutive' );
    is( [ map { $_->init_op } @decl ],    [ '=', '||=', '=' ],     'initializer operators are recorded' );
    is( [ map { $_->type } @decl ],       [ 'i64', 'Any', 'Any' ], 'declared types are preserved' );
};
subtest 'state only accepts scalar declarations' => sub {
    my @cases = (
        [ 'state [i64; 3] @xs;',      qr/arrays and list declarations are not supported/ ],
        [ 'state ($a, $b) = (1, 2);', qr/arrays and list declarations are not supported/ ],
        [ 'state i64 @xs;',           qr/scalar variables only/ ],
        [ 'state i64 %h;',            qr/scalar variables only/ ]
    );
    for my $case (@cases) {
        my ( $src, $want ) = @$case;
        my $ok = eval { Brocken->new->parse($src); 1 };
        ok( !$ok, "rejected: $src" );
        like( $@, $want, 'error explains the restriction' );
    }
};
subtest 'lowering builds a lazy per-isolate table with one cell per slot' => sub {
    my $module = Brocken->new->compile(<<'BROCKEN');
sub counter() :returns(i64) {
    state i64 $n = 7;
    $n = $n + 1;
    return $n;
}
exit counter() * 10 + counter();
BROCKEN
    ok( !$@, 'compiled the state function' ) or diag $@;
    my $f = find_function( $module, 'counter' );
    ok( $f, 'found counter' );
    my $ir = $f->as_string;
    like( $ir, qr/%__state_table\.addr = alloca ptr/,                           'the table pointer is cached per call' );
    like( $ir, qr/add ptr %\w+, i64 232/,                                       'the table lives at ICB::STATE_TABLE' );
    like( $ir, qr/state_table_lookup/,                                          'an unset cache looks up the ICB field' );
    like( $ir, qr/state_table_alloc/,                                           'a null table is allocated lazily' );
    like( $ir, qr/call ptr \@Brocken::Runtime::bump_alloc\(ptr %\w+, i64 16\)/, 'one declaration allocates one 16-byte guard/value cell' );
    like( $ir, qr/add ptr %\w+, i64 0/,                                         'the guard is at offset 0' );
    like( $ir, qr/add ptr %\w+, i64 8/,                                         'the value is at offset 8' );
    like( $ir, qr/state_init/,                                                  'the initializer has its own block' );
    like( $ir, qr/store i64 7/,                                                 'the initializer stores the declared value' );
    unlike( $ir, qr/^\s*%\w+ = phi\b/m, 'the lazy lookup uses no SSA phi the back ends cannot lower' );
    my $two = Brocken->new->compile(<<'BROCKEN');
sub both() :returns(i64) {
    state i64 $a = 1;
    state i64 $b = 2;
    return $a + $b;
}
exit both();
BROCKEN
    ok( !$@, 'compiled two state declarations' ) or diag $@;
    my $ir2 = find_function( $two, 'both' )->as_string;
    like( $ir2, qr/bump_alloc\(ptr %\w+, i64 32\)/, 'two declarations reserve two cells' );
    like( $ir2, qr/add ptr %\w+, i64 16/,           'the second guard is at offset 16' );
    like( $ir2, qr/add ptr %\w+, i64 24/,           'the second value is at offset 24' );
};
subtest 'initialization happens once across recursive calls' => sub {
    answers( <<'BROCKEN', 45, 'a recursive call does not reinitialize state' );
sub tick(i64 $n) :returns(i64) {
    state i64 $count = 0;
    $count = $count + 1;
    if ($n <= 0) { return $count; }
    return tick($n - 1);
}
exit tick(3) * 10 + tick(0);
BROCKEN
};
subtest 'initialization happens once across loop iterations and later calls' => sub {
    answers( <<'BROCKEN', 36, 'the guard survives loops and re-entry' );
sub sum() :returns(i64) {
    state i64 $n = 0;
    my i64 $i = 0;
    while ($i < 3) {
        $n = $n + $i;
        $i = $i + 1;
    }
    return $n;
}
exit sum() * 10 + sum();
BROCKEN
};
subtest 'separate declarations keep separate persistent values' => sub {
    answers( <<'BROCKEN', 28, 'two slots persist independently across calls' );
sub bump() :returns(i64) {
    state i64 $a = 1;
    state i64 $b = 10;
    $a = $a + 1;
    $b = $b + 1;
    return $a + $b;
}
exit bump() + bump();
BROCKEN
};
subtest '||= rechecks the persistent value on every call' => sub {
    answers( <<'BROCKEN', 133, 'the initializer runs again only when the value is false' );
sub tick() :returns(i64) {
    state i64 $n = 0;
    $n = $n + 1;
    return $n;
}
sub f() :returns(i64) {
    state i64 $x ||= tick();
    return $x * 10 + tick();
}
exit f() * 10 + f();
BROCKEN
};
subtest 'Any state persists and owns its value' => sub {
    answers( <<'BROCKEN', 67, 'a persistent Any box is readable on later calls' );
sub stamp() :returns(i64) {
    state Any $v = 5;
    $v = $v + 1;
    return $v;
}
exit stamp() * 10 + stamp();
BROCKEN
    answers( <<'BROCKEN', 1, 'an owned state box keeps its source alive' );
sub hold() {
    my $tmp = 88;
    state Any $kept = $tmp;
}
my ptr $hb = Brocken::heap_base();
hold();
exit Brocken::Runtime::suspect_count($hb);
BROCKEN
    answers( <<'BROCKEN', 0, 'a weak state box takes no reference' );
sub hold() {
    my $tmp = 88;
    state Any $kept :weak = $tmp;
}
my ptr $hb = Brocken::heap_base();
hold();
exit Brocken::Runtime::suspect_count($hb);
BROCKEN
};
subtest 'a closure captures the persistent cell' => sub {
    answers( <<'BROCKEN', 122, 'two closures made by the same sub share one state slot', targets => [@native_targets] );
sub make() {
    state i64 $n = 10;
    return sub () :returns(i64) { $n = $n + 1; return $n; };
}
my $a = make();
my $b = make();
exit $a() * 10 + $b();
BROCKEN
    answers( <<'BROCKEN', 67, 'state declared inside an anonymous sub persists', targets => [@native_targets] );
sub make() {
    return sub () :returns(i64) { state i64 $n = 5; $n = $n + 1; return $n; };
}
my $a = make();
my $b = make();
exit $a() * 10 + $b();
BROCKEN
};
done_testing;
