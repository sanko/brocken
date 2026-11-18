use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets wasm_platform];

# An anonymous sub becomes a closure value whose environment record and captured cells live on the managed heap, and a
# call through it is an indirect call. The Wasm backend has no `call_indirect` (and no working function-address
# materialisation), so the runtime answers run on every executable target except Wasm.
my @targets = grep { $_->[0] !~ /wasm/ } executable_targets();

sub answers( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@targets] );
}

subtest 'a sub that captures nothing is still a callable value' => sub {
    answers( <<'BROCKEN', 7, 'a non-capturing sub returns its constant' );
my $f = sub { return 7; };
exit $f();
BROCKEN
    answers( <<'BROCKEN', 3, 'an immediately-called sub' );
exit (sub { return 3; })();
BROCKEN
};

subtest 'a closure reads and writes the cell it captured' => sub {
    answers( <<'BROCKEN', 5, 'a closure reads an enclosing local' );
my i64 $n = 5;
my $f = sub { return $n; };
exit $f();
BROCKEN
    answers( <<'BROCKEN', 5, 'a closure mutates an enclosing local' );
my i64 $n = 1;
my $f = sub { $n = $n + 4; };
$f();
exit $n;
BROCKEN
    answers( <<'BROCKEN', 9, 'a closure captures a parameter of the enclosing sub' );
sub make(i64 $n) { return sub { return $n; }; }
my $f = make(9);
exit $f();
BROCKEN
};

subtest 'each closure instance owns its own cell' => sub {
    answers( <<'BROCKEN', 131, 'two counters from the same factory stay independent' );
sub counter(i64 $start) {
    my i64 $n = $start;
    return sub { $n = $n + 1; return $n; };
}
my $a = counter(0);
my $b = counter(10);
my i64 $x = $a();
my i64 $y = $a();
my i64 $z = $b();
exit $x * 100 + $y * 10 + $z;
BROCKEN
};

subtest 'closures nest and capture transitively' => sub {
    answers( <<'BROCKEN', 1, 'three levels deep' );
my i64 $n = 1;
my $f = sub {
    my $g = sub {
        my $h = sub { return $n; };
        return $h();
    };
    return $g();
};
exit $f();
BROCKEN
};

subtest 'a closure outlives the call that produced it' => sub {
    answers( <<'BROCKEN', 105, 'a returned closure is called after its maker returns' );
sub make(i64 $n) { return sub { return $n + 100; }; }
my $f = make(5);
my i64 $r = $f();
exit $r;
BROCKEN
};

subtest 'a closure travels through an Any parameter' => sub {
    answers( <<'BROCKEN', 8, 'a closure passed as Any and called indirectly' );
sub apply(Any $f) { return $f(); }
my i64 $n = 8;
my $g = sub { return $n; };
exit apply($g);
BROCKEN
};

subtest 'a closure captures a string' => sub {
    answers( <<'BROCKEN', 42, 'a captured String compares with eq' );
my String $s = "hi";
my $f = sub { if ($s eq "hi") { return 42; } return 0; };
exit $f();
BROCKEN
    answers( <<'BROCKEN', 1, 'a closure takes a String argument' );
my $f = sub (String $s) :returns(i64) { if ($s eq "yo") { return 1; } return 0; };
exit $f("yo");
BROCKEN
};

subtest 'a closure can call itself' => sub {
    answers( <<'BROCKEN', 120, 'a recursive closure' );
my $fact;
$fact = sub (i64 $n) :returns(i64) {
    if ($n <= 1) { return 1; }
    return $n * $fact($n - 1);
};
exit $fact(5);
BROCKEN
};

subtest 'a method closure captures $self and its own locals' => sub {
    answers( <<'BROCKEN', 15, 'a method closure captures $self' );
class Counter {
    field i64 $n :param :reader;
    method adder() { return sub (i64 $x) :returns(i64) { return $self->n() + $x; }; }
}
my $c = Counter->new(n => 10);
my $f = $c->adder();
exit $f(5);
BROCKEN
    answers( <<'BROCKEN', 107, 'a method closure captures $self and a local' );
class Counter {
    field i64 $n :param :reader;
    method make() { my i64 $base = 100; return sub { return $base + $self->n(); }; }
}
my $c = Counter->new(n => 7);
my $f = $c->make();
exit $f();
BROCKEN
};

subtest 'a closure body runs ordinary control flow over its capture' => sub {
    answers( <<'BROCKEN', 10, 'a while loop inside a closure reads the capture' );
sub make(i64 $n) {
    return sub {
        my i64 $sum = 0;
        my i64 $i = 0;
        while ($i < $n) { $sum = $sum + $i; $i = $i + 1; }
        return $sum;
    };
}
my $f = make(5);
exit $f();
BROCKEN
};

subtest 'the Wasm target rejects closures' => sub {
    my $ok = eval { Brocken->new( platform => wasm_platform() )->compile('my $f = sub { return 1; }; exit $f();'); 1 };
    ok( !$ok, 'a called closure does not compile for Wasm' );
    like( $@, qr/Wasm/, 'the error names the Wasm target' );

    $ok = eval { Brocken->new( platform => wasm_platform() )->compile('my $f = sub { return 1; }; exit 0;'); 1 };
    ok( !$ok, 'an uncalled closure is rejected too' );
};

subtest 'unsupported closure forms are rejected rather than miscompiled' => sub {
    my $ok = eval {
        Brocken->new->compile('my $f = sub (i64 $n = 42) :returns(i64) { return $n; }; exit $f();');
        1;
    };
    ok( !$ok, 'a default parameter on an anonymous sub is an error' );
    like( $@, qr/[Dd]efault parameter/, 'the error names the default parameter' );

    $ok = eval {
        Brocken->new->compile('for my $i (0 .. 2) { my $f = sub { return $i; }; } exit 0;');
        1;
    };
    ok( !$ok, 'capturing a for-range loop variable is an error' );
    like( $@, qr/heap cell/, 'the error explains the missing cell' );
};

done_testing;
