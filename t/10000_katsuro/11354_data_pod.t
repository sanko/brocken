use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Brocken::Katsuro::Lexer;
use Test2::Tools::Brocken qw[answers executable_targets];

my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

subtest 'line-start data markers end the compilation unit' => sub {
    for my $marker ( '__END__', '__DATA__' ) {
        my $source = "my i64 \$x = 1;\n$marker\nmy i64 \$y = 2;\n";
        my $tokens = Brocken::Katsuro::Lexer->new( source => $source )->lex();
        is( $tokens->[-1]{type}, 'EOF', "$marker leaves a terminated token stream" );
        ok( !grep( { $_->{type} eq 'VAR' && $_->{value} eq '$y' } @$tokens ), "$marker stops before later declarations" );
    }
};

subtest 'data markers are only recognized at line start' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => 'my i64 $x = 1; __END__ not a marker' )->lex();
    ok( ( grep { $_->{type} eq 'IDENT' && $_->{value} eq '__END__' } @$tokens ), 'mid-line marker is an identifier' );
    is( $tokens->[-1]{type}, 'EOF', 'mid-line marker did not end lexing early' );
};

subtest 'POD blocks are skipped through =cut' => sub {
    my $source = <<'BROCKEN';
my i64 $x = 1;
=head1 NAME

q{not code} and __END__ inside POD

=cut
my i64 $y = 2;
BROCKEN
    my $tokens = Brocken::Katsuro::Lexer->new( source => $source )->lex();
    is( [ map { $_->{value} } grep { $_->{type} eq 'VAR' } @$tokens ], [qw[$x $y]], 'only real declarations survive' );
    is scalar( grep { $_->{value} eq 'not' } @$tokens ), 0, 'POD text is not tokenized';
};

subtest 'POD without =cut consumes the rest of the unit' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => "my i64 \$x = 1;\n=head1 ONLY\n\nmy i64 \$y = 2;\n" )->lex();
    ok( !grep( { $_->{type} eq 'VAR' && $_->{value} eq '$y' } @$tokens ), 'unclosed POD skips to EOF' );
};

subtest 'POD directives inside strings are untouched' => sub {
    my $tokens = Brocken::Katsuro::Lexer->new( source => 'my String $s = "=head1 not POD";' )->lex();
    is scalar( grep { $_->{type} eq 'STRING' } @$tokens ), 1, 'the whole string is one STRING token';
};

subtest 'source with POD and data still compiles and runs' => sub {
    my $source = <<'BROCKEN';
my i64 $x = 4;
=head1 EXAMPLE

This text is not part of the program.

=cut
exit $x * 2;
__DATA__
not parsed
BROCKEN
    answers( $source, 8, 'POD and __DATA__ do not affect execution', targets => [@native_targets] );
};

done_testing;
