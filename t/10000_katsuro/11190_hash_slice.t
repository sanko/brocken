use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# Hash slices (spec 6.2): `@h{@keys}` reads and `@h{@keys} = @values` writes. The `@` sigil (rather than `%`) is what
# marks a slice, so it never collides with the single-element `%h{key}`. The keys inside the braces are a comma list or
# a single local array; the read answers a tag-7 list of the values in the keys' order, and a key the table does not
# hold yields undef. Wasm is excluded because string-literal keys need rodata, which the Wasm backend does not emit yet.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub answers ( $source, $want, $label ) { Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] ) }
subtest 'a slice reads the values for its keys in key order' => sub {
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; my i64 $t=0; for my $v (@h{"a","b"}) { $t=$t*10+$v; } exit $t;',
        12, 'the values follow the order of the keys, not the table' );
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; my i64 $t=0; for my $v (@h{"b","a"}) { $t=$t*10+$v; } exit $t;',
        21, 'the keys decide the order' );
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; my i64 $t=0; for my $v (@h{"a"}) { $t=$t+$v; } exit $t;',
        1, 'a one-key slice reads one value' );
};
subtest 'a missing key contributes undef' => sub {
    answers( 'my %h; %h{"a"}=1; my i64 $n=0; for my $v (@h{"a","z"}) { if (defined $v) { $n=$n+1; } } exit $n;',
        1, 'only the present key is defined' );
    answers( 'my %h; %h{"a"}=1; my i64 $n=0; for my $v (@h{"x","y"}) { if (defined $v) { $n=$n+1; } } exit $n;',
        0, 'an all-missing slice is all undef' );
};
subtest 'a slice accepts an array of keys' => sub {
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; my [String; 2] @k; @k[0]="b"; @k[1]="a"; my i64 $t=0; for my $v (@h{@k}) { $t=$t*10+$v; } exit $t;',
        21, 'the array supplies the keys in its own order' );
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; my [Any; 2] @k; @k[0]="a"; @k[1]="b"; my i64 $t=0; for my $v (@h{@k}) { $t=$t*10+$v; } exit $t;',
        12, 'boxed keys are unboxed to their string payload' );
};
subtest 'a slice store writes each key' => sub {
    answers( 'my %h; @h{"a","b"} = (1,2); exit %h{"a"}*10+%h{"b"};',     12, 'both keys take their values' );
    answers( 'my %h; @h{"a"} = 5; exit %h{"a"};',                        5,  'a lone scalar becomes a one-element list' );
    answers( 'my %h; %h{"z"}=9; @h{"a"} = 1; exit exists %h{"z"};',      1,  'a slice store does not clear other keys' );
    answers( 'my %h; @h{"a"} = 1; @h{"a"} = 2; exit %h{"a"};',           2,  'storing the same key again replaces it' );
};
subtest 'a key past the end of the values becomes undef' => sub {
    answers( 'my %h; @h{"a","b"} = (7); exit exists %h{"b"};', 1, 'the extra key exists' );
    answers( 'my %h; @h{"a","b"} = (7); exit defined %h{"b"};', 0, 'the extra key is undef' );
    answers( 'my %h; @h{"a","b"} = (7); my i64 $n=0; for my $v (@h{"a","b"}) { if (defined $v) { $n=$n+1; } } exit $n;',
        1, 'reading the slice back sees one defined value' );
};
subtest 'an extra value is ignored' => sub {
    answers( 'my %h; @h{"a"} = (1,2); exit %h{"a"};', 1, 'only the first value lands' );
};
subtest 'a slice store takes its values from an array' => sub {
    answers( 'my %h; my [i64; 2] @v; @v[0]=7; @v[1]=8; @h{"a","b"} = @v; exit %h{"a"}*10+%h{"b"};',
        78, 'the values follow the array order' );
    answers( 'my %h; my [String; 2] @k; @k[0]="a"; @k[1]="b"; my [i64; 2] @v; @v[0]=3; @v[1]=4; @h{@k} = @v; exit %h{"a"}*10+%h{"b"};',
        34, 'array keys pair with array values' );
};
subtest 'a slice store is an owning copy' => sub {
    answers( 'my %h; my %g; %g{"a"}=42; @h{"x"} = (%g{"a"}); %g{"a"}=7; exit %h{"x"};',
        42, 'the stored value survives the source being overwritten' );
    answers( 'my %h; { my Any $x = 20; @h{"k"} = ($x); } exit %h{"k"};',
        20, 'a stored box outlives the local it came from' );
};
subtest 'a large slice store grows the table without losing entries' => sub {
    my $keys   = join( ',', map {qq{"k$_"}} 0 .. 29 );
    my $values = join( ',', map { $_ + 1 } 0 .. 29 );
    answers( "my %h; \@h{$keys} = ($values); exit %h{\"k29\"};", 30, 'the last entry survived the rehashes' );
    answers( "my %h; \@h{$keys} = ($values); exit %h{\"k0\"};",  1,  'the first entry survived the rehashes' );
};
subtest 'a slice parses as an ordinary assignment target' => sub {
    my $c    = Brocken->new;
    my $prog = $c->parse('sub foo() :returns(i64) { my %h; @h{"a", "b"} = (1, 2); return 0; }');
    my $body = $prog->statements->[0]->body->statements;
    my $stmt = $body->[1];
    isa_ok( $stmt, ['Brocken::Katsuro::AST::Stmt::Assign'] );
    isa_ok( $stmt->target, ['Brocken::Katsuro::AST::Expr::HashSlice'] );
    is( $stmt->target->hash->sigil, '@', 'the target keeps the @ sigil' );
    is( scalar( $stmt->target->keys->@* ), 2, 'both keys are captured' );
    isa_ok( $stmt->expr, ['Brocken::Katsuro::AST::Expr::List'] );
};
subtest 'a compound slice assignment is rejected at compile time' => sub {
    my $c = Brocken->new;
    eval { $c->compile('my %h; @h{"a"} += 1;') };
    like( $@, qr/hash slice supports only plain assignment/, 'a compound op is not a slice store' );
};
done_testing;
