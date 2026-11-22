use v5.42;
use Test2::V0 '!subtest';
use Test2::Util::Importer 'Test2::Tools::Subtest' => ( subtest_streamed => { -as => 'subtest' } );
use blib;
use Brocken;
use Test2::Tools::Brocken qw[answers executable_targets];

my @native_targets = grep { $_->[0] ne 'wasm32-unknown-wasi' } executable_targets();
sub native_case { answers( $_[0], $_[1], $_[2], targets => [@native_targets] ) }

subtest 'our parses as a persistent scalar declaration' => sub {
    my $decl = Brocken->new->parse('our i64 $x = 5;')->statements->[0];
    isa_ok( $decl, ['Brocken::Katsuro::AST::Stmt::VarDecl'] );
    is( $decl->storage, 'our', 'storage records the package-global declaration' );
    is( $decl->name,    'x',   'name is kept without the sigil' );
    ok( defined $decl->state_slot, 'the global owns a persistent state-table slot' );
};

subtest 'our globals are shared across functions' => sub {
    native_case(
        'our i64 $x = 4; sub bump() :returns(i64) { $x = $x + 1; return $x; } exit bump() * 10 + bump();',
        56,
        'two functions read and write the same package slot'
    );
    native_case(
        'sub set(i64 $v) :returns(i64) { our i64 $x; $x = $v; return 0; }'
            . ' sub get() :returns(i64) { our i64 $x; return $x; }'
            . ' exit set(9) * 0 + get();',
        9,
        'repeating our $x names the same global rather than a fresh cell'
    );
};

subtest 'our globals are visible inside closures' => sub {
    native_case(
        'our i64 $n = 1; my $f = sub { $n = $n + 2; return $n; }; exit $f() * 10 + $f();',
        35,
        'a closure reads and writes the package slot instead of capturing a lexical'
    );
};

subtest 'package-qualified globals resolve' => sub {
    native_case(
        'package P; our i64 $total = 3; package main; sub add(i64 $n) :returns(i64) { $P::total = $P::total + $n; return $P::total; } exit add(4);',
        7,
        'a fully qualified name reaches the declaration in package P'
    );
};

subtest 'non-scalar our declarations are rejected explicitly' => sub {
    my $err = dies { Brocken->new->parse('our @a;') };
    like( $err, qr/'our' currently supports scalar variables only/, 'our @a has a targeted diagnostic' );
};

done_testing;
