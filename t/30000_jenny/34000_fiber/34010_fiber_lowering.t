use v5.42;
use Test2::V0;
use blib;
use Brocken::Katsuro;
use Brocken::Lindsay::IR;
use Brocken::Lindsay::IR::Builder;
use Brocken::Jenny::Pass::Fiber;
use Brocken::Jenny::Lowerer::ARM64;
use Brocken::Jenny::Lowerer::RISCV64;
use Brocken::Jenny::Lowerer::X86_64;
no warnings qw[experimental::class];
use feature qw[class];
my $i32  = Brocken::Lindsay::IR::Type::i32();
my $i64  = Brocken::Lindsay::IR::Type::i64();
my $ptr  = Brocken::Lindsay::IR::Type::ptr();
my $void = Brocken::Lindsay::IR::Type::void();
my $dyn  = Brocken::Lindsay::IR::Type::dynamic();

# 1. needs_lowering detection
{
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $func = Brocken::Lindsay::IR::Function->new( name => 'plain', return_type => $void );
    $b->position_at_end( $func->append_block('entry') );
    $b->build_ret();
    my $pass = Brocken::Jenny::Pass::Fiber->new();
    ok !$pass->needs_lowering($func), 'plain function does not need lowering';
}

# 2. needs_lowering detection for fiber_yield
{
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $func = Brocken::Lindsay::IR::Function->new( name => 'fiber_fn', return_type => $i32 );
    $b->position_at_end( $func->append_block('entry') );
    $b->build_fiber_yield( Brocken::Lindsay::IR::Constant->new( type => $i32, value => 42 ), '%yv' );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i32, value => 0 ) );
    my $pass = Brocken::Jenny::Pass::Fiber->new();
    ok $pass->needs_lowering($func), 'fiber function needs lowering';
}

# 3. pass lower is a no-op (fiber IR instructions stay)
{
    my $b      = Brocken::Lindsay::IR::Builder->new();
    my $worker = Brocken::Lindsay::IR::Function->new( name => 'worker', return_type => $void );
    $b->position_at_end( $worker->append_block('entry') );
    $b->build_ret();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i32 );
    $b->position_at_end( $main->append_block('entry') );
    my $fiber = $b->build_fiber_create( $worker, [], '%f' );
    $b->build_fiber_transfer( $fiber, Brocken::Lindsay::IR::Constant->new( type => $i32, value => 0 ), '%r' );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i32, value => 0 ) );
    my $pass = Brocken::Jenny::Pass::Fiber->new();
    $pass->lower($main);
    my @fiber_ops = ();

    for my $block ( $main->blocks->@* ) {
        for my $inst ( $block->instructions->@* ) {
            push @fiber_ops, $inst
                if $inst->isa('Brocken::Lindsay::IR::Instruction::FiberCreate') || $inst->isa('Brocken::Lindsay::IR::Instruction::FiberTransfer');
        }
    }
    ok scalar(@fiber_ops) >= 2, 'fiber instructions preserved after lower';
}

# 4. lowerer produces MIR ctx_save/ctx_restore/lea_func for fiber ops
{
    my $b      = Brocken::Lindsay::IR::Builder->new();
    my $worker = Brocken::Lindsay::IR::Function->new( name => 'worker', return_type => $void );
    $b->position_at_end( $worker->append_block('entry') );
    $b->build_ret();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i32 );
    $b->position_at_end( $main->append_block('entry') );
    $b->build_fiber_create( $worker, [], '%f' );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i32, value => 0 ) );
    my $lowerer = Brocken::Jenny::Lowerer::X86_64->new( platform => Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu') );
    my $mf      = $lowerer->lower($main);
    my %opcodes;

    for my $mbb ( $mf->blocks->@* ) {
        for my $inst ( $mbb->instructions->@* ) {
            $opcodes{ $inst->opcode }++;
        }
    }
    ok $opcodes{lea_func},  'fiber_create lowered to lea_func';
    ok !$opcodes{ctx_save}, 'fiber_create does not emit ctx_save (initial setup only)';
}

# 5. fiber_transfer lowered produces ctx_save + ctx_restore
{
    my $b      = Brocken::Lindsay::IR::Builder->new();
    my $worker = Brocken::Lindsay::IR::Function->new( name => 'worker', return_type => $void );
    $b->position_at_end( $worker->append_block('entry') );
    $b->build_ret();
    my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i32 );
    $b->position_at_end( $main->append_block('entry') );
    my $fiber = $b->build_fiber_create( $worker, [], '%f' );
    $b->build_fiber_transfer( $fiber, Brocken::Lindsay::IR::Constant->new( type => $i32, value => 42 ), '%r' );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i32, value => 0 ) );
    my $lowerer = Brocken::Jenny::Lowerer::X86_64->new( platform => Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu') );
    my $mf      = $lowerer->lower($main);
    my %opcodes;

    for my $mbb ( $mf->blocks->@* ) {
        for my $inst ( $mbb->instructions->@* ) {
            $opcodes{ $inst->opcode }++;
        }
    }
    ok $opcodes{ctx_swap},                            'fiber_transfer produces ctx_swap';
    ok !$opcodes{ctx_save} && !$opcodes{ctx_restore}, 'fiber_transfer no longer emits ctx_save/ctx_restore';
}

# 5a. every native backend reparents the target to the fiber that resumed it
{
    my @cases = (
        [ x86_64  => 'x86_64-unknown-linux-gnu',  'Brocken::Jenny::Lowerer::X86_64' ],
        [ aarch64 => 'aarch64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::ARM64' ],
        [ riscv64 => 'riscv64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::RISCV64' ]
    );
    for my $case (@cases) {
        my ( $label, $triple, $class ) = @$case;
        my $b      = Brocken::Lindsay::IR::Builder->new();
        my $worker = Brocken::Lindsay::IR::Function->new( name => 'worker', return_type => $void );
        $b->position_at_end( $worker->append_block('entry') );
        $b->build_ret();
        my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i32 );
        $b->position_at_end( $main->append_block('entry') );
        my $fiber = $b->build_fiber_create( $worker, [], '%f' );
        $b->build_fiber_transfer( $fiber, Brocken::Lindsay::IR::Constant->new( type => $i32, value => 42 ), '%r' );
        $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i32, value => 0 ) );
        my $lowerer = $class->new( platform => Brocken::Katsuro::Platform::parse($triple) );
        my $mf      = $lowerer->lower($main);
        my $stores  = 0;

        for my $mbb ( $mf->blocks->@* ) {
            for my $inst ( $mbb->instructions->@* ) {
                $stores++ if $inst->opcode eq 'store' && $inst->comment eq 'FCB.parent = resuming fiber';
            }
        }
        ok $stores, "$label fiber_transfer stores the dynamic resume parent";
    }
}

# 5b. fiber stacks and FCBs are process-owned storage, not carved from the creating frame
{
    my @cases = (
        [ x86_64  => 'x86_64-unknown-linux-gnu',  'Brocken::Jenny::Lowerer::X86_64' ],
        [ aarch64 => 'aarch64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::ARM64' ],
        [ riscv64 => 'riscv64-unknown-linux-gnu', 'Brocken::Jenny::Lowerer::RISCV64' ]
    );
    for my $case (@cases) {
        my ( $label, $triple, $class ) = @$case;
        my $b      = Brocken::Lindsay::IR::Builder->new();
        my $worker = Brocken::Lindsay::IR::Function->new( name => 'worker', return_type => $void );
        $b->position_at_end( $worker->append_block('entry') );
        $b->build_ret();
        my $main = Brocken::Lindsay::IR::Function->new( name => 'main', return_type => $i32 );
        $b->position_at_end( $main->append_block('entry') );
        $b->build_fiber_create( $worker, [], '%f' );
        $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i32, value => 0 ) );
        my $lowerer = $class->new( platform => Brocken::Katsuro::Platform::parse($triple) );
        my $mf      = $lowerer->lower($main);
        my @comments;
        my $mallocs  = 0;
        my $fcb_base = 0;
        my $fcb_off  = 0;

        for my $mbb ( $mf->blocks->@* ) {
            for my $inst ( $mbb->instructions->@* ) {
                push @comments, $inst->comment if defined $inst->comment;
                $mallocs++  if $inst->opcode eq 'call_func' && ( $inst->comment // '' ) =~ /fiber block: malloc\z/;
                $fcb_base++ if $inst->opcode eq 'mov'       && $inst->comment eq 'fiber FCB = block';
                $fcb_off++  if $inst->opcode eq 'add'       && $inst->comment eq 'fiber FCB += stack_sz';
            }
        }
        ok $mallocs,                                                        "$label fiber_create mallocs one stack/FCB block";
        ok $fcb_base,                                                       "$label fiber FCB starts at the owned block";
        ok $fcb_off,                                                        "$label fiber FCB is offset from the owned block";
        ok !grep( { $_ eq 'fiber stack' || $_ eq 'fiber FCB' } @comments ), "$label fiber storage is not alloca'd";
    }
}

# 6. fiber_yield lowered produces ctx_save + ctx_restore
{
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $func = Brocken::Lindsay::IR::Function->new( name => 'yielder', return_type => $i32 );
    $b->position_at_end( $func->append_block('entry') );
    $b->build_fiber_yield( Brocken::Lindsay::IR::Constant->new( type => $i32, value => 99 ), '%yv' );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i32, value => 0 ) );
    my $lowerer = Brocken::Jenny::Lowerer::X86_64->new( platform => Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu') );
    my $mf      = $lowerer->lower($func);
    my %opcodes;

    for my $mbb ( $mf->blocks->@* ) {
        for my $inst ( $mbb->instructions->@* ) {
            $opcodes{ $inst->opcode }++;
        }
    }
    ok $opcodes{ctx_swap},                            'fiber_yield produces ctx_swap';
    ok !$opcodes{ctx_save} && !$opcodes{ctx_restore}, 'fiber_yield no longer emits ctx_save/ctx_restore';
}

# 7. fiber_id lowered to mov 0
{
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $func = Brocken::Lindsay::IR::Function->new( name => 'id_test', return_type => $i64 );
    $b->position_at_end( $func->append_block('entry') );
    $b->build_fiber_id('%tid');
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) );
    my $lowerer = Brocken::Jenny::Lowerer::X86_64->new( platform => Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu') );
    my $mf      = $lowerer->lower($func);
    ok $mf, 'fiber_id lowered successfully';
}

# 8. fiber_pin lowers without error
{
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $func = Brocken::Lindsay::IR::Function->new( name => 'pin_test', return_type => $void );
    $b->position_at_end( $func->append_block('entry') );
    my $dummy = Brocken::Lindsay::IR::Function->new( name => 'target', return_type => $void );
    my $f     = $b->build_fiber_create( $dummy, [], '%f' );
    $b->build_fiber_pin( $f, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 ) );
    $b->build_ret();
    my $lowerer = Brocken::Jenny::Lowerer::X86_64->new( platform => Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu') );
    my $mf      = $lowerer->lower($func);
    ok $mf, 'fiber_pin lowered successfully';
}

# 9. fiber_return stores FCB.done and switches back to the parent
{
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $func = Brocken::Lindsay::IR::Function->new( name => 'returning', return_type => $dyn );
    $b->position_at_end( $func->append_block('entry') );
    $b->build_fiber_return( Brocken::Lindsay::IR::Constant->new( type => $dyn, value => 42 ), '%ret' );
    $b->build_ret( Brocken::Lindsay::IR::Constant->new( type => $dyn, value => 0 ) );
    my $lowerer = Brocken::Jenny::Lowerer::X86_64->new( platform => Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu') );
    my $mf      = $lowerer->lower($func);
    my %opcodes;

    for my $mbb ( $mf->blocks->@* ) {
        for my $inst ( $mbb->instructions->@* ) {
            $opcodes{ $inst->opcode }++;
        }
    }
    ok $opcodes{store_imm}, 'fiber_return stores the done flag';
    ok $opcodes{ctx_swap},  'fiber_return switches back to the parent';
}

# 10. fiber_done loads the flag without switching contexts
{
    my $b    = Brocken::Lindsay::IR::Builder->new();
    my $func = Brocken::Lindsay::IR::Function->new(
        name        => 'done_probe',
        return_type => $i64,
        params      => [ Brocken::Lindsay::IR::Value->new( type => $ptr, name => '%fiber' ) ]
    );
    $b->position_at_end( $func->append_block('entry') );
    my $done = $b->build_fiber_done( $func->params->[0], '%done' );
    $b->build_ret($done);
    my $lowerer = Brocken::Jenny::Lowerer::X86_64->new( platform => Brocken::Katsuro::Platform::parse('x86_64-unknown-linux-gnu') );
    my $mf      = $lowerer->lower($func);
    my %opcodes;

    for my $mbb ( $mf->blocks->@* ) {
        for my $inst ( $mbb->instructions->@* ) {
            $opcodes{ $inst->opcode }++;
        }
    }
    ok $opcodes{load},      'fiber_done loads FCB.done';
    ok !$opcodes{ctx_swap}, 'fiber_done does not switch fibers';
}
done_testing;
