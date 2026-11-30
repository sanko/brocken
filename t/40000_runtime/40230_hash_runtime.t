use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[executable_targets];

# `$h{...}` (the element form; the older `%h{...}` still works) is lowered to the runtime open-addressing table
# (lib/Brocken/Runtime/core.brocken). Keys are NUL-terminated strings;
# values are owned dynamic boxes, so these snippets pin down the observable behaviour: last-write-wins, a missing key
# reading as undef (0 when unboxed), growth rehashing without losing entries, and integer keys being stringified. Wasm is
# excluded because string-literal keys need rodata, which the Wasm backend does not emit yet.
my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();

sub answers( $source, $want, $label ) {
    Test2::Tools::Brocken::answers( $source, $want, $label, targets => [@native_targets] );
}
subtest 'set then get round-trips a value' => sub {
    answers( 'my %h; %h{"a"} = 42; exit %h{"a"};', 42, 'one key reads back' );
};
subtest 'a missing key reads as undef (0 unboxed)' => sub {
    answers( 'my %h; %h{"a"} = 7; exit %h{"absent"};', 0, 'missing key is undef -> 0' );
};
subtest 'two keys keep independent values' => sub {
    answers( 'my %h; %h{"a"} = 1; %h{"b"} = 2; exit %h{"a"};', 1, 'first key unchanged' );
    answers( 'my %h; %h{"a"} = 1; %h{"b"} = 2; exit %h{"b"};', 2, 'second key stored separately' );
};
subtest 'a repeated key overwrites in place' => sub {
    answers( 'my %h; %h{"x"} = 10; %h{"x"} = 30; exit %h{"x"};',               30, 'last write wins' );
    answers( 'my %h; %h{"x"} = 10; %h{"y"} = 20; %h{"x"} = 30; exit %h{"y"};', 20, 'the other key is untouched' );
};
subtest 'growth past the initial capacity keeps every entry' => sub {
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; %h{"c"}=3; %h{"d"}=4; %h{"e"}=5; %h{"f"}=6; %h{"g"}=7; %h{"h"}=8; %h{"i"}=9; exit %h{"a"};',
        1, 'the first key survives two rehashes' );
    answers( 'my %h; %h{"a"}=1; %h{"b"}=2; %h{"c"}=3; %h{"d"}=4; %h{"e"}=5; %h{"f"}=6; %h{"g"}=7; %h{"h"}=8; %h{"i"}=9; exit %h{"i"};',
        9, 'the newest key survives' );
};
subtest 'many keys all remain addressable' => sub {
    my $src = 'my %h;';
    my $n   = 64;
    for my $i ( 0 .. $n - 1 ) {
        $src .= qq{ %h{"key$i"} = $i;};
    }

    # Each key holds its index; sum the first 64 natural numbers mod 256 to fold the whole table into one exit status.
    my $sum = 0;
    $sum = ( $sum + $_ ) % 256 for 0 .. $n - 1;
    answers( $src . ' my i64 $t = 0;' . join( '', map {" \$t = \$t + %h{\"key$_\"};"} 0 .. $n - 1 ) . ' exit $t;',
        $sum, "all $n keys accumulate to $sum mod 256" );
};
subtest 'integer keys are stringified' => sub {
    answers( 'my %h; %h{1} = 5; exit %h{1};',            5, 'integer key round-trips' );
    answers( 'my %h; %h{7} = 3; %h{8} = 4; exit %h{7};', 3, 'two integer keys stay distinct' );
};
subtest 'values are read back as dynamic and usable in arithmetic' => sub {
    answers( 'my %h; %h{"k"} = 5; exit %h{"k"} + 37;', 42, 'a stored value adds' );
};
subtest 'reading a key whose value was overwritten releases the old box' => sub {

    # A 24-key table forces the table through several rehashes while every value is replaced once; a dangling or
    # double-freed box would show up as a wrong sum or a crash.
    answers( 'my %h;' . join( '', map {qq{ %h{"k$_"} = $_;}} 0 .. 23 ) . join( '', map {qq{ %h{"k$_"} = $_ + 100;}} 0 .. 23 ) . ' exit %h{"k23"};',
        123, 'the last replaced value reads back' );
};
subtest 'exists reports membership, not truthiness' => sub {
    answers( 'my %h; %h{"a"} = 1; if (exists %h{"a"}) { exit 1; } exit 0;', 1, 'a present key exists' );
    answers( 'my %h; %h{"a"} = 1; if (exists %h{"b"}) { exit 1; } exit 0;', 0, 'an absent key does not exist' );
    answers( 'my %h; %h{"a"} = 0; if (exists %h{"a"}) { exit 1; } exit 0;', 1, 'a key holding a false value still exists' );
    answers( 'my %h; if (exists %h{"x"}) { exit 1; } exit 0;',              0, 'an empty hash has no keys' );
    answers( 'my %h; %h{1} = 5; if (exists %h{1}) { exit 1; } exit 0;',     1, 'an integer key is found' );
};
subtest 'exists survives a rehash' => sub {
    my $src = 'my %h;' . join( '', map {qq{ %h{"k$_"} = $_;}} 0 .. 15 );
    answers( $src . ' if (exists %h{"k0"}) { exit 1; } exit 0;',   1, 'the first key still exists after growing' );
    answers( $src . ' if (exists %h{"nope"}) { exit 1; } exit 0;', 0, 'an absent key is still absent after growing' );
};
subtest 'the $ sigil reads and writes a hash element' => sub {
    answers( 'my %h; $h{"a"} = 42; exit $h{"a"};',                                          42, 'a store and read through $h{k}' );
    answers( 'my %h; $h{"a"} = 1; $h{"b"} = 2; exit $h{"a"} + $h{"b"};',                    3,  'two elements stay independent' );
    answers( 'my %h; $h{"a"} = 5; if (exists $h{"a"}) { exit 1; } exit 0;',                 1,  'exists accepts $h{k}' );
    answers( 'my %h; $h{"a"} = 5; delete $h{"a"}; if (exists $h{"a"}) { exit 1; } exit 0;', 0,  'delete accepts $h{k}' );
    answers( 'my %h; $h{"n"} = 4; $h{"n"} += 3; exit $h{"n"};',                             7,  'compound assignment through $h{k}' );
    answers( 'my %h; %h{"a"} = 8; exit $h{"a"};',                                           8,  '$h{k} reads a key stored through %h{k}' );
};

# A key whose static type is `Any` is a box, not a string pointer. The runtime stringifies it through the box's tag
# rather than reading the payload as a pointer -- a boxed integer's payload is its value, so the naive reinterpretation
# dereferenced a small integer. A closure call always yields a box, which is how this first showed up.
subtest 'a dynamic (Any) key is stringified through its box' => sub {
    answers( 'my Any $k = 5; my %h; %h{$k} = 9; exit %h{5};',                                9, 'an integer box key stringifies' );
    answers( 'my Any $k = "x"; my %h; %h{$k} = 9; exit %h{"x"};',                            9, 'a String box key stringifies' );
    answers( 'my Any $k = 1.5; my %h; $h{$k} = 9; exit $h{$k};',                             9, 'a float box key stringifies' );
    answers( 'my Any $k; my %h; $h{$k} = 3; exit %h{""};',                                   3, 'an undef key is the empty string' );
    answers( 'my $k = sub () :returns(i64) { return 1; }; my %h; %h{$k()} = 5; exit %h{1};', 5, 'a closure call as a store key' );
    answers( 'my $k = sub () :returns(i64) { return 1; }; my %h; %h{1} = 7; exit %h{$k()};', 7, 'a closure call as a read key' );
    answers( 'my $k = sub () :returns(i64) { return 1; }; my %h; $h{1} = 5; if (exists $h{$k()}) { exit 1; } exit 0;',
        1, 'a closure call as an exists key' );
    answers( 'my $k = sub () :returns(i64) { return 1; }; my %h; $h{1} = 5; delete $h{$k()}; if (exists $h{1}) { exit 1; } exit 0;',
        0, 'a closure call as a delete key' );
};
done_testing;
