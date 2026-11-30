use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken::Tooling qw[diagnostics];
subtest 'clean compile returns no diagnostics' => sub {
    my $diagnostics = diagnostics( 'exit 0;', 'ok.brocken' );
    is $diagnostics, [], 'empty diagnostic list';
};
subtest 'ordinary compile errors keep their message and gain a Pod summary' => sub {
    my $src = <<'BROCKEN';
use brocken::pod6;
=for sub broken
Breaks intentionally.

sub broken() :returns(i64) {
    return nope();
}
BROCKEN
    my $diagnostics = diagnostics( $src, 'broken.brocken' );
    is scalar @$diagnostics, 1, 'one diagnostic returned';
    my $d = $diagnostics->[0];
    like $d->{message}, qr/Undefined function 'nope'/, 'compiler message is preserved verbatim';
    is $d->{severity},                1,                       'diagnostic severity is an error';
    is $d->{source},                  'brocken',               'diagnostic source is brocken';
    is $d->{range}{start}{line},      5,                       'error line is zero-based';
    is $d->{data}{pod_summary},       'Breaks intentionally.', 'nearby attached doc is attached as a summary';
    is $d->{data}{pod_symbol},        'broken',                'summary records the documented symbol';
    is $d->{data}{pod_block}{symbol}, 'broken',                'summary includes block metadata';
};
subtest 'Pod read errors keep their exact message' => sub {
    my $src = <<'BROCKEN';
use brocken::pod6;
=begin data :name<defaults>
value
=end data
exit length(pod_data('missing'));
BROCKEN
    my $diagnostics = diagnostics( $src, 'pod_read.brocken' );
    is scalar @$diagnostics, 1, 'one diagnostic returned';
    my $d = $diagnostics->[0];
    like $d->{message}, qr/No Pod6 data block named 'missing'/, 'targeted Pod error is preserved';
    is $d->{range}{start}{line}, 4, 'line is extracted from the compiler location';
    ok( !exists $d->{data}, 'no summary is invented for a missing block' );
};
subtest 'non-literal Pod reads keep their exact message' => sub {
    my $src = <<'BROCKEN';
use brocken::pod6;
=begin data :name<defaults>
value
=end data
my $name = 'defaults';
exit length(pod_data($name));
BROCKEN
    my $diagnostics = diagnostics( $src, 'dynamic.brocken' );
    is scalar @$diagnostics, 1, 'one diagnostic returned';
    like $diagnostics->[0]{message}, qr/pod_data\(\) expects a string literal argument/, 'literal-only guard is preserved';
};
subtest 'non-Pod6 programs keep the ordinary undefined function diagnostic' => sub {
    my $diagnostics = diagnostics( "exit length(pod_data('x'));", 'plain.brocken', pod6 => 0 );
    is scalar @$diagnostics, 1, 'one diagnostic returned';
    like $diagnostics->[0]{message}, qr/Undefined function 'pod_data'/, 'default diagnostic is unchanged';
    ok( !exists $diagnostics->[0]{data}, 'no Pod summary is attached' );
};
subtest 'meta annotations stay inert unless the meta gate is explicit' => sub {
    my $src = <<'BROCKEN';
use brocken::pod6;
=begin meta :bad<value>
ignored
=end meta
exit 0;
BROCKEN
    is diagnostics( $src, 'meta.brocken' ), [], 'meta block is opaque without the gate';
    my $diagnostics = diagnostics( $src, 'meta.brocken', pod6_meta => 1 );
    is scalar @$diagnostics, 1, 'meta gate produces a diagnostic';
    like $diagnostics->[0]{message}, qr/Unsupported Pod6 meta config ':bad'/, 'meta validation message is preserved';
    is $diagnostics->[0]{range}{start}{line},      1, 'meta error line is extracted';
    is $diagnostics->[0]{range}{start}{character}, 0, 'meta error without a column defaults to zero';
};
done_testing;
