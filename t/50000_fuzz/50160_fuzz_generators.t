use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken::Fuzz;
use Math::BigInt ();
no warnings qw[experimental::class];

sub fresh_state {
    my %vars  = ( a => 3, b => 5 );
    my %types = map { $_ => { bits => 64, signed => 1 } } qw[a b];
    return ( \%vars, \%types, [qw[a b]] );
}
subtest 'statement selector reaches every optional generator' => sub {
    my $fuzz      = Brocken::Fuzz->new( seed => 20261122 );
    my %arrays    = ( arr1 => [ 2, 7 ] );
    my %instances = ( obj1 => { class => 'Point', fields => { f1 => 11 } } );
    my %boxed     = ( b1   => { kind  => 'int',   value  => 4 }, b2 => { kind => 'string', value => 'hello' } );
    my %seen;
    srand(20261122);
    for ( 1 .. 300 ) {
        my ( $vars, $types, $names ) = fresh_state();
        my $stmt = $fuzz->_random_stmt( $vars, $types, $names, 1, [], \%arrays, ['arr1'], \%instances, ['obj1'], \%boxed, [ keys %boxed ] );
        my $code = $stmt->{code} // '';
        $seen{say}         = 1 if $code =~ /say\(/;
        $seen{array_read}  = 1 if $code =~ /\@arr1\[/;
        $seen{class_read}  = 1 if $code =~ /\$obj1->f1\(\)/;
        $seen{class_write} = 1 if $code =~ /\$obj1->set_f1\(/;
        $seen{boxed}       = 1 if $code =~ /\$b[12]/;
    }
    ok $seen{$_}, "$_ generator is reachable with its normal preconditions" for qw[say array_read class_read class_write boxed];
};
subtest 'boxed Int and String generators keep literal oracle exact' => sub {
    my $fuzz = Brocken::Fuzz->new( seed => 7 );
    for my $case ( [ int => 42 => 'my Int $b1 = 42;' ], [ string => 'hi' => 'my String $b1 = "hi";' ] ) {
        my ( $kind, $value, $decl ) = @$case;
        my %boxed = ( b1 => { kind => $kind, value => $value } );
        my $stmt  = $fuzz->_gen_boxed_stmt( \%boxed, ['b1'] );
        like $stmt->{code},            qr/\$b1/, "$kind statement uses the boxed variable";
        like $stmt->{expected_output}, qr/\n\z/, "$kind statement supplies a newline-terminated oracle";
        my $result
            = $fuzz->test_program( { source => "$decl\n$stmt->{code}\nexit 0;\n", expected => 0, expected_stdout => $stmt->{expected_output} } );
        is $result->{status}, 'pass', "$kind boxed statement compiles and prints the expected value" or
            diag "FAIL: $result->{reason}\nSource:\n$decl\n$stmt->{code}";
    }
};
subtest 'class constructor uses variable names with sigils' => sub {
    my $fuzz = Brocken::Fuzz->new( seed => 3 );
    my ( $vars, $types, $names ) = fresh_state();
    my $meta  = { fields => [ { name => 'f1', bits => 64, signed => 1 } ] };
    my $found = 0;
    for my $seed ( 1 .. 40 ) {
        srand($seed);
        my $res  = $fuzz->_gen_class_construct( 'Point', $meta, $vars, $types, $names, 'obj1' );
        my $code = $res->{code} // '';
        next unless $code =~ /f1 => \$([ab])\b/;
        $found++;
        unlike $code, qr/f1 => [ab]\b/, 'constructor argument is a variable, not a bareword';
    }
    ok $found > 0, 'variable initializer was generated';
};
subtest 'random 16-byte values are full-width Math::BigInts' => sub {
    my $fuzz = Brocken::Fuzz->new( seed => 11 );
    srand(11);
    my @values = map { $fuzz->_rand_bytes(16) } 1 .. 24;
    ok $_->isa('Math::BigInt'), 'byte accumulator returns Math::BigInt' for @values;
    my $u64_max = Math::BigInt->new(1)->blsft(64);
    ok scalar( grep { $_ > $u64_max } @values ) > 0, 'some values use bits above 64';
    srand(11);
    my @again = map { $fuzz->_rand_bytes(16) } 1 .. 24;
    is join( ',', map {"$_"} @again ), join( ',', map {"$_"} @values ), 'byte stream is seed-replayable';
};
subtest 'wide profile case ids round-trip with their profile' => sub {
    my $id = Brocken::Fuzz::encode_case_id( 20261122, 7, 20, 5, 'wide' );
    is length( pack( 'H*', $id ) ), 11, 'wide ids carry the profile byte';
    is( [ Brocken::Fuzz::decode_case_id($id) ], [ 20261122, 7, 20, 5, 'wide' ], 'decoded profile is wide' );
};
subtest 'wide profile generates replayable full-width stringification programs' => sub {
    my $fuzz = Brocken::Fuzz->new( seed => 20261122, profile => 'wide' );
    srand(20261122);
    my $program = $fuzz->generate_program( 8, 4 );
    my $source  = $program->{source};
    like $source,   qr/use feature 'brocken_native_types';/,      'wide programs enable native types';
    like $source,   qr/my i128 \$wi = -?\d+;/,                    'typed i128 declaration is present';
    like $source,   qr/my u128 \$wu = \d+;/,                      'typed u128 declaration is present';
    like $source,   qr/my \$wb[12] = -?\d+;/,                     'untyped wide box declarations are present';
    unlike $source, qr{/|%|<<|>>},                                'wide profile avoids wide arithmetic paths';
    like $source,   qr/\bmy f64 \$wf\d+ = /,                      'wide profile includes f64 conversion sources';
    like $source,   qr/\bmy (?:i128|u128) \$w[iu]\d+ = \$wf\d+;/, 'f64 sources feed wide integer conversions';
    my @lines = split /\n/, $program->{expected_stdout} // '';
    ok @lines >= 1,                                   'wide program records stdout expectations';
    ok scalar( grep { length($_) > 20 } @lines ) > 0, 'expectations contain full-width decimal values';
    srand(20261122);
    my $again = $fuzz->generate_program( 8, 4 );
    is( $again, $program, 'wide generation is seed-replayable' );
    my $result = $fuzz->test_program($program);
    is $result->{status}, 'pass', 'wide generated program compiles, runs, and matches its decimal oracle' or
        diag "FAIL: $result->{reason}\nSource:\n$source";
};
done_testing;
