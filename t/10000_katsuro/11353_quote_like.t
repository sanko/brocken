use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Katsuro::Lexer;
use Test2::Tools::Brocken qw[answers executable_targets];

my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub native_case { answers( $_[0], $_[1], $_[2], targets => [@native_targets] ) }

subtest 'q and qq are STRING tokens with quote-style metadata' => sub {
    my $tokens  = Brocken::Katsuro::Lexer->new( source => q{q(hi) qq{bye\nnow}} )->lex();
    my @strings = grep { $_->{type} eq 'STRING' } @$tokens;
    is( [ map { $_->{value} } @strings ], [ 'hi', "bye\nnow" ], 'quote-like bodies are decoded' );
    is( [ map { $_->{quote} } @strings ], [qw[single double]],         'q is single, qq is double' );
};

subtest 'balanced and escaped delimiters' => sub {
    my $tokens  = Brocken::Katsuro::Lexer->new( source => q{q{a{b}c} q!x\!y!} )->lex();
    my @strings = grep { $_->{type} eq 'STRING' } @$tokens;
    is( [ map { $_->{value} } @strings ], [ 'a{b}c', 'x!y' ], 'nested delimiters nest and escaped delimiters do not close' );
};

subtest 'qw is one token holding its words' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => 'qw[one two three]' )->lex();
    my @qw     = grep { $_->{type} eq 'QW' } @$tokens;
    is scalar @qw,        1,                    'one QW token';
    is $qw[0]->{value},   [qw[one two three]], 'words are split on whitespace';
    is $qw[0]->{quote},   'single',             'qw words do not interpolate';
};

subtest 'q before a fat comma stays a bareword key' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => 'my %h; %h{q => 1};' )->lex();
    my @idents = grep { $_->{type} eq 'IDENT' } @$tokens;
    ok( ( grep { $_->{value} eq 'q' } @idents ), 'q is an IDENT, not a quote operator' );
    is scalar( grep { $_->{type} eq 'STRING' } @$tokens ), 0, 'no STRING token was produced';
};

subtest 'qw parses as a list of string constants' => sub {
    my $list = Brocken->new->parse('my ($a, $b) = qw[alpha beta];')->statements->[0]->expr;
    isa_ok( $list, ['Brocken::Katsuro::AST::Expr::List'] );
    is( [ map { $_->value } $list->elements->@* ], [qw[alpha beta]], 'words become Expr::Const(String) nodes' );
    for my $elem ( $list->elements->@* ) {
        ok( $elem->isa('Brocken::Katsuro::AST::Expr::Const') && $elem->type eq 'String', 'word node is a String constant' );
    }
};

subtest 'quote-like operators execute' => sub {
    native_case( 'exit length(q(hello));',            5,  'q produces a string constant' );
    native_case( 'exit length(qq{a\nb});',            3,  'qq decodes escapes' );
    native_case( 'my ($a, $b) = qw[3 4]; exit $a * 10 + $b;', 34, 'qw assigns a list of strings' );
};

done_testing;
