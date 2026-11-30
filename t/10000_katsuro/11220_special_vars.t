use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets node_binary];

# Perl special variables (spec 2.3). `$_` is the implicit `for` loop variable, `$a`/`$b` are the `sort` comparison
# variables, and `$@`/`$EVAL_ERROR` carry the last failing `try`'s payload. `sort`, `map` and `grep` all lower through
# an anonymous sub, so those snippets run everywhere except Wasm, whose backend has no `call_indirect`. `<=>` and the
# unsupported-variable errors need no closure and are checked on every target that can run here.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

# `@ARGV`/`%ENV` also run on Wasm, but only Node's import object can supply argv to a directly called entry: wasmtime's
# `--invoke` spends its trailing arguments on the entry's own parameters. Include the Wasm lane when Node is present.
my @process_targets = @native_targets;
push @process_targets, grep { $_->[0] =~ /wasm/ } executable_targets() if node_binary();

sub answers( $source, $want, $label, %args ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, %args, targets => [ @{ $args{targets} // [@native_targets] } ] );
}

# `<=>` is the ordering operator `sort` blocks are written with: -1, 0 or 1. It is an ordinary expression, so it runs
# on every target including Wasm.
subtest 'the spaceship operator answers -1, 0 or 1' => sub {
    answers( <<'BROCKEN', 111, 'orders three integer pairs', targets => [ executable_targets() ] );
my i64 $a = 1;
my i64 $b = 3;
my i64 $r = 0;
if (($a <=> $b) == -1) { $r = $r + 1; }
if (($a <=> $a) == 0) { $r = $r + 10; }
if (($b <=> $a) == 1) { $r = $r + 100; }
exit $r;
BROCKEN
    answers( <<'BROCKEN', 111, 'orders three float pairs', targets => [ executable_targets() ] );
my f64 $x = 2.5;
my f64 $y = 1.5;
my i64 $r = 0;
if (($y <=> $x) == -1) { $r = $r + 1; }
if (($x <=> $x) == 0) { $r = $r + 10; }
if (($x <=> $y) == 1) { $r = $r + 100; }
exit $r;
BROCKEN
};
subtest 'sort orders an i64 array through $a and $b' => sub {
    answers( <<'BROCKEN', 123, 'ascending with $a <=> $b' );
my [i64] @a;
push @a, 3;
push @a, 1;
push @a, 2;
my [i64] @b;
@b = sort { $a <=> $b } @a;
exit @b[0] * 100 + @b[1] * 10 + @b[2];
BROCKEN
    answers( <<'BROCKEN', 7, 'descending with $b <=> $a' );
my [i64] @a;
push @a, 3;
push @a, 1;
push @a, 2;
my [i64] @b;
@b = sort { $b <=> $a } @a;
my i64 $r = 0;
if (@b[0] == 3) { $r = $r + 1; }
if (@b[1] == 2) { $r = $r + 2; }
if (@b[2] == 1) { $r = $r + 4; }
exit $r;
BROCKEN
    answers( <<'BROCKEN', 31, 'places duplicates in order' );
my [i64] @a;
push @a, 2;
push @a, 1;
push @a, 1;
push @a, 3;
push @a, 2;
my [i64] @b;
@b = sort { $a <=> $b } @a;
my i64 $r = 0;
if (@b[0] == 1) { $r = $r + 1; }
if (@b[1] == 1) { $r = $r + 2; }
if (@b[2] == 2) { $r = $r + 4; }
if (@b[3] == 2) { $r = $r + 8; }
if (@b[4] == 3) { $r = $r + 16; }
exit $r;
BROCKEN
};
subtest 'the sort block closes over an outer variable' => sub {
    answers( <<'BROCKEN', 7, 'the captured key drives the comparison' );
my [i64] @a;
push @a, 1;
push @a, 2;
push @a, 3;
my i64 $sign = -1;
my [i64] @b;
@b = sort { $sign * ($a <=> $b) } @a;
my i64 $r = 0;
if (@b[0] == 3) { $r = $r + 1; }
if (@b[1] == 2) { $r = $r + 2; }
if (@b[2] == 1) { $r = $r + 4; }
exit $r;
BROCKEN
};
subtest 'the implicit loop variable is $_' => sub {
    answers( <<'BROCKEN', 6, 'a flat list' );
my i64 $sum = 0;
for (1, 2, 3) {
    $sum = $sum + $_;
}
exit $sum;
BROCKEN
    answers( <<'BROCKEN', 6, 'a range' );
my i64 $sum = 0;
for (1 .. 3) {
    $sum = $sum + $_;
}
exit $sum;
BROCKEN
    answers( <<'BROCKEN', 6, 'a fixed-size array' );
my [i64; 3] @a;
@a[0] = 1;
@a[1] = 2;
@a[2] = 3;
my i64 $sum = 0;
foreach (@a) {
    $sum = $sum + $_;
}
exit $sum;
BROCKEN
};
subtest '$@ carries the last failing try payload' => sub {
    answers( <<'BROCKEN', 3, 'set after a failure and cleared by a later success' );
try { throw 5; } catch ($e) { }
my i64 $r = 0;
if ($@ eq "5") { $r = $r + 1; }
try { my i64 $y = 2; } catch ($e) { }
if ($@ eq "") { $r = $r + 2; }
exit $r;
BROCKEN
    answers( <<'BROCKEN', 9, 'a die message reads through the long alias $EVAL_ERROR' );
try { die "boom"; } catch ($e) { }
if ($EVAL_ERROR eq "boom") { exit 9; }
exit 0;
BROCKEN
    answers( <<'BROCKEN', 1, 'reads as the empty string before any failure' );
if ($@ eq "") { exit 1; }
exit 0;
BROCKEN
};
subtest '$$ and $! read process state' => sub {
    answers( <<'BROCKEN', 0, 'the process id is positive' );
my i64 $pid = $$;
exit $pid > 0 ? 0 : 1;
BROCKEN
    answers( <<'BROCKEN', 3, '$PID is the same value as $$' );
if ($PID == $$) { exit 3; }
exit 0;
BROCKEN
    answers( <<'BROCKEN', 5, 'errno is a non-negative integer' );
if ($! >= 0) { exit 5; }
exit 0;
BROCKEN
    answers( <<'BROCKEN', 7, '$ERRNO is the same value as $!' );
if ($ERRNO == $!) { exit 7; }
exit 0;
BROCKEN
};
subtest '@ARGV reads the process arguments' => sub {
    answers( <<'BROCKEN', 15, 'count and indexed arguments', targets => \@process_targets, runner => 'node', args => [qw[alpha beta gamma]] );
my i64 $r = 0;
if (@ARGV == 3) { $r = $r + 1; }
if ($ARGV[0] eq "alpha") { $r = $r + 2; }
if ($ARGV[1] eq "beta") { $r = $r + 4; }
if ($ARGV[2] eq "gamma") { $r = $r + 8; }
exit $r;
BROCKEN
};
subtest '%ENV reads the process environment' => sub {
    answers(
        <<'BROCKEN', 7, 'present and absent keys', targets => \@process_targets, runner => 'node', env => { BROCKEN_TEST_ENV => 'value', BROCKEN_TEST_OTHER => 'second' } );
my i64 $r = 0;
if ($ENV{"BROCKEN_TEST_ENV"} eq "value") { $r = $r + 1; }
if ($ENV{"BROCKEN_TEST_OTHER"} eq "second") { $r = $r + 2; }
if ($ENV{"BROCKEN_TEST_ABSENT"} eq "") { $r = $r + 4; }
exit $r;
BROCKEN
};
subtest 'unsupported special variables are a clear compile error' => sub {

    # `@_` is now supported, but only inside a variadic sub (`sub f { ... }`). Anywhere else it has no binding, so the
    # lowerer reports the unknown array rather than letting a read of it silently become `undef`.
    my $ok = eval { Brocken->new->compile('sub f() { return 1; } my i64 $x = @_[0]; exit $x;'); 1 };
    ok( !$ok, '`@_` outside a variadic sub is rejected' );
    like( $@, qr/Unknown array variable '\@_'/, 'and names the missing binding' );

    # Every punctuation `$` spelling the lexer recognizes is reserved, even when it is not implemented. The error now
    # distinguishes a known-but-unsupported variable from a typo.
    $ok = eval { Brocken->new->parse('my $x = $;'); 1 };
    ok( !$ok, 'a reserved punctuation special is rejected' );
    like( $@, qr/reserved but not implemented.*subscript separator/, 'and names what it stands for' );
};
subtest 'the registry covers every lexer-emitted special spelling' => sub {
    use Brocken::Katsuro::Special;

    # ASCII punctuation, excluding word characters and whitespace, is exactly the `$[^\w\s]` family the lexer emits.
    my @punctuation = map {chr} 33 .. 47, 58 .. 64, 91 .. 96, 123 .. 126;
    for my $punct (@punctuation) {
        my $spelling = '$' . $punct;
        my $entry    = Brocken::Katsuro::Special::special_status($spelling);
        ok( $entry,                   "$spelling is reserved" );
        ok( defined $entry->{status}, "$spelling has a lowering status" ) if $entry;
    }
    for my $letter ( 'A' .. 'Z' ) {
        my $spelling = "\$^$letter";
        ok( Brocken::Katsuro::Special::special_status($spelling), "$spelling is reserved" );
    }
    for my $digits ( 0 .. 9, 10, 99 ) {
        my $spelling = "\$$digits";
        ok( Brocken::Katsuro::Special::special_status($spelling), "$spelling is reserved" );
    }
    my @supported = ( qw[$@ $! $$ @ARGV %ENV], '$1', '$9', '$&', q{$'}, q{$`}, '$+' );
    for my $spelling (@supported) {
        my $entry = Brocken::Katsuro::Special::special_status($spelling);
        ok( $entry && $entry->{status} ne 'unsupported', "$spelling remains supported" );
    }
};
done_testing;
