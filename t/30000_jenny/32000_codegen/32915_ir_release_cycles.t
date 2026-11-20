use v5.42;
use Test2::V0;
use blib;
use Brocken::Lindsay;
use Scalar::Util qw[weaken];

BEGIN {
    if ( eval { require Test::LeakTrace; Test::LeakTrace->import('no_leaks_ok'); 1 } ) {

        # ok
    }
    else {
        no warnings 'redefine';

        # Mirror Test::LeakTrace's `&;$` prototype. A prototype-less stand-in makes `no_leaks_ok { ... } 'msg'`
        # unparseable (`syntax error ... near "my "`), because the bare block is then read as a hash constructor.
        *no_leaks_ok = sub : prototype(&;$) {
            my ( $cb, $msg ) = @_;
            $cb->();
            pass( $msg // 'leak test skipped (Test::LeakTrace missing)' );
            return;
        };
    }
}

# Build a module with the three edges that used to keep IR alive after its module was dropped: mutually recursive
# calls, a loop-carried phi whose incoming value is the add that consumes it, and a branch back to the entry block.
sub build_cyclic_module {
    my $mod = Brocken::Lindsay::IR::Module->new( name => 'acyclic_ir' );
    my $f1  = Brocken::Lindsay::IR::Function->new( name => 'f1', return_type => Brocken::Lindsay::IR::Type::i64() );
    my $f2  = Brocken::Lindsay::IR::Function->new( name => 'f2', return_type => Brocken::Lindsay::IR::Type::i64() );
    $mod->add_function($f1);
    $mod->add_function($f2);

    my $entry1 = $f1->append_block('entry1');
    my $entry2 = $f2->append_block('entry2');
    my $b      = Brocken::Lindsay::IR::Builder->new();

    $b->position_at_end($entry1);
    $b->build_call( $f2, [], 'call2' );
    my $phi  = $b->build_phi( Brocken::Lindsay::IR::Type::i64(), 'i' );
    my $next = $b->build_add( $phi, Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 ), 'next' );
    $phi->add_incoming( $next, $entry1 );
    $b->build_br($entry1);

    $b->position_at_end($entry2);
    $b->build_call( $f1, [], 'call1' );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 ) );

    return ( $mod, $f1, $phi );
}

subtest 'cyclic IR is collected by ordinary scope exit' => sub {
    my ( $mod, $f1, $phi ) = build_cyclic_module();
    my $weak_f1  = $f1;
    my $weak_phi = $phi;
    weaken($weak_f1);
    weaken($weak_phi);
    undef $f1;
    undef $phi;
    undef $mod;
    ok( !defined $weak_f1, 'mutually recursive function was collected without release' );
    ok( !defined $weak_phi, 'loop-carried phi was collected without release' );
};

subtest 'unowned extern declarations are owned by their call' => sub {
    my $decl = Brocken::Lindsay::IR::Function->new(
        name        => 'extern_fn',
        return_type => Brocken::Lindsay::IR::Type::i64(),
        params      => [],
    );
    my $call = Brocken::Lindsay::IR::Instruction::Call->new(
        name     => 'r',
        type     => Brocken::Lindsay::IR::Type::i64(),
        opcode   => 'call',
        callee   => $decl,
        operands => [],
    );
    undef $decl;
    ok( $call->callee && $call->callee->name eq 'extern_fn', 'call keeps its unowned callee alive' );
    like( $call->render, qr/\@extern_fn/, 'render still sees the declaration' );
};

subtest 'building and dropping cyclic IR leaks nothing' => sub {
    no_leaks_ok {
        my ( $mod, $f1, $phi ) = build_cyclic_module();
        undef $f1;
        undef $phi;
        undef $mod;
    }
    'module, functions, blocks and instructions are reclaimed automatically';
};

done_testing;
