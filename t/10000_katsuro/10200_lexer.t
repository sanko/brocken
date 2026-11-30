use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Test2::Tools::Brocken qw[run_exec];
use Brocken::Katsuro::Lexer;
#
subtest 'Katsuro Lexer: Tokenizer and gradual typing' => sub {
    my $source = <<'BROCKEN';
    use feature 'brocken_native_types';

    sub allocate_raw( i64 $size ) : NativeReturn(ptr) {
        # Bump allocator
        my ptr $cursor = $Brocken::Runtime::heap_cursor;
        my ptr $next   = Brocken::ptr_add($cursor, $size);

        if (Brocken::ptr_cmp_gt($next, $Brocken::Runtime::heap_limit)) {
            return gc_alloc_slow($size);
        }

        $Brocken::Runtime::heap_cursor = $next;
        return $cursor;
    }
BROCKEN
    my $lexer  = Brocken::Katsuro::Lexer->new( source => $source );
    my $tokens = $lexer->lex();
    is ref $tokens, 'ARRAY', 'lex returned array ref';

    # Let's inspect some crucial tokens for self-hosting standard library constructs
    my @idents   = grep { $_->{type} eq 'IDENT' } @$tokens;
    my @keywords = grep { $_->{type} eq 'KEYWORD' } @$tokens;
    my @vars     = grep { $_->{type} eq 'VAR' } @$tokens;

    # Exposes native types as keywords
    ok( ( grep { $_->{value} eq 'i64' } @keywords ), 'Recognizes native unboxed type i64' );
    ok( ( grep { $_->{value} eq 'ptr' } @keywords ), 'Recognizes native pointer type ptr' );

    # Lexes standard Perl sigils cleanly
    ok( ( grep { $_->{value} eq '$size' } @vars ), 'Lexes standard variable $size' );

    # Lexes dynamic memory intrinsics using the package qualified pseudo-namespace
    ok( ( grep { $_->{value} eq 'Brocken::ptr_add' } @idents ), 'Lexes package-qualified builtin Brocken::ptr_add as IDENT' );
    ok( ( grep { $_->{value} eq '$Brocken::Runtime::heap_cursor' } @vars ),
        'Lexes package-qualified global variable $Brocken::Runtime::heap_cursor' );

    # Check that EOF token exists
    is( $tokens->[-1]{type}, 'EOF', 'Token stream ends with EOF sentinel' );
};
subtest 'Lexer error includes filename' => sub {
    my $lexer = Brocken::Katsuro::Lexer->new( source => "my i64 \$x = \x80;", filename => 'test.br' );
    my $err   = dies { $lexer->lex() };
    ok $err, 'lex error thrown';
    like $err, qr/test\.br/, 'error mentions filename';
    like $err, qr/line 1/,   'error mentions line';
    like $err, qr/col 13/,   'error mentions col';
};
subtest 'Lexer error default filename' => sub {
    my $lexer = Brocken::Katsuro::Lexer->new( source => "\x80" );
    my $err   = dies { $lexer->lex() };
    like $err, qr/\(eval\)/, 'default filename is (eval)';
};
subtest 'FLOAT token for float literals' => sub {
    my $lexer  = Brocken::Katsuro::Lexer->new( source => '42.5 + 3.0' );
    my $tokens = $lexer->lex();
    my @floats = grep { $_->{type} eq 'FLOAT' } @$tokens;
    my @nums   = grep { $_->{type} eq 'NUM' } @$tokens;
    is scalar @floats,      2,    'two FLOAT tokens found';
    is $floats[0]->{value}, 42.5, 'first FLOAT value is 42.5';
    is $floats[1]->{value}, 3.0,  'second FLOAT value is 3.0';
    is scalar @nums,        0,    'no NUM tokens from float literals';
};
subtest 'no is a keyword for compatibility pragmas' => sub {
    my $lexer    = Brocken::Katsuro::Lexer->new( source => 'no strict; no warnings;' );
    my $tokens   = $lexer->lex();
    my @keywords = grep { $_->{type} eq 'KEYWORD' } @$tokens;
    is( [ map { $_->{value} } @keywords ], [qw[no no]], 'both no tokens are KEYWORD' );
};
subtest 'version literals for use VERSION' => sub {
    my $lexer    = Brocken::Katsuro::Lexer->new( source => 'use v5.42; use 5.004;' );
    my $tokens   = $lexer->lex();
    my @versions = grep { $_->{type} eq 'VERSION' || $_->{type} eq 'FLOAT' } @$tokens;
    is( [ map { $_->{type} } @versions ],  [qw[VERSION FLOAT]], 'v-string and decimal version token kinds' );
    is( [ map { $_->{value} } @versions ], [ 'v5.42', 5.004 ],  'version values are preserved' );
};
subtest 'FLOAT/NUM disambiguation: integer after float' => sub {
    my $lexer  = Brocken::Katsuro::Lexer->new( source => '3.14 99' );
    my $tokens = $lexer->lex();
    is $tokens,
        [
        { col => 1, line => 1, type => 'FLOAT', value => 3.14 },
        { col => 6, line => 1, type => 'NUM',   value => 99 },
        { col => 8, line => 1, type => 'EOF',   value => '' }
        ],
        'lexed $tokens';
};
subtest 'STRING token decodes backslash escapes' => sub {
    my $lexer  = Brocken::Katsuro::Lexer->new( source => q{"line\nnext\tend\\slash\"quote"} );
    my $tokens = $lexer->lex();
    my ($str)  = grep { $_->{type} eq 'STRING' } @$tokens;
    is( $str->{value}, "line\nnext\tend\\slash\"quote", 'escapes are decoded, not left literal' );
    my $lexer2 = Brocken::Katsuro::Lexer->new( source => q{'single\ttab'} );
    my ($str2) = grep { $_->{type} eq 'STRING' } @{ $lexer2->lex() };
    is( $str2->{value}, "single\ttab", 'single-quoted escapes decoded too' );
};
subtest 'FLOAT token for exponent and leading-dot notation' => sub {
    my $lexer  = Brocken::Katsuro::Lexer->new( source => '1e-5 2.5E10 .5 3.0e2' );
    my $tokens = $lexer->lex();
    my @floats = grep { $_->{type} eq 'FLOAT' } @$tokens;
    my @nums   = grep { $_->{type} eq 'NUM' } @$tokens;
    is( scalar @floats,      4,      'all four literals are FLOAT' );
    is( $floats[0]->{value}, 1e-5,   '1e-5' );
    is( $floats[1]->{value}, 2.5e10, '2.5E10' );
    is( $floats[2]->{value}, 0.5,    '.5' );
    is( $floats[3]->{value}, 300,    '3.0e2' );
    is( scalar @nums,        0,      'no NUM tokens' );
};
subtest 'Lexer recognizes ||= as a single operator' => sub {
    my $lexer  = Brocken::Katsuro::Lexer->new( source => 'my i64 $x = 0; $x ||= 5;' );
    my $tokens = $lexer->lex();
    my @ops    = map { $_->{value} } grep { $_->{type} eq 'OP' } @$tokens;
    ok( ( grep { $_ eq '||=' } @ops ), '||= is lexed as one operator' );
    is( scalar( grep { $_ eq '||' } @ops ), 0, 'no bare || token produced' );
};
subtest 'Lexer recognizes // and //= as single operators' => sub {
    my $lexer  = Brocken::Katsuro::Lexer->new( source => 'my i64 $y = 1; my i64 $x = 0; $x //= $y // 5;' );
    my $tokens = $lexer->lex();
    my @ops    = map { $_->{value} } grep { $_->{type} eq 'OP' } @$tokens;
    ok( ( grep { $_ eq '//=' } @ops ), '//= is lexed as one operator' );
    ok( ( grep { $_ eq '//' } @ops ),  '// is lexed as one operator' );
    is( scalar( grep { $_ eq '/' } @ops ), 0, 'no bare / token produced for // or //=' );
};
subtest 'Lexer recognizes ++ and -- as single operators' => sub {
    my $lexer  = Brocken::Katsuro::Lexer->new( source => 'my i64 $x = 0; $x++; --$x;' );
    my $tokens = $lexer->lex();
    my @ops    = map { $_->{value} } grep { $_->{type} eq 'OP' } @$tokens;
    ok( ( grep { $_ eq '++' } @ops ), '++ is lexed as one operator' );
    ok( ( grep { $_ eq '--' } @ops ), '-- is lexed as one operator' );
    is( scalar( grep { $_ eq '-' } @ops ), 0, 'no bare - token produced for --' );
};
subtest 'historical numeric spellings' => sub {
    my $lexer    = Brocken::Katsuro::Lexer->new( source => '0b1010 0xFF 0755 1_000 1_000.5 0..3' );
    my @tokens   = grep { $_->{type} ne 'EOF' } @{ $lexer->lex() };
    my @literals = grep { $_->{type} eq 'NUM' || $_->{type} eq 'FLOAT' } @tokens;
    is(
        [ map { $_->{type} } @literals ],
        [qw[NUM NUM NUM NUM FLOAT NUM NUM]],
        'binary, hex, octal, separated integer, separated float and a range endpoint are recognized'
    );
    is(
        [ map { 0 + $_->{value} } @literals ],
        [ 10, 255, 493, 1000, 1000.5, 0, 3 ],
        'separators are removed and the historical bases are converted to values'
    );
    is( [ map { $_->{value} } grep { $_->{type} eq 'OP' } @tokens ], ['..'], '0..3 still lexes as a range' );
};
subtest 'invalid octal digits are rejected' => sub {
    for my $bad ( '08', '0_8', '018', '0_1_8' ) {
        my $lexer = Brocken::Katsuro::Lexer->new( source => $bad );
        my $err   = dies { $lexer->lex() };
        ok( $err, "$bad is rejected" );
        like( $err, qr/Invalid octal digit '8'/, "$bad names the bad digit" ) if $err;
    }
};
subtest 'mutex, condvar, rwlock, barrier, and lock keywords' => sub {
    my $lexer = Brocken::Katsuro::Lexer->new(
        source => 'my mutex $mu; my condvar $cv; my rwlock $rw; my barrier $bar; lock ($mu) { } read_lock ($rw) { } write_lock ($rw) { }' );
    my $tokens   = $lexer->lex();
    my @keywords = map { $_->{value} } grep { $_->{type} eq 'KEYWORD' } @$tokens;
    ok( ( grep { $_ eq 'mutex' } @keywords ),      'mutex lexes as a type keyword' );
    ok( ( grep { $_ eq 'condvar' } @keywords ),    'condvar lexes as a type keyword' );
    ok( ( grep { $_ eq 'rwlock' } @keywords ),     'rwlock lexes as a type keyword' );
    ok( ( grep { $_ eq 'barrier' } @keywords ),    'barrier lexes as a type keyword' );
    ok( ( grep { $_ eq 'lock' } @keywords ),       'lock lexes as a statement keyword' );
    ok( ( grep { $_ eq 'read_lock' } @keywords ),  'read_lock lexes as a statement keyword' );
    ok( ( grep { $_ eq 'write_lock' } @keywords ), 'write_lock lexes as a statement keyword' );
};
#
subtest 'once, semaphore, and permit keywords' => sub {
    my $lexer    = Brocken::Katsuro::Lexer->new( source => 'my once $o; my semaphore $s; once ($o) { } permit ($s) { }' );
    my $tokens   = $lexer->lex();
    my @keywords = map { $_->{value} } grep { $_->{type} eq 'KEYWORD' } @$tokens;
    ok( ( grep { $_ eq 'once' } @keywords ),      'once lexes as a type and scope keyword' );
    ok( ( grep { $_ eq 'semaphore' } @keywords ), 'semaphore lexes as a type keyword' );
    ok( ( grep { $_ eq 'permit' } @keywords ),    'permit lexes as a statement keyword' );
};
done_testing;
