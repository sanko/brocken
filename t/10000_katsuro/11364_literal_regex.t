use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Katsuro::Lexer;
use Test2::Tools::Brocken qw[answers executable_targets];

my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub native_case { answers( $_[0], $_[1], $_[2], targets => [@native_targets] ) }

subtest 'binding operators and regex literals lex as single tokens' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new(
        source => '=~ !~ m/abc/ m{x\.y} m!a\!b!'
    )->lex();

    my @ops = grep { $_->{type} eq 'OP' && $_->{value} =~ /^[!=]~$/ } @$tokens;
    is( [ map { $_->{value} } @ops ], [ '=~', '!~' ], 'the binding operators are single tokens' );

    my @regex = grep { $_->{type} eq 'REGEX' } @$tokens;
    is scalar @regex, 3, 'three regex literals';
    is( [ map { $_->{value} } @regex ], [ 'abc', 'x.y', 'a!b' ], 'bodies are decoded with literal escapes' );
    is( [ map { $_->{flags} } @regex ], [ '', '', '' ], 'no modifiers were consumed' );
};

subtest 'edge anchors are split from regex tokens' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new(
        source => 'm/^abc$/ m/^/ m/$/ m/^\^a\$$/ m/a\$/'
    )->lex();

    my @regex = grep { $_->{type} eq 'REGEX' } @$tokens;
    is( [ map { $_->{value} } @regex ], [ 'abc', '', '', '^a$', 'a$' ], 'anchor bytes are removed from the pattern' );
    is( [ map { $_->{anchored_start} } @regex ], [ 1, 1, 0, 1, 0 ], 'leading anchors are recognized' );
    is( [ map { $_->{anchored_end} } @regex ], [ 1, 0, 1, 1, 0 ], 'trailing anchors are recognized' );
};

subtest 'unsupported regex syntax has named diagnostics' => sub {
    for my $case (
        [ 'my $s = "a"; exit($s =~ m/a+/);',          qr/unsupported metacharacter '\+'/ ],
        [ 'my $s = "a"; exit($s =~ m/a^b/);',         qr/unsupported metacharacter '\^'/ ],
        [ 'my $s = "a"; exit($s =~ m/a$b/);',         qr/unsupported metacharacter '\$'/ ],
        [ 'my $s = "a"; exit($s =~ m/^^a/);',         qr/unsupported metacharacter '\^'/ ],
        [ 'my $s = "a"; exit($s =~ m/a$$/);',         qr/unsupported metacharacter '\$'/ ],
        [ 'my $s = "a"; exit($s =~ m/a/i);',          qr/Regex modifiers are not supported yet/ ],
        [ 'my $s = "a"; exit($s =~ $s);',             qr/right operand of =~ must be a regex literal/ ],
        [ 'exit(m/abc/);',                           qr/regex literal must be used with =~ or !~/ ],
        [ 'my $s = "a"; exit($s =~ s/a/b/);',         qr/'s\/\/\/' operator is not supported yet/ ],
        [ 'my $s = "a"; exit($s =~ qr/abc/);',        qr/'qr\/\/' operator is not supported yet/ ],
    ) {
        my ( $source, $want ) = @$case;
        my $ok = eval { Brocken->new->compile($source); 1 };
        ok( !$ok, 'unsupported regex form is rejected' ) or diag($source);
        like( $@, $want, 'diagnostic names the unsupported form' );
    }
};

subtest 'm// parses to Expr::Match with a literal pattern' => sub {
    my $ast = Brocken->new->parse(<<'BROCKEN');
my String $s = "abc";
my $ok = $s =~ m/b/;
my $no = $s !~ m/z/;
my $whole = $s =~ m/^abc$/;
exit 0;
BROCKEN
    my $match = $ast->statements->[1]->init;
    isa_ok( $match, ['Brocken::Katsuro::AST::Expr::Match'] );
    is( $match->op, '=~', 'operator is =~' );
    isa_ok( $match->regex, ['Brocken::Katsuro::AST::Expr::Regex'] );
    is( $match->regex->pattern, 'b', 'pattern is the decoded literal bytes' );
    is( $match->regex->anchored_start, 0, 'no start anchor' );
    is( $match->regex->anchored_end, 0, 'no end anchor' );

    my $negated = $ast->statements->[2]->init;
    isa_ok( $negated, ['Brocken::Katsuro::AST::Expr::Match'] );
    is( $negated->op, '!~', 'operator is !~' );

    my $anchored = $ast->statements->[3]->init;
    isa_ok( $anchored->regex, ['Brocken::Katsuro::AST::Expr::Regex'] );
    is( $anchored->regex->pattern, 'abc', 'anchors are not part of the pattern bytes' );
    is( $anchored->regex->anchored_start, 1, 'start anchor is recorded' );
    is( $anchored->regex->anchored_end, 1, 'end anchor is recorded' );
};

subtest 'literal matching lowers through str_index without a new helper' => sub {
    my $module = Brocken->new->compile(<<'BROCKEN');
my String $s = "abc";
my $ok = $s =~ m/b/;
exit $ok;
BROCKEN
    my $found = 0;
    for my $fn ( $module->functions->@* ) {
        for my $block ( $fn->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                $found = 1 if $inst->isa('Brocken::Lindsay::IR::Instruction::Call')
                    && $inst->callee
                    && $inst->callee->name eq 'Brocken::Runtime::str_index';
            }
        }
    }
    ok( $found, 'str_index call is present in the IR' );
    is scalar $module->functions->@*, 306, '305 runtime helpers + entry; no runtime helper was added';
};

subtest 'anchors lower through existing runtime helpers' => sub {
    my $module = Brocken->new->compile(<<'BROCKEN');
my String $s = "abc";
my $start = $s =~ m/^ab/;
my $end = $s =~ m/bc$/;
my $whole = $s =~ m/^abc$/;
exit $whole;
BROCKEN
    my %called;
    for my $fn ( $module->functions->@* ) {
        for my $block ( $fn->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                $called{ $inst->callee->name } = 1
                    if $inst->isa('Brocken::Lindsay::IR::Instruction::Call')
                    && $inst->callee;
            }
        }
    }
    for my $helper (qw[str_index str_len str_rindex_end str_cmp]) {
        ok( $called{"Brocken::Runtime::$helper"}, "$helper is reused by anchored matching" );
    }
    is scalar $module->functions->@*, 306, 'no runtime helper was added for anchors';
};

subtest 'literal matching executes natively' => sub {
    native_case(<<'BROCKEN', 0, 'm// matches a substring');
my String $s = "hello world";
if ($s =~ m/hello/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, 'm// rejects a missing substring');
my String $s = "hello world";
if ($s =~ m/goodbye/) { exit 1; }
exit 0;
BROCKEN
    native_case(<<'BROCKEN', 0, '!~ is the negation of =~');
my String $s = "hello world";
if ($s !~ m/goodbye/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, '!~ rejects a present substring');
my String $s = "hello world";
if ($s !~ m/hello/) { exit 1; }
exit 0;
BROCKEN
    native_case(<<'BROCKEN', 0, 'the left operand is stringified');
my $s = "ab" . "cd";
if ($s =~ m/bc/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, 'paired delimiters work');
my String $s = "hello world";
if ($s =~ m{lo wo}) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, 'repeated delimiters work');
my String $s = "hello world";
if ($s =~ m!lo wo!) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, 'an escaped delimiter is literal');
my String $s = "a/b";
if ($s =~ m/a\/b/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, 'an escaped metacharacter is literal');
my String $s = "a.b";
if ($s =~ m/a\.b/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, 'an empty pattern matches');
my String $s = "anything";
if ($s =~ m//) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, '^ matches at the start');
my String $s = "hello world";
if ($s =~ m/^hello/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, '^ rejects a substring away from the start');
my String $s = "say hello";
if ($s =~ m/^hello/) { exit 1; }
exit 0;
BROCKEN
    native_case(<<'BROCKEN', 0, '$ matches at the end');
my String $s = "hello world";
if ($s =~ m/world$/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, '$ rejects a substring away from the end');
my String $s = "world!";
if ($s =~ m/world$/) { exit 1; }
exit 0;
BROCKEN
    native_case(<<'BROCKEN', 0, '^...$ matches the whole string');
my String $s = "hello world";
if ($s =~ m/^hello world$/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, '^...$ rejects a longer string');
my String $s = "hello world!";
if ($s =~ m/^hello world$/) { exit 1; }
exit 0;
BROCKEN
    native_case(<<'BROCKEN', 0, '^...$ only matches an empty subject for m/^$/');
my String $s = "";
if ($s =~ m/^$/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, 'm/^$/ rejects a non-empty subject');
my String $s = "x";
if ($s =~ m/^$/) { exit 1; }
exit 0;
BROCKEN
    native_case(<<'BROCKEN', 0, 'a bare start anchor matches every string');
my String $s = "anything";
if ($s =~ m/^/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, 'a bare end anchor matches every string');
my String $s = "anything";
if ($s =~ m/$/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, '!~ negates a start anchor');
my String $s = "hello world";
if ($s !~ m/^bye/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, 'an escaped dollar is literal before an end anchor');
my String $s = 'cost is $5';
if ($s =~ m/cost is \$5$/) { exit 0; }
exit 1;
BROCKEN
    native_case(<<'BROCKEN', 0, 'an escaped caret is literal');
my String $s = 'a^b';
if ($s =~ m/a\^b/) { exit 0; }
exit 1;
BROCKEN
};

done_testing;
