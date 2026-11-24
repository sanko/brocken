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

subtest 'unsupported regex syntax has named diagnostics' => sub {
    for my $case (
        [ 'my $s = "a"; exit($s =~ m/a+/);',          qr/unsupported metacharacter '\+'/ ],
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
exit 0;
BROCKEN
    my $match = $ast->statements->[1]->init;
    isa_ok( $match, ['Brocken::Katsuro::AST::Expr::Match'] );
    is( $match->op, '=~', 'operator is =~' );
    isa_ok( $match->regex, ['Brocken::Katsuro::AST::Expr::Regex'] );
    is( $match->regex->pattern, 'b', 'pattern is the decoded literal bytes' );

    my $negated = $ast->statements->[2]->init;
    isa_ok( $negated, ['Brocken::Katsuro::AST::Expr::Match'] );
    is( $negated->op, '!~', 'operator is !~' );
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
};

done_testing;
