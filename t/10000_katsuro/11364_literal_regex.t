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
    my $tokens = Brocken::Katsuro::Lexer->new( source => '=~ !~ m/abc/ m{x\.y} m!a\!b!' )->lex();
    my @ops    = grep { $_->{type} eq 'OP' && $_->{value} =~ /^[!=]~$/ } @$tokens;
    is( [ map { $_->{value} } @ops ], [ '=~', '!~' ], 'the binding operators are single tokens' );
    my @regex = grep { $_->{type} eq 'REGEX' } @$tokens;
    is scalar @regex, 3, 'three regex literals';
    is( [ map { $_->{value} } @regex ], [ 'abc', 'x.y', 'a!b' ], 'bodies are decoded with literal escapes' );
    is(
        [ map { $_->{program} } @regex ],
        [   'F000000000000E000000000000L63010100000DL62010100001AL610101000027',
            'F000000000000E000000000000L79010100000DL2E010100001AL780101000027',
            'F000000000000E000000000000L62010100000DL21010100001AL610101000027'
        ],
        'plain literals compile to printable byte programs'
    );
    is( [ map { $_->{start} } @regex ],         [ 52, 52, 52 ], 'each program carries its entry offset' );
    is( [ map { $_->{needs_matcher} } @regex ], [ 0,  0,  0 ],  'plain literals keep the string-helper fast path' );
    is( [ map { $_->{flags} } @regex ],         [ '', '', '' ], 'no modifiers were consumed' );
};
subtest 'edge anchors are split from regex tokens' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => 'm/^abc$/ m/^/ m/$/ m/^\^a\$$/ m/a\$/' )->lex();
    my @regex  = grep { $_->{type} eq 'REGEX' } @$tokens;
    is( [ map { $_->{value} } @regex ],          [ 'abc', '', '', '^a$', 'a$' ], 'anchor bytes are removed from the pattern' );
    is( [ map { $_->{anchored_start} } @regex ], [ 1,     1,  0,  1,     0 ],    'leading anchors are recognized' );
    is( [ map { $_->{anchored_end} } @regex ],   [ 1,     0,  1,  1,     0 ],    'trailing anchors are recognized' );
    is( [ map { $_->{needs_matcher} } @regex ],  [ 0,     0,  0,  0,     0 ],    'anchors alone stay on the fast path' );
    is( [ map { $_->{program} } @regex ]->[1],   'F000000000000E000000000000', 'a bare anchor compiles to an empty program' );
};
subtest 'quantifiers and classes compile into byte programs' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => 'm/a+/ m/a{2,4}/ m/[0-9]/ m/\d/ m/a.c/' )->lex();
    my @regex  = grep { $_->{type} eq 'REGEX' } @$tokens;
    is( [ map { $_->{value} } @regex ],         [ 'a+', 'a{2,4}', '[0-9]', '\\d', 'a.c' ], 'display forms preserve the new syntax' );
    is( [ map { $_->{needs_matcher} } @regex ], [ (1) x 5 ],                               'every new atom selects the runtime matcher' );
    is(
        $regex[0]{program},
        'F000000000000E000000000000S00002700000DL61010100001AL61010100001A',
        'unbounded repetition compiles to a split loop with one mandatory atom'
    );
    is(
        $regex[1]{program},
        'F000000000000E000000000000S00002700000DL61010100000DS00004100001AL61010100001AL610101000034L61010100004E',
        'bounded repetition compiles to optional split records'
    );
    like( $regex[2]{program}, qr/^F000000000000E000000000000B00010100000D[01]{256}$/, 'a class carries its bitmap after a 13-byte header' );
    like( $regex[3]{program}, qr/^F000000000000E000000000000B00010100000D[01]{256}$/, 'escape shorthands compile to class records' );
    is( $regex[4]{program}, 'F000000000000E000000000000L63010100000DD00010100001AL610101000027', 'dot compiles to a D record' );
};
subtest 'alternation and groups compile into branch programs' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => 'm/a|b/ m/(?:ab|cd)+/ m/a\|b/' )->lex();
    my @regex  = grep { $_->{type} eq 'REGEX' } @$tokens;
    is( [ map { $_->{value} } @regex ], [ 'a|b', '(?:ab|cd)+', 'a|b' ], 'display preserves groups and alternation while escapes stay decoded' );
    is( [ map { $_->{needs_matcher} } @regex ], [ 1, 1, 0 ],            'alternation and grouped repetition need the matcher' );
    is(
        $regex[0]{program},
        'F000000000000E000000000000S000027000000L62010100000DS00004100001AL61010100000D',
        'alternation chains split records and falls through to F'
    );
    like( $regex[1]{program}, qr/^F000000000000E000000000000S[0-9A-F]{12}S[0-9A-F]{12}/, 'a repeated group reuses the branch program' );
    is( $regex[2]{program}, 'F000000000000E000000000000L62010100000DL7C010100001AL610101000027', 'an escaped bar stays a literal atom' );
};
subtest 'supported modifiers are canonicalized and carried into the AST' => sub {
    my $source = 'm/abc/i m/^b$/m m/a.b/s m/a\#b/x m/ a b # note' . "\n" . ' c /x m/abc/sim';
    my $tokens = Brocken::Katsuro::Lexer->new( source => $source )->lex();
    my @regex  = grep { $_->{type} eq 'REGEX' } @$tokens;
    is( [ map { $_->{flags} } @regex ], [ 'i',   'm', 's',   'x',   'x',   'ims' ], 'flags are validated, deduplicated, and ordered' );
    is( [ map { $_->{value} } @regex ], [ 'abc', 'b', 'a.b', 'a#b', 'abc', 'abc' ], '/x removes whitespace and comments before parsing' );
    is(
        [ map { $_->{needs_matcher} } @regex ],
        [ 1, 1, 1, 0, 0, 1 ],
        '/i and multiline anchors need the matcher; plain /x patterns keep the fast path'
    );
    is( [ map { $_->{anchored_start} } @regex ], [ 0, 1, 0, 0, 0, 0 ], 'multiline flags preserve edge anchors' );
    is( [ map { $_->{anchored_end} } @regex ],   [ 0, 1, 0, 0, 0, 0 ], 'multiline flags preserve the end anchor' );
    my $ast = Brocken->new->parse(<<'BROCKEN');
my String $s = "A";
my $ok = $s =~ m/^a$/im;
exit 0;
BROCKEN
    my $match = $ast->statements->[1]->init;
    is( $match->regex->flags,         'im', 'the AST carries canonical modifier letters' );
    is( $match->regex->needs_matcher, 1,    'a multiline anchored pattern selects the matcher' );
};
subtest 'qr// lexes the same literal program as m//' => sub {
    my $tokens   = Brocken::Katsuro::Lexer->new( source => 'qr/abc/ qr{^a+$}i qr!a\!b!x' )->lex();
    my @compiled = grep { $_->{type} eq 'COMPILED_REGEX' } @$tokens;
    is scalar @compiled, 3, 'qr// produces one compiled-regex token per literal';
    is( [ map { $_->{pattern} } @compiled ], [ 'abc', 'a+', 'a!b' ], 'bodies are decoded exactly like m// bodies' );
    is(
        [ map { $_->{program} } @compiled ],
        [   'F000000000000E000000000000L63010100000DL62010100001AL610101000027',
            'F000000000000E000000000000S00002700000DL61010100001AL61010100001A',
            'F000000000000E000000000000L62010100000DL21010100001AL610101000027'
        ],
        'compiled regexes carry the same printable byte programs'
    );
    is( [ map { $_->{flags} } @compiled ],          [ '', 'i', 'x' ], 'modifiers are canonicalized as for m//' );
    is( [ map { $_->{anchored_start} } @compiled ], [ 0,  1,   0 ],   'edge anchors are split exactly as for m//' );
    is( [ map { $_->{needs_matcher} } @compiled ],  [ 0,  1,   0 ],   'plain literals still report the fast-path shape' );
};
subtest 's/// lexes a pattern and a literal replacement' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => 's/b/X/ s{lo wo}{Y} s!a\!b!Z! s/a\#b/Q/x s/^b$/R/im s/b/\$1/' )->lex();
    my @subst  = grep { $_->{type} eq 'SUBST' } @$tokens;
    is scalar @subst, 6, 'each substitution is one token, including its replacement body';
    is( [ map { $_->{pattern} } @subst ], [ 'b', 'lo wo', 'a!b', 'a#b', 'b', 'b' ], 'pattern bodies are decoded exactly like m// bodies' );
    is(
        [ map { $_->{replacement} } @subst ],
        [ 'X', 'Y', 'Z', 'Q', 'R', '$1' ],
        'replacement bodies are literal bytes; escaped interpolation characters are unescaped'
    );
    is( $subst[0]{program}, 'F000000000000E000000000000L62010100000D', 'the pattern compiles with the same byte program as m//' );
    is( [ map { $_->{flags} } @subst ],          [ '', '', '', 'x', 'im', '' ], 'flags are read after the replacement body' );
    is( [ map { $_->{start} } @subst ],          [ 26, 78, 52, 52,  26,   26 ], 'program entry offsets are carried' );
    is( [ map { $_->{anchored_start} } @subst ], [ 0,  0,  0,  0,   1,    0 ],  'start anchors are recorded' );
    is( [ map { $_->{anchored_end} } @subst ],   [ 0,  0,  0,  0,   1,    0 ],  'end anchors are recorded' );
    is( [ map { $_->{needs_matcher} } @subst ],  [ 0,  0,  0,  0,   1,    0 ],  'multiline anchors select the matcher' );
};
subtest 's/// keeps a scalar pattern name distinct from a literal program' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => 's/$re/X/ s{$other}{Y}' )->lex();
    my @subst  = grep { $_->{type} eq 'SUBST' } @$tokens;
    is scalar @subst, 2, 'both substitutions still lex as single tokens';
    is( [ map { $_->{pattern_var} } @subst ], [ '$re', '$other' ], 'the scalar pattern names are carried separately' );
    is( [ map { $_->{pattern} } @subst ],     [ '$re', '$other' ], 'the display pattern remains the source spelling' );
    is( [ map { $_->{program} } @subst ],     [ '',    '' ],       'no literal byte program is compiled for a descriptor pattern' );
    is( [ map { $_->{replacement} } @subst ], [ 'X',   'Y' ],      'replacements are still decoded as literal bytes' );
};
subtest 'unsupported regex syntax has named diagnostics' => sub {
    for my $case (
        [ 'my $s = "a"; exit($s =~ m/a^b/);',                              qr/do not support '\^' yet/ ],
        [ 'my $s = "a"; exit($s =~ m/a$b/);',                              qr/do not support '\$' yet/ ],
        [ 'my $s = "a"; exit($s =~ m/^^a/);',                              qr/do not support '\^' yet/ ],
        [ 'my $s = "a"; exit($s =~ m/a$$/);',                              qr/do not support '\$' yet/ ],
        [ 'my $s = "a"; exit($s =~ m/(?=a)/);',                            qr/do not support group modifiers yet/ ],
        [ 'my $s = "a"; exit($s =~ m/(?<x>a)/);',                          qr/do not support group modifiers yet/ ],
        [ 'my $s = "a"; exit($s =~ m/(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)/);',   qr/at most 9 capture groups/ ],
        [ 'my $s = "a"; exit($s =~ m/(?:a/);',                             qr/Unterminated regex group/ ],
        [ 'my $s = "a"; exit($s =~ m/a)/);',                               qr/Unmatched '\)'/ ],
        [ 'my $s = "a"; exit($s =~ m/(?:)*)/);',                           qr/cannot repeat a pattern that matches the empty string/ ],
        [ 'my $s = "a"; exit($s =~ m/*a/);',                               qr/quantifier '\*' has nothing to repeat/ ],
        [ 'my $s = "a"; exit($s =~ m/a**/);',                              qr/quantifiers cannot be stacked/ ],
        [ 'my $s = "a"; exit($s =~ m/a{2,1}/);',                           qr/maximum 1 is below minimum 2/ ],
        [ 'my $s = "a"; exit($s =~ m/a{0,255}/);',                         qr/repetition counts are limited to 254/ ],
        [ 'my $s = "a"; exit($s =~ m/a{2/);',                              qr/Unterminated regex quantifier/ ],
        [ 'my $s = "a"; exit($s =~ m/[z-a]/);',                            qr/Invalid reversed regex character range/ ],
        [ 'my $s = "a"; exit($s =~ m/[]/);',                               qr/Unterminated regex character class/ ],
        [ 'my $s = "a"; exit($s =~ m/[\\d-z]/);',                          qr/ranges need literal endpoints/ ],
        [ 'my $s = "a"; exit($s =~ m/a/g);',                               qr/Regex modifiers are not supported yet \(found 'g'\)/ ],
        [ 'my $s = "a"; exit($s =~ m/a/iam);',                             qr/Regex modifiers are not supported yet \(found 'iam'\)/ ],
        [ 'my $s = "a"; my Int $n = 1; exit($s =~ $n);',                   qr/right operand of =~ must be a compiled regex descriptor/ ],
        [ 'my $s = "a"; my $re = "b"; exit($s =~ $re);',                   qr/right operand of =~ must be a compiled regex descriptor/ ],
        [ 'my $s = "a"; my $re = qr/b/; $re = "b"; exit($s =~ $re);',      qr/right operand of =~ must be a compiled regex descriptor/ ],
        [ 'exit(m/abc/);',                                                 qr/regex literal must be used with =~ or !~/ ],
        [ 'my $s = "a"; exit($s !~ s/a/b/);',                              qr/s\/\/\/ cannot be used with !~/ ],
        [ 'my $s = "a"; exit("x" =~ s/a/b/);',                             qr/left operand of s\/\/\/ must be a scalar variable/ ],
        [ 'exit(s/a/b/);',                                                 qr/substitution literal must be used with =~ at/ ],
        [ 's/a/b/;',                                                       qr/substitution literal must be used with =~ at/ ],
        [ 'my $s = "a"; exit($s =~ s/a/$1/);',                             qr/Substitution replacement interpolation is not supported yet/ ],
        [ 'my $s = "a"; exit($s =~ s/a/@x/);',                             qr/Substitution replacement interpolation is not supported yet/ ],
        [ 'my $s = "a"; exit($s =~ s/a/\0/);',                             qr/Substitution replacement may not contain a NUL byte/ ],
        [ 'my $s = "a"; exit($s =~ s/a/b/g);',                             qr/Regex modifiers are not supported yet \(found 'g'\)/ ],
        [ 'my $s = "a"; exit($s =~ s/a/b/e);',                             qr/Regex modifiers are not supported yet \(found 'e'\)/ ],
        [ 'my Int $n = 1; exit($n =~ s/1/2/);',                            qr/left operand of s\/\/\/ must be a string or untyped scalar/ ],
        [ 'my $s = "a"; exit($s =~ qr/abc/g);',                            qr/Regex modifiers are not supported yet \(found 'g'\)/ ],
        [ 'my $s = "a"; my Int $re = 1; exit($s =~ s/$re/X/);',            qr/The pattern of s\/\/\/ must be a compiled regex descriptor/ ],
        [ 'my $s = "a"; my $re = "b"; exit($s =~ s/$re/X/);',              qr/The pattern of s\/\/\/ must be a compiled regex descriptor/ ],
        [ 'my $s = "a"; my $re = qr/b/; $re = "b"; exit($s =~ s/$re/X/);', qr/The pattern of s\/\/\/ must be a compiled regex descriptor/ ],
        [ 'my $s = "a"; my ptr $re = qr/a/; exit($s =~ s/$re/X/i);',       qr/Substitution pattern variables cannot carry modifiers yet/ ]
    ) {
        my ( $source, $want ) = @$case;
        my $ok = eval { Brocken->new->compile($source); 1 };
        ok( !$ok, 'unsupported regex form is rejected' ) or diag($source);
        like( $@, $want, 'diagnostic names the unsupported form' );
    }
};
subtest 'capture groups compile into G records and carry their count' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => 'm/(b)/ m/((a)(b))/ m/(a)(b)(c)(d)(e)(f)(g)(h)(i)/ m/(?:a)/' )->lex();
    my @regex  = grep { $_->{type} eq 'REGEX' } @$tokens;
    is( [ map { $_->{capture_count} } @regex ], [ 1, 3, 9, 0 ], 'captures are counted in opening-paren order' );
    is(
        [ map { $_->{value} } @regex ],
        [ '(b)', '((a)(b))', '(a)(b)(c)(d)(e)(f)(g)(h)(i)', '(?:a)' ],
        'display keeps capturing parens distinct from (?:...)'
    );
    is( [ map { $_->{needs_matcher} } @regex ], [ (1) x 4 ], 'capture groups and bare groups select the matcher' );
    is(
        $regex[0]{program},
        'F000000000000E000000000000G01010100000DL62010100001AG000101000027',
        'one capture emits open and close G records around the body'
    );
    like( $regex[1]{program}, qr/^F000000000000E000000000000G010101/, 'nested captures use successive arguments' );
    like( $regex[2]{program}, qr/G110101.*G000101/,                   'the ninth capture uses argument 0x11 at its open boundary' );
    is( $regex[0]{start}, 52, 'entry points at the capture open record' );
    my $repeated = Brocken::Katsuro::Lexer->new( source => 'm/(?:(a)|b)+/ m/(?:(a)|(b))+/ m/(a){2}/ m/(?:(a)(b)(c)(d)(e)(f)(g)(h)(i))+/' )->lex();
    my @rep      = grep { $_->{type} eq 'REGEX' } @$repeated;
    like( $rep[0]{program}, qr/C010101/, 'a repeated group clears its one capture per iteration' );
    like( $rep[1]{program}, qr/C030101/, 'the clear mask covers every capture inside the group' );
    like( $rep[2]{program}, qr/C010101/, 'bounded repetition uses the same clear record' );
    like( $rep[3]{program}, qr/CFF11/,   'the ninth capture participates in the quantified clear mask' );
    is( $rep[0]{start}, 208, 'entry points at the iteration clear record' );
    my $ast = Brocken->new->parse(<<'BROCKEN');
my String $s = "abc";
my $ok = $s =~ m/(b)/;
my $c = $1;
exit 0;
BROCKEN
    is( $ast->statements->[1]->init->regex->capture_count, 1, 'the AST carries the capture count' );
    ok( $ast->uses_match_state, 'a capture regex or match variable stamps the program for hidden state' );
    my $module = Brocken->new->compile(<<'BROCKEN');
my String $s = "abc";
my $ok = $s =~ m/(b)/;
my $c = $1;
exit $ok;
BROCKEN
    my $called = 0;

    for my $fn ( $module->functions->@* ) {
        for my $block ( $fn->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                $called = 1
                    if $inst->isa('Brocken::Lindsay::IR::Instruction::Call') && $inst->callee && $inst->callee->name eq 'Brocken::Runtime::match_var';
            }
        }
    }
    ok( $called, 'match variables lower through the one runtime reader' );
    is scalar $module->functions->@*, 351, 'the match reader and both substitution helpers are in the snapshot';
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
    is( $match->regex->pattern,        'b',                                       'pattern is the decoded literal bytes' );
    is( $match->regex->program,        'F000000000000E000000000000L62010100000D', 'the byte program is carried on the regex node' );
    is( $match->regex->needs_matcher,  0,                                         'a plain literal does not need the runtime matcher' );
    is( $match->regex->anchored_start, 0,                                         'no start anchor' );
    is( $match->regex->anchored_end,   0,                                         'no end anchor' );
    my $negated = $ast->statements->[2]->init;
    isa_ok( $negated, ['Brocken::Katsuro::AST::Expr::Match'] );
    is( $negated->op, '!~', 'operator is !~' );
    my $anchored = $ast->statements->[3]->init;
    isa_ok( $anchored->regex, ['Brocken::Katsuro::AST::Expr::Regex'] );
    is( $anchored->regex->pattern,        'abc', 'anchors are not part of the pattern bytes' );
    is( $anchored->regex->anchored_start, 1,     'start anchor is recorded' );
    is( $anchored->regex->anchored_end,   1,     'end anchor is recorded' );
};
subtest 'qr// parses to a compiled value and lowers through regex_match_compiled' => sub {
    my $source = <<'BROCKEN';
my String $s = "abc";
my ptr $re = qr/(b)/;
my $ok = $s =~ $re;
my $whole = $s =~ qr/^abc$/;
my $c = $1;
exit 0;
BROCKEN
    my $ast      = Brocken->new->parse($source);
    my $compiled = $ast->statements->[1]->init;
    isa_ok( $compiled, ['Brocken::Katsuro::AST::Expr::CompiledRegex'] );
    is( $compiled->regex->pattern,       '(b)', 'the compiled value wraps the decoded literal pattern' );
    is( $compiled->regex->capture_count, 1,     'captures are counted at the qr// site' );
    isa_ok( $ast->statements->[2]->init->regex, ['Brocken::Katsuro::AST::Expr::Var'],           'a stored descriptor is a scalar RHS' );
    isa_ok( $ast->statements->[3]->init->regex, ['Brocken::Katsuro::AST::Expr::CompiledRegex'], 'qr// may also be used directly' );
    ok( $ast->uses_match_state, 'a compiled regex reserves the hidden match record at creation' );
    my $lower_source = <<'BROCKEN';
my String $s = "abc";
my $ok = $s =~ qr/abc/;
exit $ok;
BROCKEN
    my $module = Brocken->new->compile($lower_source);
    my ( %called, $call );

    for my $fn ( $module->functions->@* ) {
        for my $block ( $fn->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                next unless $inst->isa('Brocken::Lindsay::IR::Instruction::Call') && $inst->callee;
                $called{ $inst->callee->name } = 1;
                $call = $inst if $inst->callee->name eq 'Brocken::Runtime::regex_match_compiled';
            }
        }
    }
    ok( $called{'Brocken::Runtime::regex_match_compiled'}, 'compiled matching uses the descriptor helper' );
    ok( $call,                                             'the compiled matcher call was found' ) or return;
    is(
        $call->operands->[2]->bytes,
        'BKR1' . "\0" . 'F000000000000E000000000000L63010100000DL62010100001AL610101000027' . "\0" . '000034000' . "\0",
        'magic, program, and compile-time constants share one rodata descriptor'
    );
};
subtest 'alternation carries the program entry offset into the AST' => sub {
    my $ast = Brocken->new->parse(<<'BROCKEN');
my String $s = "a";
my $ok = $s =~ m/a|b/;
exit 0;
BROCKEN
    my $match = $ast->statements->[1]->init;
    isa_ok( $match->regex, ['Brocken::Katsuro::AST::Expr::Regex'] );
    is( $match->regex->pattern,       'a|b', 'alternation is preserved in the display form' );
    is( $match->regex->needs_matcher, 1,     'alternation selects the runtime matcher' );
    is( $match->regex->start,         52,    'the AST carries the program entry offset' );
};
subtest 's/// parses to Expr::Substitution and lowers through regex_substitute' => sub {
    my $source = <<'BROCKEN';
my String $s = "abc";
my $ok = $s =~ s/(b)/X/;
my $c = $1;
exit 0;
BROCKEN
    my $ast   = Brocken->new->parse($source);
    my $subst = $ast->statements->[1]->init;
    isa_ok( $subst, ['Brocken::Katsuro::AST::Expr::Substitution'] );
    is( $subst->op,           '=~', 'operator is =~' );
    is( $subst->target->name, 's',  'the scalar target is carried on the node' );
    is( $subst->replacement,  'X',  'the literal replacement is carried on the node' );
    isa_ok( $subst->regex, ['Brocken::Katsuro::AST::Expr::Regex'] );
    is( $subst->regex->pattern,       '(b)', 'the pattern is the decoded literal bytes' );
    is( $subst->regex->capture_count, 1,     'captures are counted exactly as for m//' );
    ok( $ast->uses_match_state, 'a substitution stamps the program for hidden match state' );
    my $module = Brocken->new->compile($source);
    my ( %called, $call );

    for my $fn ( $module->functions->@* ) {
        for my $block ( $fn->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                next unless $inst->isa('Brocken::Lindsay::IR::Instruction::Call') && $inst->callee;
                $called{ $inst->callee->name } = 1;
                $call = $inst if $inst->callee->name eq 'Brocken::Runtime::regex_substitute';
            }
        }
    }
    ok( $called{'Brocken::Runtime::regex_substitute'}, 'substitution lowers through the one splice helper' );
    ok( $called{'Brocken::Runtime::match_var'},        'reading match variables still uses the one runtime reader' );
    ok( $call,                                         'the substitution call was found' ) or return;
    is(
        $call->operands->[2]->bytes,
        'F000000000000E000000000000G01010100000DL62010100001AG000101000027' . "\0" . 'X' . "\0" . '000034000' . "\0",
        'program, replacement, and compile-time constants share one rodata payload'
    );
    is scalar $module->functions->@*, 351, 'the literal substitution helper is in the runtime snapshot';
};
subtest 's/// with a stored descriptor lowers through regex_substitute_compiled' => sub {
    my $source = <<'BROCKEN';
my String $s = "abc";
my ptr $re = qr/(b)/;
my $ok = $s =~ s/$re/X/;
my $c = $1;
exit 0;
BROCKEN
    my $ast   = Brocken->new->parse($source);
    my $subst = $ast->statements->[2]->init;
    isa_ok( $subst, ['Brocken::Katsuro::AST::Expr::Substitution'] );
    isa_ok( $subst->regex, ['Brocken::Katsuro::AST::Expr::Var'], 'the pattern stays a scalar variable in the AST' );
    is( $subst->regex->name, 're', 'the pattern names the descriptor scalar' );
    is( $subst->replacement, 'X',  'the replacement is still a literal byte string' );
    ok( $ast->uses_match_state, 'a descriptor substitution reserves the hidden match record' );
    my $module = Brocken->new->compile($source);
    my ( %called, $call );

    for my $fn ( $module->functions->@* ) {
        for my $block ( $fn->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                next unless $inst->isa('Brocken::Lindsay::IR::Instruction::Call') && $inst->callee;
                $called{ $inst->callee->name } = 1;
                $call = $inst if $inst->callee->name eq 'Brocken::Runtime::regex_substitute_compiled';
            }
        }
    }
    ok( $called{'Brocken::Runtime::regex_substitute_compiled'}, 'descriptor substitution uses the compiled splice helper' );
    ok( $call,                                                  'the compiled substitution call was found' ) or return;
    is( $call->operands->[3]->bytes, "X\0", 'the literal replacement is passed as one NUL-terminated rodata string' );
    is scalar $module->functions->@*, 351, 'the compiled substitution helper is in the runtime snapshot';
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
                $found = 1
                    if $inst->isa('Brocken::Lindsay::IR::Instruction::Call') && $inst->callee && $inst->callee->name eq 'Brocken::Runtime::str_index';
            }
        }
    }
    ok( $found, 'str_index call is present in the IR' );
    is scalar $module->functions->@*, 351,
        '338 runtime helpers + 12 Affix declarations + entry; the matcher, compiled matcher, and both substitution helpers are in the snapshot';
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
                $called{ $inst->callee->name } = 1 if $inst->isa('Brocken::Lindsay::IR::Instruction::Call') && $inst->callee;
            }
        }
    }
    for my $helper (qw[str_index str_len str_rindex_end str_cmp]) {
        ok( $called{"Brocken::Runtime::$helper"}, "$helper is reused by anchored matching" );
    }
    is scalar $module->functions->@*, 351, 'match-state helpers do not disturb the anchor fast path';
};
subtest 'quantifiers and classes lower through regex_match' => sub {
    my $module = Brocken->new->compile(<<'BROCKEN');
my String $s = "aaab";
my $plus = $s =~ m/^a+b$/;
my $class = $s =~ m/[a-c]+b/;
my $dot = $s =~ m/a.b/;
my $alt = $s =~ m/^(?:a|aa)b$/;
my $folded = $s =~ m/^AAA$/i;
exit $plus;
BROCKEN
    my %called;
    for my $fn ( $module->functions->@* ) {
        for my $block ( $fn->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                $called{ $inst->callee->name } = 1 if $inst->isa('Brocken::Lindsay::IR::Instruction::Call') && $inst->callee;
            }
        }
    }
    ok( $called{'Brocken::Runtime::regex_match'}, 'the byte-program helper is called' );
    is scalar $module->functions->@*, 351, 'one matcher helper serves all pattern atoms';
};
subtest 'literal matching executes natively' => sub {
    native_case( <<'BROCKEN', 0, 'm// matches a substring' );
my String $s = "hello world";
if ($s =~ m/hello/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'm// rejects a missing substring' );
my String $s = "hello world";
if ($s =~ m/goodbye/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '!~ is the negation of =~' );
my String $s = "hello world";
if ($s !~ m/goodbye/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '!~ rejects a present substring' );
my String $s = "hello world";
if ($s !~ m/hello/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'the left operand is stringified' );
my $s = "ab" . "cd";
if ($s =~ m/bc/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'paired delimiters work' );
my String $s = "hello world";
if ($s =~ m{lo wo}) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'repeated delimiters work' );
my String $s = "hello world";
if ($s =~ m!lo wo!) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'an escaped delimiter is literal' );
my String $s = "a/b";
if ($s =~ m/a\/b/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'an escaped metacharacter is literal' );
my String $s = "a.b";
if ($s =~ m/a\.b/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'an empty pattern matches' );
my String $s = "anything";
if ($s =~ m//) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '^ matches at the start' );
my String $s = "hello world";
if ($s =~ m/^hello/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '^ rejects a substring away from the start' );
my String $s = "say hello";
if ($s =~ m/^hello/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '$ matches at the end' );
my String $s = "hello world";
if ($s =~ m/world$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '$ rejects a substring away from the end' );
my String $s = "world!";
if ($s =~ m/world$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '^...$ matches the whole string' );
my String $s = "hello world";
if ($s =~ m/^hello world$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '^...$ rejects a longer string' );
my String $s = "hello world!";
if ($s =~ m/^hello world$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '^...$ only matches an empty subject for m/^$/' );
my String $s = "";
if ($s =~ m/^$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'm/^$/ rejects a non-empty subject' );
my String $s = "x";
if ($s =~ m/^$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a bare start anchor matches every string' );
my String $s = "anything";
if ($s =~ m/^/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a bare end anchor matches every string' );
my String $s = "anything";
if ($s =~ m/$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '!~ negates a start anchor' );
my String $s = "hello world";
if ($s !~ m/^bye/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'an escaped dollar is literal before an end anchor' );
my String $s = 'cost is $5';
if ($s =~ m/cost is \$5$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'an escaped caret is literal' );
my String $s = 'a^b';
if ($s =~ m/a\^b/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '+ matches one or more repetitions' );
my String $s = "aaab";
if ($s =~ m/^a+b$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '+ rejects zero repetitions' );
my String $s = "";
if ($s =~ m/^a+$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '* matches zero repetitions' );
my String $s = "b";
if ($s =~ m/^a*b$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '? makes one atom optional' );
my String $s = "color";
if ($s =~ m/^colou?r$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'bounded repetition matches' );
my String $s = "aaaab";
if ($s =~ m/^a{2,4}b$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'bounded repetition rejects too many' );
my String $s = "aaaaab";
if ($s =~ m/^a{2,4}b$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'exact repetition matches' );
my String $s = "aaab";
if ($s =~ m/^a{3}b$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'open-ended repetition matches' );
my String $s = "aaaab";
if ($s =~ m/^a{2,}b$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'greedy repetition backtracks for the remainder' );
my String $s = "aaab";
if ($s =~ m/^a+ab$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'dot matches a non-newline byte' );
my String $s = "aXc";
if ($s =~ m/^a.c$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'dot does not match a newline' );
my String $s = "a\nc";
if ($s =~ m/^a.c$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a character range matches' );
my String $s = "b";
if ($s =~ m/^[a-c]$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a character range rejects an outside byte' );
my String $s = "z";
if ($s =~ m/^[a-c]$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a negated class rejects a listed byte' );
my String $s = "5";
if ($s =~ m/^[^0-9]$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a negated class matches an unlisted byte' );
my String $s = "x";
if ($s =~ m/^[^0-9]$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '\d matches an ASCII digit' );
my String $s = "a7";
if ($s =~ m/^a\d$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '\D matches a non-digit' );
my String $s = "ax";
if ($s =~ m/^a\D$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '\D rejects a digit' );
my String $s = "a7";
if ($s =~ m/^a\D$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '\w matches word bytes' );
my String $s = "a_9";
if ($s =~ m/^a\w\w$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '\W matches a non-word byte' );
my String $s = "a-";
if ($s =~ m/^a\W$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '\s matches ASCII whitespace' );
my String $s = "a b";
if ($s =~ m/^a\sb$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '\S rejects ASCII whitespace' );
my String $s = "a b";
if ($s =~ m/^a\Sb$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'classes and quantifiers compose with anchors' );
my String $s = "abc123";
if ($s =~ m/^[a-z]+\d+$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '!~ negates a quantified match' );
my String $s = "bbb";
if ($s !~ m/^a+$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'escaped metacharacters remain literal alongside quantifiers' );
my String $s = "a.b.c";
if ($s =~ m/^a\.b\.c$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'alternation matches the first branch' );
my String $s = "cat";
if ($s =~ m/^(?:cat|dog)$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'alternation matches a later branch' );
my String $s = "dog";
if ($s =~ m/^(?:cat|dog)$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'alternation rejects every branch' );
my String $s = "bird";
if ($s =~ m/^(?:cat|dog)$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'alternation backtracks to a later branch' );
my String $s = "abc";
if ($s =~ m/^(?:a|ab)c$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a repeated group matches' );
my String $s = "abcdab";
if ($s =~ m/^(?:ab|cd)+$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a bounded repeated group matches' );
my String $s = "ababab";
if ($s =~ m/^(?:ab){2,3}$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'an optional group is skipped' );
my String $s = "bar";
if ($s =~ m/^(?:foo)?bar$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'an empty branch matches an empty subject' );
my String $s = "";
if ($s =~ m/^(?:a|)$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '!~ negates an alternation' );
my String $s = "bird";
if ($s !~ m/^(?:cat|dog)$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'an escaped bar is literal' );
my String $s = "a|b";
if ($s =~ m/^a\|b$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'groups nest inside a repeated group' );
my String $s = "cdxabx";
if ($s =~ m/^(?:(?:ab|cd)x)+$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'alternation composes with classes and quantifiers' );
my String $s = "123";
if ($s =~ m/^(?:[a-c]+|\d+)$/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '/i folds plain and anchored literals' );
my String $s = "HeLLo";
if ($s =~ m/^hello$/i) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '/i rejects a different string' );
my String $s = "HELLX";
if ($s =~ m/^hello$/i) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '/i folds bytes inside character classes' );
my String $s = "ABC";
if ($s =~ m/^[a-c]+$/i) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '/i leaves ASCII shorthands intact' );
my String $s = "a7";
if ($s =~ m/^a\d$/i) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '/i composes with quantifiers and alternation' );
my String $s = "AbAB";
if ($s =~ m/^(?:ab)+$/i) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '!~ negates a case-insensitive match' );
my String $s = "HeLLo";
if ($s !~ m/hello/i) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '/m lets ^ match after a newline' );
my String $s = "a\nb";
if ($s =~ m/^b/m) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '/m ^ rejects a substring away from a line start' );
my String $s = "axb";
if ($s =~ m/^b/m) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '/m lets $ match before a newline' );
my String $s = "a\nb\nc";
if ($s =~ m/^b$/m) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'without /m, $ still requires the exact end' );
my String $s = "a\nb\n";
if ($s =~ m/b$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'without /m, ^...$ rejects a middle line' );
my String $s = "a\nb\n";
if ($s =~ m/^b$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '/s lets dot match a newline' );
my String $s = "a\nc";
if ($s =~ m/^a.c$/s) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'without /s, dot still rejects a newline' );
my String $s = "a\nc";
if ($s =~ m/^a.c$/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '/x ignores unescaped whitespace' );
my String $s = "abc";
if ($s =~ m/ a b c /x) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '/x ignores comments through the newline' );
my String $s = "abc";
if ($s =~ m/ a # note
 b c /x) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '/x keeps an escaped space literal' );
my String $s = "a b";
if ($s =~ m/^a\ b$/x) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '/x keeps whitespace inside a character class' );
my String $s = " ";
if ($s =~ m/^[a ]$/x) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '/ims combines case folding, multiline anchors, and dotall' );
my String $s = "A\nB";
if ($s =~ m/^a.b$/ims) { exit 0; }
exit 1;
BROCKEN
};
subtest 'capture groups expose Perl-style match variables natively' => sub {
    native_case( <<'BROCKEN', 0, 'match variables read empty before any match' );
if ($1 eq "") { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '$1 holds the first capture' );
my String $s = "abc";
if ($s =~ m/(b)/) {
    if ($1 eq "b") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, "\$&, \$\`, \$', and \$+ describe the whole match" );
my String $s = "abc";
if ($s =~ m/(b)/) {
    if ($& eq "b") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '$` holds the text before the match' );
my String $s = "abc";
if ($s =~ m/(b)/) {
    if ($` eq "a") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, "\$' holds the text after the match" );
my String $s = "abc";
if ($s =~ m/(b)/) {
    if ($' eq "c") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, '$+ holds the highest-numbered capture that matched' );
my String $s = "abc";
if ($s =~ m/(b)/) {
    if ($+ eq "b") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a failed match leaves the last successful match intact' );
my String $s = "abc";
if ($s =~ m/(b)/) { }
if ($s !~ m/(z)/) {
    if ($1 eq "b") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a skipped group reads as the empty string' );
my String $s = "abc";
if ($s =~ m/(z)?(b)/) {
    if ($1 eq "") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'later captures and $+ survive a skipped earlier group' );
my String $s = "abc";
if ($s =~ m/(z)?(b)/) {
    if ($2 eq "b" && $+ eq "b") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'nested captures are numbered by opening paren' );
my String $s = "abc";
if ($s =~ m/((a)(b))/) {
    if ($1 eq "ab" && $2 eq "a" && $3 eq "b") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'backtracking restores a capture abandoned by an earlier branch' );
my String $s = "abc";
if ($s =~ m/(a|ab)c/) {
    if ($1 eq "ab") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a repeated capture keeps the last iteration' );
if ("aaab" =~ m/(a)+b/) {
    if ($1 eq "a") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'all nine capture slots are available' );
if ("abcdefghi" =~ m/(a)(b)(c)(d)(e)(f)(g)(h)(i)/) {
    if ($9 eq "i") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, "plain literals update \$&, \$\`, and \$'" );
my String $s = "abc";
if ($s =~ m/bc/) {
    if ($& eq "bc" && $` eq "a" && $' eq "") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'match variables survive reassignment of the subject' );
my String $s = "abc";
if ($s =~ m/(b)/) { }
$s = "zzz";
if ($1 eq "b" && $& eq "b" && $` eq "a" && $' eq "c") { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'match variables survive a temporary subject' );
if (("a" . "b" . "c") =~ m/(b)/) { }
if ($1 eq "b" && $& eq "b") { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a failed match leaves the previous captures intact' );
my String $s = "a";
if ($s =~ m/(a)/) { }
$s = "b";
if ($s =~ m/(a)/) { exit 1; }
if ($1 eq "a" && $& eq "a" && $` eq "" && $' eq "" && $+ eq "a") { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'nested captures restore a branch abandoned by a later literal' );
if ("ac" =~ m/((ab)|a)c/) {
    if ($1 eq "a" && $2 eq "") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a repeated capture is forgotten when the final iteration skips it' );
if ("ab" =~ m/^(?:(a)|(b))+$/) {
    if ($1 eq "" && $2 eq "b" && $+ eq "b") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a failed extra iteration restores the previous capture' );
if ("bac" =~ m/^(?:(a)|b)+c$/) {
    if ($1 eq "a") { exit 0; }
}
exit 1;
BROCKEN
};
subtest 'compiled regexes execute natively' => sub {
    native_case( <<'BROCKEN', 0, 'qr// matches a substring directly' );
if ("hello world" =~ qr/hello/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'qr// rejects a missing substring directly' );
if ("hello world" =~ qr/goodbye/) { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '!~ negates a direct compiled regex' );
if ("hello world" !~ qr/goodbye/) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a descriptor stored in ptr is reusable' );
my ptr $re = qr/b/;
if ("abc" =~ $re) { }
else { exit 1; }
if ("xyz" =~ $re) { exit 2; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'compiled descriptors expose capture and match variables' );
my ptr $re = qr/(b)/;
if ("abc" =~ $re) {
    if ($1 eq "b" && $& eq "b" && $` eq "a" && $' eq "c") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'compiled descriptors carry anchors, modifiers, and alternation' );
my ptr $re = qr{^(?:cat|dog)$}i;
if ("DoG" =~ $re) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a repeated descriptor keeps the previous match after a failure' );
my ptr $re = qr/(a)/;
if ("abc" =~ $re) { }
if ("xyz" !~ $re) {
    if ($1 eq "a") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a descriptor stored in an untyped scalar is reusable' );
my $re = qr/b/;
if ("abc" =~ $re) { }
else { exit 1; }
if ("xyz" =~ $re) { exit 2; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'an Any-held descriptor exposes captures and match variables' );
my $re = qr/(b)/;
if ("abc" =~ $re) {
    if ($1 eq "b" && $& eq "b" && $` eq "a" && $' eq "c") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'an Any-held descriptor carries anchors, modifiers, and alternation' );
my $re = qr{^(?:cat|dog)$}i;
if ("DoG" =~ $re) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a repeated Any-held descriptor keeps the previous match after a failure' );
my $re = qr/(a)/;
if ("abc" =~ $re) { }
if ("xyz" !~ $re) {
    if ($1 eq "a") { exit 0; }
}
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a descriptor copied into another untyped scalar keeps its provenance' );
my $re = qr/b/;
my $copy = $re;
if ("abc" =~ $copy) { exit 0; }
exit 1;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a descriptor assigned after declaration is accepted' );
my $re;
$re = qr/b/;
if ("abc" =~ $re) { exit 0; }
exit 1;
BROCKEN
};
subtest 'literal substitution executes natively' => sub {
    native_case( <<'BROCKEN', 0, 's/// replaces the first match and reports success or failure' );
my String $s = "abcabc";
my $yes = $s =~ s/bc/X/;
if (!$yes || $s ne "aXabc") { exit 1; }
my $no = $s =~ s/z/Y/;
if ($no || $s ne "aXabc") { exit 2; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 's/// writes an untyped scalar back as a string' );
my $s = "abcabc";
my $ok = $s =~ s/bc/X/;
if (!$ok || $s ne "aXabc") { exit 1; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'anchors and modifiers apply to substitution patterns' );
my String $s = "abcabc";
my $start = $s =~ s/^abc/X/;
if (!$start || $s ne "Xabc") { exit 1; }
my $end = $s =~ s/abc$/Y/;
if (!$end || $s ne "XY") { exit 2; }
my String $t = "aBc";
my $fold = $t =~ s/abc/Z/i;
if (!$fold || $t ne "Z") { exit 3; }
my String $u = "abc";
my $extended = $u =~ s/ a b c / X Y /x;
if (!$extended || $u ne " X Y ") { exit 4; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a successful substitution updates the match variables' );
my String $s = "abc";
my $ok = $s =~ s/(b)/X/;
if (!$ok || $s ne "aXc") { exit 1; }
if ($1 ne "b" || $& ne "b" || $` ne "a" || $' ne "c" || $+ ne "b") { exit 2; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, "a failed substitution leaves the target and previous match intact" );
my String $s = "abc";
$s =~ m/(b)/;
my $ok = $s =~ s/(z)/X/;
if ($ok || $s ne "abc") { exit 1; }
if ($1 ne "b" || $& ne "b" || $` ne "a" || $' ne "c") { exit 2; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'paired delimiters and escaped replacement characters work' );
my String $s = "a/b/c";
my $braced = $s =~ s{b}{X};
if (!$braced || $s ne "a/X/c") { exit 1; }
my String $t = "a!b!c";
my $repeated = $t =~ s!b!Y!;
if (!$repeated || $t ne "a!Y!c") { exit 2; }
my String $u = "abc";
my $escaped = $u =~ s/b/\$1/;
if (!$escaped || $u !~ m/a\$1c/) { exit 3; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, '/s, empty patterns, and empty replacements are handled' );
my String $s = "aXb\nc";
my $dot = $s =~ s/a.*c/Z/s;
if (!$dot || $s ne "Z") { exit 1; }
my String $t = "abc";
my $empty_pattern = $t =~ s//Y/;
if (!$empty_pattern || $t ne "Yabc") { exit 2; }
my String $u = "abc";
my $empty_replacement = $u =~ s/b//;
if (!$empty_replacement || $u ne "ac") { exit 3; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'm// after s/// sees the rewritten subject' );
my String $s = "abc";
$s =~ s/b/X/;
if ($s !~ m/aXc/) { exit 1; }
if ($s =~ m/z/) { exit 2; }
if ($& ne "aXc") { exit 3; }
exit 0;
BROCKEN
};
subtest 'compiled descriptors substitute natively' => sub {
    native_case( <<'BROCKEN', 0, 's/$re/ replaces the first match and reports failure' );
my String $s = "abcabc";
my ptr $re = qr/bc/;
my $yes = $s =~ s/$re/X/;
if (!$yes || $s ne "aXabc") { exit 1; }
my ptr $none = qr/z/;
my $no = $s =~ s/$none/Y/;
if ($no) { exit 2; }
if ($s ne "aXabc") { exit 3; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a compiled descriptor substitution exposes capture and match variables' );
my String $s = "abc";
my ptr $re = qr/(b)/;
my $ok = $s =~ s/$re/X/;
if (!$ok || $s ne "aXc") { exit 1; }
if ($1 ne "b" || $& ne "b" || $` ne "a" || $' ne "c" || $+ ne "b") { exit 2; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'descriptors carry anchors, modifiers, and alternation into s///' );
my String $s = "abcabc";
my ptr $start = qr/^abc/;
my $first = $s =~ s/$start/X/;
if (!$first || $s ne "Xabc") { exit 1; }
my String $t = "DoG";
my ptr $fold = qr{^(?:cat|dog)$}i;
my $folded = $t =~ s/$fold/Y/;
if (!$folded || $t ne "Y") { exit 2; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a failed descriptor substitution preserves the target and previous match' );
my String $s = "abc";
my ptr $re = qr/(a)/;
my $ok = $s =~ s/$re/X/;
if (!$ok || $s ne "Xbc") { exit 1; }
my $failed = $s =~ s/$re/Y/;
if ($failed || $s ne "Xbc") { exit 2; }
if ($1 ne "a" || $& ne "a") { exit 3; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'paired delimiters and empty replacements work with descriptor patterns' );
my String $s = "a/b/c";
my ptr $re = qr/b/;
my $braced = $s =~ s{$re}{X};
if (!$braced || $s ne "a/X/c") { exit 1; }
my String $t = "abc";
my $removed = $t =~ s/$re//;
if (!$removed || $t ne "ac") { exit 2; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'an Any-held descriptor substitutes and reports failure' );
my String $s = "abcabc";
my $re = qr/bc/;
my $yes = $s =~ s/$re/X/;
if (!$yes || $s ne "aXabc") { exit 1; }
my $none = qr/z/;
my $no = $s =~ s/$none/Y/;
if ($no) { exit 2; }
if ($s ne "aXabc") { exit 3; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'an Any-held descriptor substitution exposes capture variables' );
my String $s = "abc";
my $re = qr/(b)/;
my $ok = $s =~ s/$re/X/;
if (!$ok || $s ne "aXc") { exit 1; }
if ($1 ne "b" || $& ne "b" || $` ne "a" || $' ne "c" || $+ ne "b") { exit 2; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a failed Any-held descriptor substitution preserves the target and match' );
my String $s = "abc";
my $re = qr/(a)/;
my $ok = $s =~ s/$re/X/;
if (!$ok || $s ne "Xbc") { exit 1; }
my $failed = $s =~ s/$re/Y/;
if ($failed || $s ne "Xbc") { exit 2; }
if ($1 ne "a" || $& ne "a") { exit 3; }
exit 0;
BROCKEN
    native_case( <<'BROCKEN', 0, 'a copied Any-held descriptor substitutes' );
my String $s = "abc";
my $re = qr/b/;
my $copy = $re;
my $ok = $s =~ s/$copy/X/;
if (!$ok || $s ne "aXc") { exit 1; }
exit 0;
BROCKEN
};
subtest 'a mixed regex corpus agrees with Perl' => sub {

    # Expected values come from Perl's own engine, so this pins behaviour rather than restating a hand-written table.
    # One generated native program keeps the corpus cheap to run: a non-zero exit identifies the first divergent case.
    # Cases where Brocken deliberately differs from Perl -- non-/m `$` is exact-end rather than "before a final newline"
    # -- are left out; both engines agree on every case in this corpus.
    my @corpus = (
        [ '',          'a',                                  '' ],
        [ 'a',         'a',                                  '' ],
        [ 'abc',       'b',                                  '' ],
        [ 'abc',       'bc$',                                '' ],
        [ 'abc',       '^ab',                                '' ],
        [ 'abc',       '^abc$',                              '' ],
        [ 'abcd',      '^abc$',                              '' ],
        [ "a\nc",      'a.b',                                '' ],
        [ 'axc',       'a.b',                                '' ],
        [ 'a.b',       'a\.b',                               '' ],
        [ 'abc',       'a|b',                                '' ],
        [ 'bcd',       'a|b',                                '' ],
        [ 'abcdab',    '^(?:ab|cd)+$',                       '' ],
        [ 'ac',        '^(?:ab|cd)+$',                       '' ],
        [ 'aaaab',     '^a{2,4}$',                           '' ],
        [ 'aaaaa',     '^a{2,4}$',                           '' ],
        [ 'abc',       '^[a-c]+$',                           '' ],
        [ 'z',         '^[a-c]+$',                           '' ],
        [ 'a7',        '^\d+$',                              '' ],
        [ '7x',        '^\d+$',                              '' ],
        [ 'a_9',       '^\w+$',                              '' ],
        [ 'a-',        '^\w+$',                              '' ],
        [ "a\tb",      '^a\sb$',                             '' ],
        [ 'a7',        '^\D$',                               '' ],
        [ 'a',         '^\D$',                               '' ],
        [ 'HeLLo',     '^hello$',                            'i' ],
        [ 'HELLX',     '^hello$',                            'i' ],
        [ 'ABC',       '^[a-c]+$',                           'i' ],
        [ 'AbAB',      '^(?:ab)+$',                          'i' ],
        [ "a\nb",      '^b$',                                'm' ],
        [ 'axb',       '^b$',                                'm' ],
        [ "a\nb",      '^a$',                                'm' ],
        [ "a\nb\nc",   '^b$',                                'm' ],
        [ "a\nbX",     'b$',                                 '' ],
        [ "a\nb\n",    '^b$',                                '' ],
        [ "a\nc",      '^a.c$',                              's' ],
        [ "a\nc",      '^a.c$',                              '' ],
        [ "A\nB",      '^a.b$',                              'ims' ],
        [ 'abc',       '(b)',                                '' ],
        [ 'abc',       '((a)(b))',                           '' ],
        [ 'abc',       '(a|ab)c',                            '' ],
        [ 'abc',       '(z)?(b)',                            '' ],
        [ 'b',         '(a)?b',                              '' ],
        [ 'aaab',      '(a)+b',                              '' ],
        [ 'aab',       '(a*)(b)',                            '' ],
        [ 'abc',       '((a|b)+)c',                          '' ],
        [ 'abc',       '(?:(a)|b)+',                         '' ],
        [ 'ab',        '(?:(a)|(b))+',                       '' ],
        [ 'bac',       '^(?:(a)|b)+c$',                      '' ],
        [ 'ac',        '((ab)|a)c',                          '' ],
        [ 'ab',        '^(a)(b)$',                           '' ],
        [ 'abc',       '^(a)?(b)c$',                         '' ],
        [ 'xyz',       '^(a)?(b)c$',                         '' ],
        [ 'aaa',       '^(a){2}$',                           '' ],
        [ 'aa',        '^(a){2}$',                           '' ],
        [ 'abcdefghi', '^(?:(a)(b)(c)(d)(e)(f)(g)(h)(i))+$', '' ]
    );
    my $quote = sub ($text) {
        $text =~ s/\\/\\\\/g;
        $text =~ s/"/\\"/g;
        $text =~ s/\n/\\n/g;
        $text =~ s/\r/\\r/g;
        $text =~ s/\t/\\t/g;
        return '"' . $text . '"';
    };
    my @lines = ('my String $s = "";');
    my ( $whole, $before, $after, $plus ) = ( '', '', '', '' );
    my @caps = ('') x 9;
    my $id   = 0;
    for my $case (@corpus) {
        my ( $subject, $pattern, $flags ) = @$case;
        my $re = eval {qr/(?$flags:$pattern)/};
        die "bad Perl regex /$pattern/$flags: $@" if $@;
        my $ok = $subject =~ $re;
        if ($ok) {
            $whole  = substr( $subject, $-[0], $+[0] - $-[0] );
            $before = substr( $subject, 0,     $-[0] );
            $after  = substr( $subject, $+[0] );
            $plus   = '';
            my $best = 0;
            for my $i ( 1 .. 9 ) {
                $best = $i if defined $-[$i];
            }
            $plus = substr( $subject, $-[$best], $+[$best] - $-[$best] ) if $best;
            for my $i ( 1 .. 9 ) {
                $caps[ $i - 1 ] = defined $-[$i] ? substr( $subject, $-[$i], $+[$i] - $-[$i] ) : '';
            }
        }
        $id++;
        push @lines, '$s = ' . $quote->($subject) . ';';
        my $op = $ok ? '!~' : '=~';
        push @lines, 'if ($s ' . $op . ' m!' . $pattern . '!' . $flags . ') { exit ' . $id . '; }';
        for my $i ( 1 .. 9 ) {
            push @lines, 'if ($' . $i . ' ne ' . $quote->( $caps[ $i - 1 ] ) . ') { exit ' . $id . '; }';
        }
        push @lines, 'if ($& ne ' . $quote->($whole) . ') { exit ' . $id . '; }';
        push @lines, 'if ($` ne ' . $quote->($before) . ') { exit ' . $id . '; }';
        push @lines, "if (\$' ne " . $quote->($after) . ') { exit ' . $id . '; }';
        push @lines, 'if ($+ ne ' . $quote->($plus) . ') { exit ' . $id . '; }';
    }
    push @lines, 'exit 0;';
    native_case( join( "\n", @lines ), 0, 'regex behaviour matches Perl across the supported subset' );
};
done_testing;
