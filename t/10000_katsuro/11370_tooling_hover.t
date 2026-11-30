use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken::Tooling qw[hover];

sub greeting_source {
    return <<'BROCKEN';
use brocken::pod6;

=for method greet :kind<Method>
Greets one caller.

sub greet(String $who) :returns(String) { return $who; }

exit 0;
BROCKEN
}
subtest 'hover returns the attached WHY block' => sub {
    my $hover = hover( greeting_source(), 'hover.brocken', 5, 6 );
    is ref($hover),                       'HASH',               'hover returns a plain data structure';
    is $hover->{symbol},                  'greet',              'identifier under the cursor is resolved';
    is $hover->{contents}{kind},          'markdown',           'hover contents are Markdown';
    is $hover->{contents}{value},         'Greets one caller.', 'hover body is the attached doc text';
    is $hover->{block}{directive},        'for',                'block directive is preserved';
    is $hover->{block}{symbol},           'greet',              'block symbol is preserved';
    is $hover->{block}{config}[0]{key},   'kind',               'config entries are copied as plain data';
    is $hover->{block}{config}[0]{value}, 'Method',             'config values are copied as plain data';
    is $hover->{range}{start}{line},      5,                    'LSP line is zero-based';
    is $hover->{range}{start}{character}, 4,                    'range starts at the identifier';
    is $hover->{range}{end}{character},   9,                    'range ends after the identifier';
};
subtest 'hover accepts &-prefixed symbol spellings' => sub {
    my $src = <<'BROCKEN';
use brocken::pod6;
=for method greet
Greets one caller.

sub greet() :returns(i64) { return 1; }
exit length(WHY(&greet));
BROCKEN
    my $hover = hover( $src, 'hover.brocken', 5, 18 );
    ok( $hover, 'hover found a block' );
    is $hover->{symbol},                  'greet',              'sigil is stripped from the hovered symbol';
    is $hover->{contents}{value},         'Greets one caller.', 'same doc is returned for &greet';
    is $hover->{range}{start}{character}, 16,                   'range includes the ampersand';
    is $hover->{range}{end}{character},   22,                   'range covers the full spelling';
};
subtest 'hover resolves class-qualified method docs from an unqualified name' => sub {
    my $src = <<'BROCKEN';
use brocken::pod6;
class Point {
=for method move
Moves the point.

    method move(i64 $dx) :returns(i64) { return $dx; }
}
BROCKEN
    my $hover = hover( $src, 'hover.brocken', 5, 12 );
    ok( $hover, 'hover found a block' );
    is $hover->{symbol},          'move',             'source spelling is the unqualified method name';
    is $hover->{contents}{value}, 'Moves the point.', 'qualified doc is returned';
    is $hover->{block}{symbol},   'Point::move',      'block metadata keeps the qualified symbol';
    $hover = hover( $src, 'hover.brocken', 5, 12 );
    is $hover->{contents}{value}, 'Moves the point.', 'hover is stable across calls';
};
subtest 'hover returns nothing without a Pod document' => sub {
    my $src = <<'BROCKEN';
=for method greet
Greets one caller.
=cut
sub greet() :returns(i64) { return 1; }
BROCKEN
    my $hover = hover( $src, 'plain.brocken', 3, 5, pod6 => 0 );
    ok( !defined $hover, 'no hover when the tooling call disables Pod6 and the source does not opt in' );
};
subtest 'hover returns nothing for unknown or out-of-range positions' => sub {
    my $src = greeting_source();
    ok( !defined hover( $src, 'hover.brocken', 100, 0 ),  'out-of-range line' );
    ok( !defined hover( $src, 'hover.brocken', 5,   0 ),  'identifier without attached docs' );
    ok( !defined hover( $src, 'hover.brocken', 5,   99 ), 'out-of-range character' );
};
done_testing;
