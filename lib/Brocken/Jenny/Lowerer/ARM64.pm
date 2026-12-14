use v5.42;
use feature qw[class];
no warnings qw[portable experimental::class];
class Brocken::Jenny::Lowerer::ARM64 v0.0.1 {
    use Brocken::Jenny::MIR;
    use Brocken::Jenny::StackGuard;
    use Brocken::Jenny::IsolateHeap;
    use Brocken::Jenny::ThreadHeap;
    use Brocken::Jenny::Channel;
    use Brocken::Jenny::Atomic;
    use Brocken::Jenny::Mutex;
    use Brocken::Jenny::Condvar;
    use Brocken::Jenny::RwLock;
    use Brocken::Jenny::Barrier;
    use Brocken::Jenny::Once;
    use Brocken::Jenny::Semaphore;
    use Brocken::Jenny::FCB qw[fcb_layout];
    use Brocken::ICB;
    field $platform : param;
    method _abi() { $platform->abi }

    method lower($ir_func) {
        my $mf  = Brocken::Jenny::MIR::MachineFunction->new( name => $ir_func->name );
        my $fcl = fcb_layout($platform);

        # Seeding ICB.stack_limit writes through %__heap_base. A pure-IR _BROCKEN_ENTRY has no parameters at all;
        # the real entry receives the hidden ICB as its first parameter. The guard builder names that vreg
        # literally too, so a function only qualifies when its first parameter really is `%__heap_base`: the
        # Brocken::Runtime::* helpers take an explicit `%hb` / `%heap_base` and must never be guarded, or the
        # limit load dereferences whatever register regalloc handed an undefined vreg.
        my $has_hidden_icb = $ir_func->params->@* && defined $ir_func->params->[0]->name && $ir_func->params->[0]->name eq '%__heap_base';
        if ($has_hidden_icb) {
            if ( $ir_func->name eq '_BROCKEN_ENTRY' ) {
                $mf->set_stack_limit_init(1);
            }
            else {
                $mf->set_stack_guard(1);
            }
        }
        my @stk_tail;
        my $inst_idx = 0;
        for my $block ( $ir_func->blocks->@* ) {
            my $mbb = Brocken::Jenny::MIR::MachineBasicBlock->new( name => $block->name );
            if ( $ir_func->blocks->[0] != $block ) {
                $mbb->add_instruction(
                    Brocken::Jenny::MIR::MachineInstruction->new(
                        opcode   => 'label',
                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'label', value => $block->name ) ],
                        comment  => 'block: ' . $block->name
                    )
                );
            }
            if ( $ir_func->blocks->[0] == $block && $ir_func->params->@* ) {
                my @gp_regs = $self->_abi->param_registers->@*;
                my @fp_regs = $self->_abi->fp_param_registers->@*;
                my ( $gp_idx, $fp_idx, $stk_idx ) = ( 0, 0, 0 );
                my $last = $#{ $ir_func->params };
                for ( my $i = 0; $i <= $last; $i++ ) {
                    my $param      = $ir_func->params->[$i];
                    my $param_name = defined $param->name ? $param->name : '%p' . $i;
                    my $is_float   = $param->type && $param->type->kind eq 'float';
                    my $is_i128    = !$is_float   && $param->type && $param->type->kind eq 'int' && $param->type->bits == 128;
                    if ($is_i128) {

                        # A 128-bit value takes two consecutive registers, so it
                        # goes to the stack when fewer than two are left.
                        my ( $lo_reg_name, $hi_reg_name ) = $self->_abi->param_pair_registers($gp_idx);
                        if ( !defined $hi_reg_name ) {
                            my $lo_slot = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'mem',
                                value => { base => $platform->stack_reg, disp => $self->_abi->stack_param_offset($stk_idx), raw => 'entry' },
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $hi_slot = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'mem',
                                value => { base => $platform->stack_reg, disp => $self->_abi->stack_param_offset( $stk_idx + 1 ), raw => 'entry' },
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $lo_dst = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $param_name . '_lo',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $hi_dst = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $param_name . '_hi',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'load',
                                    operands => [ $lo_dst, $lo_slot ],
                                    comment  => "param $i lo from sp+" . $lo_slot->value->{disp}
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'load',
                                    operands => [ $hi_dst, $hi_slot ],
                                    comment  => "param $i hi from sp+" . $hi_slot->value->{disp}
                                )
                            );
                            $stk_idx += 2;
                            $gp_idx  += 2;
                            next;
                        }
                        $gp_idx += 2;
                        my $lo_reg = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $lo_reg_name );
                        my $hi_reg = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $hi_reg_name );
                        my $lo_dst = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $param_name . '_lo',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $hi_dst = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $param_name . '_hi',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ $lo_dst, $lo_reg ],
                                comment  => "param $i lo from $lo_reg_name"
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ $hi_dst, $hi_reg ],
                                comment  => "param $i hi from $hi_reg_name"
                            )
                        );
                    }
                    else {
                        my $is_on_stack = ( $is_float ? $fp_idx : $gp_idx ) >= ( $is_float ? @fp_regs : @gp_regs );
                        my $dst         = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $param_name, type => $param->type );
                        if ($is_on_stack) {

                            # An argument the register set could not carry is read from a displacement off the stack
                            # pointer as it was on entry.  The prologue moves that pointer down by the whole frame, so
                            # the displacement is marked raw and the encoder biases it; nothing else knows the frame
                            # size here.  The stack index counts only the arguments that overflowed, which is what the
                            # caller numbers by, and the two register files are sized independently, so an integer
                            # overflow is not charged to the floating-point one.
                            my $off  = $stk_idx++;
                            my $slot = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'mem',
                                value => { base => $platform->stack_reg, disp => $self->_abi->stack_param_offset($off), raw => 'entry' },
                                type  => $param->type
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => $is_float ? 'fload' : 'load',
                                    operands => [ $dst, $slot ],
                                    comment  => "param $i from sp+" . $slot->value->{disp}
                                )
                            );
                            next;
                        }
                        my $reg_name = $is_float ? $fp_regs[ $fp_idx++ ] : $gp_regs[ $gp_idx++ ];
                        my $reg      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $reg_name );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => $is_float ? 'fmov' : 'mov',
                                operands => [ $dst, $reg ],
                                comment  => "param $i from " . $reg_name
                            )
                        );
                    }
                }
            }
            if ( $ir_func->blocks->[0] == $block && $mf->stack_limit_init ) {
                Brocken::Jenny::StackGuard::seed_entry( $mbb, '%__heap_base', $platform );
            }
            elsif ( $ir_func->blocks->[0] == $block && $mf->stack_guard ) {
                @stk_tail = Brocken::Jenny::StackGuard::guard_user_function( $mbb, '%__heap_base', $platform );
            }
            for my $inst ( $block->instructions->@* ) {
                my $before_mir = scalar $mbb->instructions->@*;
                my $opcode     = $inst->opcode;
                if ( $opcode eq 'add' ||
                    $opcode eq 'sub'  ||
                    $opcode eq 'mul'  ||
                    $opcode eq 'div'  ||
                    $opcode eq 'rem'  ||
                    $opcode eq 'udiv' ||
                    $opcode eq 'urem' ||
                    $opcode eq 'and'  ||
                    $opcode eq 'or'   ||
                    $opcode eq 'xor'  ||
                    $opcode eq 'shl'  ||
                    $opcode eq 'lshr' ||
                    $opcode eq 'ashr' ||
                    $opcode eq 'min'  ||
                    $opcode eq 'max' ) {
                    my ( $lhs, $rhs ) = $inst->operands->@*;
                    my $is_float = $lhs->type && $lhs->type->kind eq 'float';
                    my $mop      = $is_float ? "f$opcode" : $opcode;
                    $mop = $opcode if $opcode eq 'shl' || $opcode eq 'lshr' || $opcode eq 'ashr';
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    if ($is_float) {
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'fmov',
                                operands => [ $dst, $self->_materialize( $mbb, $lhs ) ],
                                comment  => 'fload ' . ( $lhs->name || $lhs->value )
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => $mop,
                                operands => [ $dst, $self->_materialize( $mbb, $rhs ) ],
                                comment  => $opcode
                            )
                        );
                    }
                    else {
                        my $is_i128 = $inst->type && $inst->type->kind eq 'int' && $inst->type->bits == 128;
                        if (
                            $is_i128 &&
                            ( $opcode eq 'add' ||
                                $opcode eq 'sub'  ||
                                $opcode eq 'and'  ||
                                $opcode eq 'or'   ||
                                $opcode eq 'xor'  ||
                                $opcode eq 'shl'  ||
                                $opcode eq 'lshr' ||
                                $opcode eq 'ashr' ||
                                $opcode eq 'mul'  ||
                                $opcode eq 'div'  ||
                                $opcode eq 'rem'  ||
                                $opcode eq 'udiv' ||
                                $opcode eq 'urem' ||
                                $opcode eq 'min'  ||
                                $opcode eq 'max' )
                        ) {
                            my $lo_dst = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_lo',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $hi_dst = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_hi',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my ( $lo_lhs, $hi_lhs ) = $self->_split_i128($lhs);
                            my $lo_tmp = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_t',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            if ( $opcode eq 'shl' || $opcode eq 'lshr' || $opcode eq 'ashr' ) {
                                if ( $rhs->isa('Brocken::Lindsay::IR::Constant') ) {
                                    my $amt = $rhs->value;
                                    if ( $amt == 0 ) {
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $lo_dst, $lo_lhs ],
                                                comment  => 'i128 shl lo by 0'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $hi_dst, $hi_lhs ],
                                                comment  => 'i128 shl hi by 0'
                                            )
                                        );
                                    }
                                    elsif ( $opcode eq 'shl' ) {
                                        if ( $amt < 64 ) {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $lo_dst, $lo_lhs ],
                                                    comment  => 'i128 shl lo'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'shl',
                                                    operands => [
                                                        $lo_dst,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => $amt,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 shl lo<<' . $amt
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $lo_tmp, $lo_lhs ],
                                                    comment  => 'i128 shl carry'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'lshr',
                                                    operands => [
                                                        $lo_tmp,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => 64 - $amt,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 shl carry>>' . ( 64 - $amt )
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $hi_dst, $hi_lhs ],
                                                    comment  => 'i128 shl hi'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'shl',
                                                    operands => [
                                                        $hi_dst,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => $amt,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 shl hi<<' . $amt
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'or',
                                                    operands => [ $hi_dst, $lo_tmp ],
                                                    comment  => 'i128 shl hi|=carry'
                                                )
                                            );
                                        }
                                        elsif ( $amt == 64 ) {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $hi_dst, $lo_lhs ],
                                                    comment  => 'i128 shl hi=lo'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'xor',
                                                    operands => [ $lo_dst, $lo_dst ],
                                                    comment  => 'i128 shl lo=0'
                                                )
                                            );
                                        }
                                        elsif ( $amt < 128 ) {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $hi_dst, $lo_lhs ],
                                                    comment  => 'i128 shl hi=lo'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'shl',
                                                    operands => [
                                                        $hi_dst,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => $amt - 64,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 shl hi<<' . ( $amt - 64 )
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'xor',
                                                    operands => [ $lo_dst, $lo_dst ],
                                                    comment  => 'i128 shl lo=0'
                                                )
                                            );
                                        }
                                        else {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'xor',
                                                    operands => [ $lo_dst, $lo_dst ],
                                                    comment  => 'i128 shl lo=0'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'xor',
                                                    operands => [ $hi_dst, $hi_dst ],
                                                    comment  => 'i128 shl hi=0'
                                                )
                                            );
                                        }
                                    }
                                    elsif ( $opcode eq 'lshr' ) {
                                        if ( $amt < 64 ) {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $hi_dst, $hi_lhs ],
                                                    comment  => 'i128 lshr hi'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'lshr',
                                                    operands => [
                                                        $hi_dst,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => $amt,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 lshr hi>>' . $amt
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $lo_tmp, $hi_lhs ],
                                                    comment  => 'i128 lshr carry'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'shl',
                                                    operands => [
                                                        $lo_tmp,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => 64 - $amt,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 lshr carry<<' . ( 64 - $amt )
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $lo_dst, $lo_lhs ],
                                                    comment  => 'i128 lshr lo'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'lshr',
                                                    operands => [
                                                        $lo_dst,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => $amt,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 lshr lo>>' . $amt
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'or',
                                                    operands => [ $lo_dst, $lo_tmp ],
                                                    comment  => 'i128 lshr lo|=carry'
                                                )
                                            );
                                        }
                                        elsif ( $amt == 64 ) {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $lo_dst, $hi_lhs ],
                                                    comment  => 'i128 lshr lo=hi'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'xor',
                                                    operands => [ $hi_dst, $hi_dst ],
                                                    comment  => 'i128 lshr hi=0'
                                                )
                                            );
                                        }
                                        elsif ( $amt < 128 ) {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $lo_dst, $hi_lhs ],
                                                    comment  => 'i128 lshr lo=hi'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'lshr',
                                                    operands => [
                                                        $lo_dst,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => $amt - 64,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 lshr lo>>' . ( $amt - 64 )
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'xor',
                                                    operands => [ $hi_dst, $hi_dst ],
                                                    comment  => 'i128 lshr hi=0'
                                                )
                                            );
                                        }
                                        else {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'xor',
                                                    operands => [ $lo_dst, $lo_dst ],
                                                    comment  => 'i128 lshr lo=0'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'xor',
                                                    operands => [ $hi_dst, $hi_dst ],
                                                    comment  => 'i128 lshr hi=0'
                                                )
                                            );
                                        }
                                    }
                                    else {
                                        if ( $amt < 64 ) {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $hi_dst, $hi_lhs ],
                                                    comment  => 'i128 ashr hi'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'ashr',
                                                    operands => [
                                                        $hi_dst,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => $amt,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 ashr hi>>' . $amt
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $lo_tmp, $hi_lhs ],
                                                    comment  => 'i128 ashr carry'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'shl',
                                                    operands => [
                                                        $lo_tmp,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => 64 - $amt,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 ashr carry<<' . ( 64 - $amt )
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $lo_dst, $lo_lhs ],
                                                    comment  => 'i128 ashr lo'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'lshr',
                                                    operands => [
                                                        $lo_dst,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => $amt,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 ashr lo>>' . $amt
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'or',
                                                    operands => [ $lo_dst, $lo_tmp ],
                                                    comment  => 'i128 ashr lo|=carry'
                                                )
                                            );
                                        }
                                        elsif ( $amt == 64 ) {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $lo_dst, $hi_lhs ],
                                                    comment  => 'i128 ashr lo=hi'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $hi_dst, $hi_lhs ],
                                                    comment  => 'i128 ashr hi sign'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'ashr',
                                                    operands => [
                                                        $hi_dst,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => 63,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 ashr sign extend'
                                                )
                                            );
                                        }
                                        elsif ( $amt < 128 ) {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $lo_dst, $hi_lhs ],
                                                    comment  => 'i128 ashr lo=hi'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'ashr',
                                                    operands => [
                                                        $lo_dst,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => $amt - 64,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 ashr lo>>' . ( $amt - 64 )
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $hi_dst, $hi_lhs ],
                                                    comment  => 'i128 ashr hi sign'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'ashr',
                                                    operands => [
                                                        $hi_dst,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => 63,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 ashr sign extend'
                                                )
                                            );
                                        }
                                        else {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $lo_dst, $hi_lhs ],
                                                    comment  => 'i128 ashr lo sign'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'ashr',
                                                    operands => [
                                                        $lo_dst,
                                                        Brocken::Jenny::MIR::MachineOperand->new(
                                                            kind  => 'imm',
                                                            value => 63,
                                                            type  => Brocken::Lindsay::IR::Type::i64()
                                                        )
                                                    ],
                                                    comment => 'i128 ashr lo>>63'
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $hi_dst, $lo_dst ],
                                                    comment  => 'i128 ashr hi=sign'
                                                )
                                            );
                                        }
                                    }
                                }
                                else {
                                    my $rhs_opnd  = $self->_lower_opnd($rhs);
                                    my $carry_amt = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_ca',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    if ( $opcode eq 'shl' ) {
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mov',
                                                operands => [ $lo_dst, $lo_lhs ],
                                                comment  => 'i128 var-shl lo'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'shl',
                                                operands => [ $lo_dst, $rhs_opnd ],
                                                comment  => 'i128 var-shl lo by count'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mov',
                                                operands => [ $lo_tmp, $lo_lhs ],
                                                comment  => 'i128 var-shl carry tmp'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mov',
                                                operands => [
                                                    $carry_amt,
                                                    Brocken::Jenny::MIR::MachineOperand->new(
                                                        kind  => 'imm',
                                                        value => 64,
                                                        type  => Brocken::Lindsay::IR::Type::i64()
                                                    )
                                                ],
                                                comment => 'i128 var-shl carry amt = 64'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'sub',
                                                operands => [ $carry_amt, $rhs_opnd ],
                                                comment  => 'i128 var-shl carry amt = 64 - count'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'lshr',
                                                operands => [ $lo_tmp, $carry_amt ],
                                                comment  => 'i128 var-shl carry >> (64-count)'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mov',
                                                operands => [ $hi_dst, $hi_lhs ],
                                                comment  => 'i128 var-shl hi'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'shl',
                                                operands => [ $hi_dst, $rhs_opnd ],
                                                comment  => 'i128 var-shl hi by count'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'or',
                                                operands => [ $hi_dst, $lo_tmp ],
                                                comment  => 'i128 var-shl hi |= carry'
                                            )
                                        );
                                    }
                                    else {
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mov',
                                                operands => [ $hi_dst, $hi_lhs ],
                                                comment  => 'i128 var-' . $opcode . ' hi'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => $opcode,
                                                operands => [ $hi_dst, $rhs_opnd ],
                                                comment  => 'i128 var-' . $opcode . ' hi by count'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mov',
                                                operands => [ $lo_tmp, $hi_lhs ],
                                                comment  => 'i128 var-' . $opcode . ' carry tmp'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mov',
                                                operands => [
                                                    $carry_amt,
                                                    Brocken::Jenny::MIR::MachineOperand->new(
                                                        kind  => 'imm',
                                                        value => 64,
                                                        type  => Brocken::Lindsay::IR::Type::i64()
                                                    )
                                                ],
                                                comment => 'i128 var-' . $opcode . ' carry amt = 64'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'sub',
                                                operands => [ $carry_amt, $rhs_opnd ],
                                                comment  => 'i128 var-' . $opcode . ' carry amt = 64 - count'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'shl',
                                                operands => [ $lo_tmp, $carry_amt ],
                                                comment  => 'i128 var-' . $opcode . ' carry << (64-count)'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mov',
                                                operands => [ $lo_dst, $lo_lhs ],
                                                comment  => 'i128 var-' . $opcode . ' lo'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => $opcode,
                                                operands => [ $lo_dst, $rhs_opnd ],
                                                comment  => 'i128 var-' . $opcode . ' lo by count'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'or',
                                                operands => [ $lo_dst, $lo_tmp ],
                                                comment  => 'i128 var-' . $opcode . ' lo |= carry'
                                            )
                                        );
                                    }
                                }
                            }
                            elsif ( $opcode eq 'mul' ) {
                                my ( $lo_rhs, $hi_rhs ) = $self->_split_i128($rhs);
                                my $tmp1 = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_t1',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $tmp2 = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_t2',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $lo_dst, $lo_lhs ],
                                        comment  => 'i128 mul lo'
                                    )
                                );
                                if ( $lo_rhs->kind eq 'imm' ) {
                                    my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_rl',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $r, $lo_rhs ],
                                            comment  => 'i128 mul rhs lo'
                                        )
                                    );
                                    $lo_rhs = $r;
                                }
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mul',
                                        operands => [ $lo_dst, $lo_rhs ],
                                        comment  => 'i128 mul lo = a_lo * b_lo'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $hi_dst, $lo_lhs ],
                                        comment  => 'i128 mul hi'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'umulh',
                                        operands => [ $hi_dst, $lo_rhs ],
                                        comment  => 'i128 mul hi = umulh(a_lo, b_lo)'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $tmp1, $lo_lhs ],
                                        comment  => 'i128 mul tmp1'
                                    )
                                );
                                if ( $hi_rhs->kind eq 'imm' ) {
                                    my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_rh',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $r, $hi_rhs ],
                                            comment  => 'i128 mul rhs hi'
                                        )
                                    );
                                    $hi_rhs = $r;
                                }
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mul',
                                        operands => [ $tmp1, $hi_rhs ],
                                        comment  => 'i128 mul tmp1 = a_lo * b_hi'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'add',
                                        operands => [ $hi_dst, $tmp1 ],
                                        comment  => 'i128 mul hi += tmp1'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $tmp2, $hi_lhs ],
                                        comment  => 'i128 mul tmp2'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mul',
                                        operands => [ $tmp2, $lo_rhs ],
                                        comment  => 'i128 mul tmp2 = a_hi * b_lo'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'add',
                                        operands => [ $hi_dst, $tmp2 ],
                                        comment  => 'i128 mul hi += tmp2'
                                    )
                                );
                            }
                            elsif ( $opcode eq 'add' ) {
                                my $temp = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_t',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $carry = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_c',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my ( $lo_rhs, $hi_rhs ) = $self->_split_i128($rhs);
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $temp, $lo_lhs ],
                                        comment  => 'i128 save lhs_lo for carry'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $lo_dst, $lo_lhs ],
                                        comment  => 'i128 load lo ' . ( $lhs->name || $lhs->value )
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'add',
                                        operands => [ $lo_dst, $lo_rhs ],
                                        comment  => 'i128 add lo'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $carry, $lo_dst ],
                                        comment  => 'i128 carry = lo_result'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'sltu',
                                        operands => [ $carry, $temp ],
                                        comment  => 'i128 carry = (lo_result < lhs_lo)'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $hi_dst, $hi_lhs ],
                                        comment  => 'i128 load hi ' . ( $lhs->name || $lhs->value )
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'add',
                                        operands => [ $hi_dst, $hi_rhs ],
                                        comment  => 'i128 add hi'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'add',
                                        operands => [ $hi_dst, $carry ],
                                        comment  => 'i128 add hi + carry'
                                    )
                                );
                            }
                            elsif ( $opcode eq 'sub' ) {
                                my $temp = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_t',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $borrow = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_b',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my ( $lo_rhs, $hi_rhs ) = $self->_split_i128($rhs);
                                if ( $lo_rhs->kind eq 'imm' ) {
                                    my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_rl',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $r, $lo_rhs ],
                                            comment  => 'i128 sub rhs lo'
                                        )
                                    );
                                    $lo_rhs = $r;
                                }
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $temp, $lo_lhs ],
                                        comment  => 'i128 save lhs_lo for borrow'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $lo_dst, $lo_lhs ],
                                        comment  => 'i128 load lo ' . ( $lhs->name || $lhs->value )
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'sub',
                                        operands => [ $lo_dst, $lo_rhs ],
                                        comment  => 'i128 sub lo'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $borrow, $temp ],
                                        comment  => 'i128 borrow = lhs_lo'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'sltu',
                                        operands => [ $borrow, $lo_rhs ],
                                        comment  => 'i128 borrow = (lhs_lo < rhs_lo)'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $hi_dst, $hi_lhs ],
                                        comment  => 'i128 load hi ' . ( $lhs->name || $lhs->value )
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'sub',
                                        operands => [ $hi_dst, $hi_rhs ],
                                        comment  => 'i128 sub hi'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'sub',
                                        operands => [ $hi_dst, $borrow ],
                                        comment  => 'i128 sub hi - borrow'
                                    )
                                );
                            }
                            elsif ( $opcode eq 'div' || $opcode eq 'rem' || $opcode eq 'udiv' || $opcode eq 'urem' ) {

                                # Both the fast path and the shift-subtract loop below are unsigned -- udiv, cset_cs and
                                # cset_ne do not look at a sign bit -- so the abs prologue and the sign epilogue are the
                                # only signedness here. A u128 operand took both of them and came back with a negative
                                # answer for every dividend above 2^127.
                                my $is_signed = $opcode eq 'div' || $opcode eq 'rem';
                                my ( $lo_lhs, $hi_lhs ) = $self->_split_i128($lhs);
                                my ( $lo_rhs, $hi_rhs ) = $self->_split_i128($rhs);
                                my $fast_path;
                                if ( $lo_rhs->kind eq 'imm' && $hi_rhs->kind eq 'imm' ) {
                                    $fast_path = $hi_rhs->value == 0;
                                    if ( $is_signed && !$fast_path && $hi_rhs->value < 0 ) {
                                        $fast_path = $lo_rhs->value != 0;
                                    }
                                }
                                my ( $lo_dst, $hi_dst ) = $self->_split_i128($inst);
                                my $q_lo = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_q_lo',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $q_hi = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_q_hi',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $r_lo = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_r_lo',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $r_hi = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_r_hi',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $q_lo, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                        comment  => 'i128 div q_lo=0'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $q_hi, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                        comment  => 'i128 div q_hi=0'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $r_lo, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                        comment  => 'i128 div r_lo=0'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $r_hi, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                        comment  => 'i128 div r_hi=0'
                                    )
                                );
                                my $imm = sub ($v) {
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $v, type => Brocken::Lindsay::IR::Type::i64() );
                                };
                                my $sixty3 = $imm->(63);
                                if ( $lo_lhs->kind eq 'imm' ) {
                                    my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_mlo',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $r, $lo_lhs ] ) );
                                    $lo_lhs = $r;
                                }
                                if ( $hi_lhs->kind eq 'imm' ) {
                                    my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_mhi',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $r, $hi_lhs ] ) );
                                    $hi_lhs = $r;
                                }
                                if ( $lo_rhs->kind eq 'imm' ) {
                                    my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_rmlo',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $r, $lo_rhs ] ) );
                                    $lo_rhs = $r;
                                }
                                if ( $hi_rhs->kind eq 'imm' ) {
                                    my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_rmhi',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $r, $hi_rhs ] ) );
                                    $hi_rhs = $r;
                                }
                                my $apply_mask128 = sub ( $name, $lo, $hi, $mask ) {
                                    my $bor = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => "${name}_bor",
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    my $tmp = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => "${name}_tmp",
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $tmp, $lo ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'xor', operands => [ $tmp, $mask ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'cmp',
                                            operands => [ $tmp, $mask ],
                                            comment  => 'mask128 borrow'
                                        )
                                    );
                                    $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_cc', operands => [$bor] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'sub', operands => [ $tmp, $mask ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $lo, $tmp ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $tmp, $hi ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'xor', operands => [ $tmp, $mask ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'sub', operands => [ $tmp, $mask ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'sub', operands => [ $tmp, $bor ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $hi, $tmp ] ) );
                                };
                                my ( $sign_d, $mask_d, $sign_v, $mask_v );
                                if ($is_signed) {
                                    $sign_d = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_sgnd',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $sign_d, $hi_lhs ],
                                            comment  => 'i128 sign d mv'
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'lshr',
                                            operands => [ $sign_d, $sixty3 ],
                                            comment  => 'i128 sign d lshr'
                                        )
                                    );
                                    $mask_d = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_mskd',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $mask_d, $imm->(0) ],
                                            comment  => 'i128 mask d=0'
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'sub',
                                            operands => [ $mask_d, $sign_d ],
                                            comment  => 'i128 mask d=-sign'
                                        )
                                    );
                                    $apply_mask128->( $inst->name . '_ad', $lo_lhs, $hi_lhs, $mask_d );
                                    $sign_v = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_signv',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $sign_v, $hi_rhs ],
                                            comment  => 'i128 sign v mv'
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'lshr',
                                            operands => [ $sign_v, $sixty3 ],
                                            comment  => 'i128 sign v lshr'
                                        )
                                    );
                                    $mask_v = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_mskv',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $mask_v, $imm->(0) ],
                                            comment  => 'i128 mask v=0'
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'sub',
                                            operands => [ $mask_v, $sign_v ],
                                            comment  => 'i128 mask v=-sign'
                                        )
                                    );
                                    $apply_mask128->( $inst->name . '_av', $lo_rhs, $hi_rhs, $mask_v );
                                }

                                # end signed handling
                                if ($fast_path) {

                                    # q_hi = hi_lhs / lo_rhs  (64-bit native udiv)
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $q_hi, $hi_lhs ],
                                            comment  => 'i128 div fast q_hi mv'
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'udiv',
                                            operands => [ $q_hi, $lo_rhs ],
                                            comment  => 'i128 div fast q_hi = hi/lo'
                                        )
                                    );

                                    # r_hi = hi_lhs - q_hi * lo_rhs (remainder)
                                    my $frem = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_fre',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $frem, $q_hi ],
                                            comment  => 'i128 div fast frem mv'
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mul',
                                            operands => [ $frem, $lo_rhs ],
                                            comment  => 'i128 div fast frem mul'
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $r_hi, $hi_lhs ],
                                            comment  => 'i128 div fast r_hi mv'
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'sub',
                                            operands => [ $r_hi, $frem ],
                                            comment  => 'i128 div fast r_hi = hi - q*lo'
                                        )
                                    );

                                    # Initialize remainder: low word = hi % divisor, high word = 0
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $r_lo, $r_hi ],
                                            comment  => 'i128 div fast r_lo = hi % lo'
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $r_hi, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                            comment  => 'i128 div fast r_hi = 0'
                                        )
                                    );

                                    # 64-iteration MIR loop for q_lo and final remainder
                                    my $fcnt = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_fcn',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    my $fone = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_fon',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $fone, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 1 ) ]
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $fcnt, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 64 ) ],
                                            comment  => 'i128 div fast counter=64'
                                        )
                                    );
                                    my $flbl = Brocken::Jenny::MIR::MachineOperand->new( kind => 'label', value => $inst->name . '_flp' );
                                    $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'label', operands => [$flbl] ) );

                                    # cnt--
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'sub',
                                            operands => [ $fcnt, $fone ],
                                            comment  => 'i128 div fast cnt--'
                                        )
                                    );

                                    # bit = (lo_lhs >> cnt) & 1
                                    my $fbit = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_fbt',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $fbit, $lo_lhs ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'lshr', operands => [ $fbit, $fcnt ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'and', operands => [ $fbit, $fone ] ) );

                                    # carry = r_lo >> 63
                                    my $fcarry = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_fcy',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $fcarry, $r_lo ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'lshr',
                                            operands => [ $fcarry, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 63 ) ]
                                        )
                                    );

                                    # r_lo = (r_lo << 1) | bit
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $r_lo, $r_lo ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'shl', operands => [ $r_lo, $fone ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'or', operands => [ $r_lo, $fbit ] ) );

                                    # r_hi = (r_hi << 1) | carry
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $r_hi, $r_hi ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'shl', operands => [ $r_hi, $fone ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'or', operands => [ $r_hi, $fcarry ] ) );

                                    # cond = (r_hi != 0) || (r_lo >= lo_rhs)  [d_hi = 0]
                                    my $flge = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_flg',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $flge, $r_lo ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cmp', operands => [ $flge, $lo_rhs ] ) );
                                    $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_cs', operands => [$flge] ) );
                                    my $fcond = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_fcd',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'cmp',
                                            operands => [ $r_hi, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ]
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_ne', operands => [$fcond] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'or', operands => [ $fcond, $flge ] ) );

                                    # neg_cond = -cond
                                    my $fneg = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_fng',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $fneg, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ]
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'sub', operands => [ $fneg, $fcond ] ) );

                                    # masked_lo = lo_rhs & neg_cond
                                    my $fmdl = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_fml',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $fmdl, $lo_rhs ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'and', operands => [ $fmdl, $fneg ] ) );

                                    # borrow = r_lo < masked_lo
                                    my $fbor = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_fbr',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $fbor, $r_lo ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cmp', operands => [ $fbor, $fmdl ] ) );
                                    $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_cc', operands => [$fbor] ) );

                                    # r_lo -= masked_lo
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $r_lo, $r_lo ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'sub', operands => [ $r_lo, $fmdl ] ) );

                                    # r_hi -= borrow  (masked_hi = 0 since d_hi = 0)
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $r_hi, $r_hi ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'sub', operands => [ $r_hi, $fbor ] ) );

                                    # qbit = (1 << cnt) & neg_cond
                                    my $fqb = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_fqb',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $fqb, $fone ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'shl', operands => [ $fqb, $fcnt ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'and', operands => [ $fqb, $fneg ] ) );

                                    # q_lo |= qbit
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $q_lo, $q_lo ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'or', operands => [ $q_lo, $fqb ] ) );

                                    # Branch back if counter != 0
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'bne',
                                            operands => [ $fcnt, $flbl ],
                                            comment  => 'i128 div fast loop'
                                        )
                                    );
                                }
                                else {
                                    for my $ii ( reverse 0 .. 127 ) {
                                        my $val   = $ii >= 64 ? $hi_lhs  : $lo_lhs;
                                        my $shift = $ii >= 64 ? $ii - 64 : $ii;
                                        my $bit   = Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'virt_reg',
                                            value => $inst->name . "_b$ii",
                                            type  => Brocken::Lindsay::IR::Type::i64()
                                        );
                                        my $carry = Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'virt_reg',
                                            value => $inst->name . "_c$ii",
                                            type  => Brocken::Lindsay::IR::Type::i64()
                                        );
                                        my $t_hi_gt = Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'virt_reg',
                                            value => $inst->name . "_hgt$ii",
                                            type  => Brocken::Lindsay::IR::Type::i64()
                                        );
                                        my $t_hi_eq = Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'virt_reg',
                                            value => $inst->name . "_heq$ii",
                                            type  => Brocken::Lindsay::IR::Type::i64()
                                        );
                                        my $t_lo_ge = Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'virt_reg',
                                            value => $inst->name . "_lge$ii",
                                            type  => Brocken::Lindsay::IR::Type::i64()
                                        );
                                        my $t_cond = Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'virt_reg',
                                            value => $inst->name . "_cond$ii",
                                            type  => Brocken::Lindsay::IR::Type::i64()
                                        );
                                        my $t_neg = Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'virt_reg',
                                            value => $inst->name . "_neg$ii",
                                            type  => Brocken::Lindsay::IR::Type::i64()
                                        );
                                        my $t_mdl = Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'virt_reg',
                                            value => $inst->name . "_mdl$ii",
                                            type  => Brocken::Lindsay::IR::Type::i64()
                                        );
                                        my $t_bor = Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'virt_reg',
                                            value => $inst->name . "_bor$ii",
                                            type  => Brocken::Lindsay::IR::Type::i64()
                                        );
                                        my $t_mdh = Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'virt_reg',
                                            value => $inst->name . "_mdh$ii",
                                            type  => Brocken::Lindsay::IR::Type::i64()
                                        );

                                        # bit = (val >> shift) & 1
                                        my $one = Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'virt_reg',
                                            value => $inst->name . "_one$ii",
                                            type  => Brocken::Lindsay::IR::Type::i64()
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $bit, $val ],
                                                comment  => "i128 div bit$ii val"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $one, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 1 ) ],
                                                comment  => "i128 div bit$ii one"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'lshr',
                                                operands => [
                                                    $bit,
                                                    Brocken::Jenny::MIR::MachineOperand->new(
                                                        kind  => 'imm',
                                                        value => $shift,
                                                        type  => Brocken::Lindsay::IR::Type::i64()
                                                    )
                                                ],
                                                comment => "i128 div bit$ii shr"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'and',
                                                operands => [ $bit, $one ],
                                                comment  => "i128 div bit$ii and"
                                            )
                                        );

                                        # carry = r_lo >> 63
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $carry, $r_lo ],
                                                comment  => "i128 div carry$ii load"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'lshr',
                                                operands => [ $carry, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 63 ) ],
                                                comment  => "i128 div carry$ii shr"
                                            )
                                        );

                                        # r_lo = (r_lo << 1) | bit
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $r_lo, $r_lo ],
                                                comment  => "i128 div r_lo$ii shl"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'shl',
                                                operands => [ $r_lo, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 1 ) ],
                                                comment  => "i128 div r_lo$ii shl"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'or',
                                                operands => [ $r_lo, $bit ],
                                                comment  => "i128 div r_lo$ii or"
                                            )
                                        );

                                        # r_hi = (r_hi << 1) | carry
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $r_hi, $r_hi ],
                                                comment  => "i128 div r_hi$ii shl"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'shl',
                                                operands => [ $r_hi, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 1 ) ],
                                                comment  => "i128 div r_hi$ii shl"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'or',
                                                operands => [ $r_hi, $carry ],
                                                comment  => "i128 div r_hi$ii or"
                                            )
                                        );

                                        # cond_hi_gt = r_hi > d_hi  (unsigned greater than)
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $t_hi_gt, $r_hi ],
                                                comment  => "i128 div hgt$ii load"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'cmp',
                                                operands => [ $t_hi_gt, $hi_rhs ],
                                                comment  => "i128 div hgt$ii cmp"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'cset_hi',
                                                operands => [$t_hi_gt],
                                                comment  => "i128 div hgt$ii cset_hi"
                                            )
                                        );

                                        # cond_hi_eq = r_hi == d_hi
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $t_hi_eq, $r_hi ],
                                                comment  => "i128 div heq$ii load"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'cmp',
                                                operands => [ $t_hi_eq, $hi_rhs ],
                                                comment  => "i128 div heq$ii cmp"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'cset_eq',
                                                operands => [$t_hi_eq],
                                                comment  => "i128 div heq$ii cset_eq"
                                            )
                                        );

                                        # cond_lo_ge = r_lo >= d_lo  (unsigned, carry set)
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $t_lo_ge, $r_lo ],
                                                comment  => "i128 div lge$ii load"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'cmp',
                                                operands => [ $t_lo_ge, $lo_rhs ],
                                                comment  => "i128 div lge$ii cmp"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'cset_cs',
                                                operands => [$t_lo_ge],
                                                comment  => "i128 div lge$ii cset_cs"
                                            )
                                        );

                                        # cond = cond_hi_gt | (cond_hi_eq & cond_lo_ge)
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'and',
                                                operands => [ $t_hi_eq, $t_lo_ge ],
                                                comment  => "i128 div cond$ii and"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'or',
                                                operands => [ $t_hi_gt, $t_hi_eq ],
                                                comment  => "i128 div cond$ii or"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $t_cond, $t_hi_gt ],
                                                comment  => "i128 div cond$ii save"
                                            )
                                        );

                                        # neg_cond = -cond
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $t_neg, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                                comment  => "i128 div neg$ii zero"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'sub',
                                                operands => [ $t_neg, $t_cond ],
                                                comment  => "i128 div neg$ii sub"
                                            )
                                        );

                                        # masked_d_lo = d_lo & neg_cond
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $t_mdl, $lo_rhs ],
                                                comment  => "i128 div mdl$ii load"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'and',
                                                operands => [ $t_mdl, $t_neg ],
                                                comment  => "i128 div mdl$ii and"
                                            )
                                        );

                                        # borrow = r_lo < masked_d_lo  (unsigned less than)
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $t_bor, $r_lo ],
                                                comment  => "i128 div bor$ii load"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'cmp',
                                                operands => [ $t_bor, $t_mdl ],
                                                comment  => "i128 div bor$ii cmp"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'cset_cc',
                                                operands => [$t_bor],
                                                comment  => "i128 div bor$ii cset_cc"
                                            )
                                        );

                                        # r_lo -= masked_d_lo
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $r_lo, $r_lo ],
                                                comment  => "i128 div r_lo$ii sub"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'sub',
                                                operands => [ $r_lo, $t_mdl ],
                                                comment  => "i128 div r_lo$ii sub"
                                            )
                                        );

                                        # masked_d_hi = d_hi & neg_cond
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $t_mdh, $hi_rhs ],
                                                comment  => "i128 div mdh$ii load"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'and',
                                                operands => [ $t_mdh, $t_neg ],
                                                comment  => "i128 div mdh$ii and"
                                            )
                                        );

                                        # r_hi -= masked_d_hi + borrow
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $r_hi, $r_hi ],
                                                comment  => "i128 div r_hi$ii sub"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'sub',
                                                operands => [ $r_hi, $t_mdh ],
                                                comment  => "i128 div r_hi$ii sub mdh"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'sub',
                                                operands => [ $r_hi, $t_bor ],
                                                comment  => "i128 div r_hi$ii sub bor"
                                            )
                                        );

                                        # Q_bit = (1 << (ii % 64)) & neg_cond
                                        my $qbit_val = 1 << ( $ii % 64 );
                                        my $qbit     = Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'virt_reg',
                                            value => $inst->name . "_qb$ii",
                                            type  => Brocken::Lindsay::IR::Type::i64()
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'mv',
                                                operands => [ $qbit, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $qbit_val ) ],
                                                comment  => "i128 div qb$ii val"
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'and',
                                                operands => [ $qbit, $t_neg ],
                                                comment  => "i128 div qb$ii and"
                                            )
                                        );
                                        if ( $ii >= 64 ) {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $q_hi, $q_hi ],
                                                    comment  => "i128 div q_hi$ii or"
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'or',
                                                    operands => [ $q_hi, $qbit ],
                                                    comment  => "i128 div q_hi$ii or"
                                                )
                                            );
                                        }
                                        else {
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'mv',
                                                    operands => [ $q_lo, $q_lo ],
                                                    comment  => "i128 div q_lo$ii or"
                                                )
                                            );
                                            $mbb->add_instruction(
                                                Brocken::Jenny::MIR::MachineInstruction->new(
                                                    opcode   => 'or',
                                                    operands => [ $q_lo, $qbit ],
                                                    comment  => "i128 div q_lo$ii or"
                                                )
                                            );
                                        }
                                    }
                                }
                                my ( $sign_q_tmp, $mask_q, $mask_r );
                                if ($is_signed) {
                                    $sign_q_tmp = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_sqt',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mask_q = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_mskq',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $sign_q_tmp, $sign_d ] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'xor',
                                            operands => [ $sign_q_tmp, $sign_v ],
                                            comment  => 'i128 q sign = d ^ v'
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $mask_q, $imm->(0) ],
                                            comment  => 'i128 mask q=0'
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'sub',
                                            operands => [ $mask_q, $sign_q_tmp ],
                                            comment  => 'i128 mask q=-sign'
                                        )
                                    );
                                    $apply_mask128->( $inst->name . '_aq', $q_lo, $q_hi, $mask_q );
                                    $mask_r = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_mskr',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $mask_r, $imm->(0) ],
                                            comment  => 'i128 mask r=0'
                                        )
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'sub',
                                            operands => [ $mask_r, $sign_d ],
                                            comment  => 'i128 mask r=-sign'
                                        )
                                    );
                                    $apply_mask128->( $inst->name . '_ar', $r_lo, $r_hi, $mask_r );
                                }
                                my $is_div = $opcode eq 'div' || $opcode eq 'udiv';
                                my $out_lo = $is_div ? $q_lo : $r_lo;
                                my $out_hi = $is_div ? $q_hi : $r_hi;
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $lo_dst, $out_lo ],
                                        comment  => 'i128 div store lo'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $hi_dst, $out_hi ],
                                        comment  => 'i128 div store hi'
                                    )
                                );
                            }
                            elsif ( $opcode eq 'min' || $opcode eq 'max' ) {
                                my ( $lo_lhs, $hi_lhs ) = $self->_split_i128($lhs);
                                my ( $lo_rhs, $hi_rhs ) = $self->_split_i128($rhs);
                                my $lo_dst = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_lo',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $hi_dst = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_hi',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $t0 = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_t0',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $t1 = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_t1',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $t2 = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_t2',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $mask = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_mask',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $zero = Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 );
                                my $one  = Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => -1,
                                    type => Brocken::Lindsay::IR::Type::i64() );

                                if ( $hi_rhs->kind eq 'imm' ) {
                                    my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_rh',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $r, $hi_rhs ],
                                            comment  => 'i128 minmax rhs hi'
                                        )
                                    );
                                    $hi_rhs = $r;
                                }
                                if ( $lo_rhs->kind eq 'imm' ) {
                                    my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_rl',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $r, $lo_rhs ],
                                            comment  => 'i128 minmax rhs lo'
                                        )
                                    );
                                    $lo_rhs = $r;
                                }
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $t0, $hi_lhs ],
                                        comment  => 'i128 minmax hi'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'cmp',
                                        operands => [ $t0, $hi_rhs ],
                                        comment  => 'i128 minmax hi cmp'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $t0, $zero ],
                                        comment  => 'i128 minmax zero'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'cset_lt',
                                        operands => [$t0],
                                        comment  => 'i128 minmax hi_lt'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $t1, $zero ],
                                        comment  => 'i128 minmax zero'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'cset_eq',
                                        operands => [$t1],
                                        comment  => 'i128 minmax hi_eq'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $t2, $lo_lhs ],
                                        comment  => 'i128 minmax lo'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'cmp',
                                        operands => [ $t2, $lo_rhs ],
                                        comment  => 'i128 minmax lo cmp'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $t2, $zero ],
                                        comment  => 'i128 minmax zero'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'cset_cc',
                                        operands => [$t2],
                                        comment  => 'i128 minmax lo_lt'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'and',
                                        operands => [ $t1, $t2 ],
                                        comment  => 'i128 minmax hi_eq&lo_lt'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'or',
                                        operands => [ $t0, $t1 ],
                                        comment  => 'i128 minmax cmp'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $mask, $zero ],
                                        comment  => 'i128 minmax mask=0'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'sub',
                                        operands => [ $mask, $t0 ],
                                        comment  => 'i128 minmax mask=-(a<b)'
                                    )
                                );

                                if ( $opcode eq 'max' ) {
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'xor',
                                            operands => [ $mask, $one ],
                                            comment  => 'i128 max invert mask'
                                        )
                                    );
                                }
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $lo_dst, $lo_lhs ],
                                        comment  => 'i128 minmax lo mv'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'xor',
                                        operands => [ $lo_dst, $lo_rhs ],
                                        comment  => 'i128 minmax lo xor'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'and',
                                        operands => [ $lo_dst, $mask ],
                                        comment  => 'i128 minmax lo and'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'xor',
                                        operands => [ $lo_dst, $lo_rhs ],
                                        comment  => 'i128 minmax lo sel'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $hi_dst, $hi_lhs ],
                                        comment  => 'i128 minmax hi mv'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'xor',
                                        operands => [ $hi_dst, $hi_rhs ],
                                        comment  => 'i128 minmax hi xor'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'and',
                                        operands => [ $hi_dst, $mask ],
                                        comment  => 'i128 minmax hi and'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'xor',
                                        operands => [ $hi_dst, $hi_rhs ],
                                        comment  => 'i128 minmax hi sel'
                                    )
                                );
                            }
                            else {
                                my ( $lo_rhs, $hi_rhs ) = $self->_split_i128($rhs);
                                if ( $lo_rhs->kind eq 'imm' ) {
                                    my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_rl',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $r, $lo_rhs ],
                                            comment  => 'i128 rhs lo'
                                        )
                                    );
                                    $lo_rhs = $r;
                                }
                                if ( $hi_rhs->kind eq 'imm' ) {
                                    my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'virt_reg',
                                        value => $inst->name . '_rh',
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mv',
                                            operands => [ $r, $hi_rhs ],
                                            comment  => 'i128 rhs hi'
                                        )
                                    );
                                    $hi_rhs = $r;
                                }
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $lo_dst, $lo_lhs ],
                                        comment  => 'i128 load lo ' . ( $lhs->name || $lhs->value )
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => $opcode,
                                        operands => [ $lo_dst, $lo_rhs ],
                                        comment  => 'i128 ' . $opcode . ' lo'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $hi_dst, $hi_lhs ],
                                        comment  => 'i128 load hi ' . ( $lhs->name || $lhs->value )
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => $opcode,
                                        operands => [ $hi_dst, $hi_rhs ],
                                        comment  => 'i128 ' . $opcode . ' hi'
                                    )
                                );
                            }
                        }
                        elsif ( $opcode eq 'div' || $opcode eq 'udiv' ) {
                            my $div_op   = $opcode eq 'div' ? 'sdiv' : 'udiv';
                            my $rhs_opnd = $self->_lower_opnd($rhs);
                            if ( $rhs_opnd->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '_dv',
                                    type => $inst->type );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $r, $rhs_opnd ],
                                        comment  => 'div rhs'
                                    )
                                );
                                $rhs_opnd = $r;
                            }
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mv',
                                    operands => [ $dst, $self->_lower_opnd($lhs) ],
                                    comment  => 'load ' . ( $lhs->name || $lhs->value )
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => $div_op,
                                    operands => [ $dst, $rhs_opnd ],
                                    comment  => $div_op
                                )
                            );
                        }
                        elsif ( $opcode eq 'rem' || $opcode eq 'urem' ) {
                            my $div_op   = $opcode eq 'rem' ? 'sdiv' : 'udiv';
                            my $rhs_opnd = $self->_lower_opnd($rhs);
                            if ( $rhs_opnd->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '_rm',
                                    type => $inst->type );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $r, $rhs_opnd ],
                                        comment  => 'rem rhs'
                                    )
                                );
                                $rhs_opnd = $r;
                            }
                            my $tmp
                                = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '_rem', type => $inst->type );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mv',
                                    operands => [ $tmp, $self->_lower_opnd($lhs) ],
                                    comment  => 'load ' . ( $lhs->name || $lhs->value ) . ' (rem tmp)'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => $div_op,
                                    operands => [ $tmp, $rhs_opnd ],
                                    comment  => $div_op . ' (rem)'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mul',
                                    operands => [ $tmp, $rhs_opnd ],
                                    comment  => 'mul (rem)'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mv',
                                    operands => [ $dst, $self->_lower_opnd($lhs) ],
                                    comment  => 'load ' . ( $lhs->name || $lhs->value ) . ' (rem)'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'sub', operands => [ $dst, $tmp ], comment => 'sub (rem)' ) );
                        }
                        else {
                            my $lhs_opnd = $self->_lower_opnd_wide( $lhs, $inst->type );
                            my $rhs_opnd = $self->_lower_opnd_wide( $rhs, $inst->type );
                            if ( $rhs_opnd->kind eq 'imm' && $opcode ne 'add' && $opcode ne 'sub' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '_r',
                                    type => $inst->type );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $r, $rhs_opnd ], comment => 'rhs' ) );
                                $rhs_opnd = $r;
                            }
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mv',
                                    operands => [ $dst, $lhs_opnd ],
                                    comment  => 'load ' . ( $lhs->name || $lhs->value )
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => $opcode,
                                    operands => [ $dst, $rhs_opnd ],
                                    comment  => $opcode
                                )
                            );
                        }
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Zext') ) {
                    my ($val) = $inst->operands->@*;
                    my $is_i128 = $inst->type && $inst->type->kind eq 'int' && $inst->type->bits == 128;
                    if ($is_i128) {
                        my $lo_dst = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_lo',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $hi_dst = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_hi',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $tmp = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_tmp',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $src_bits = $val->type ? $val->type->bits : 64;
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => $src_bits >= 64 ? 'mov' : 'movzx',
                                operands => [ $tmp, $self->_materialize_ext_src( $mbb, $val, $inst->name . '_src' ) ],
                                comment  => 'zext to 64'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $lo_dst, $tmp ], comment => 'zext i128 lo' )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'xor',
                                operands => [ $hi_dst, $hi_dst ],
                                comment  => 'zext i128 hi = 0'
                            )
                        );
                    }
                    else {
                        my $dst      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        my $src      = $self->_materialize_ext_src( $mbb, $val, $inst->name . '_src' );
                        my $src_bits = $val->type ? $val->type->bits : 64;

                        # MOVZX is encoded as MOV Wd, Wn for any source of 32 bits or more, which zeroes the upper
                        # 32 bits. A 64-bit source is already the complete value -- `zext u64 %x to i64` is only a
                        # signedness change -- so widening it this way truncated it to its low dword. That turned
                        # `5330121539357228025` into `-1022641152` before a u64-to-f64 conversion. A plain copy is
                        # the no-op the width change calls for, matching the x86_64 backend.
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => $src_bits >= 64 ? 'mov' : 'movzx',
                                operands => [ $dst, $src ],
                                comment  => 'zext ' . ( $val->name || $val->value )
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Sext') ) {
                    my ($val) = $inst->operands->@*;
                    my $is_i128 = $inst->type && $inst->type->kind eq 'int' && $inst->type->bits == 128;
                    if ($is_i128) {
                        my $lo_dst = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_lo',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $hi_dst = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_hi',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $tmp = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_tmp',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        # A 64-bit source is already the complete low word, so widening it to 64 bits is a plain copy.
                        # MOVSX is encoded as SXTW, which sign-extends only the low 32 bits: `i64 2**63-1` widened to
                        # i128 as -1 and the high word then replicated that sign, so large positive i64 values became
                        # all ones. The same guard exists in the x86_64 backend.
                        my $src      = $self->_materialize_ext_src( $mbb, $val, $inst->name . '_src' );
                        my $src_bits = $val->type ? $val->type->bits : 64;
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => $src_bits >= 64 ? 'mov' : 'movsx',
                                operands => [ $tmp, $src ],
                                comment  => 'sext to 64'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $lo_dst, $tmp ], comment => 'sext i128 lo' )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $hi_dst, $tmp ], comment => 'sext i128 hi' )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'ashr',
                                operands => [
                                    $hi_dst,
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 63, type => Brocken::Lindsay::IR::Type::i64() )
                                ],
                                comment => 'sext i128 hi = sign extend'
                            )
                        );
                    }
                    else {
                        my $dst      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        my $src      = $self->_materialize_ext_src( $mbb, $val, $inst->name . '_src' );
                        my $src_bits = $val->type ? $val->type->bits : 64;

                        # MOVSX is encoded as SXTW for any source of 32 bits or more, which sign-extends only the
                        # low word of a 64-bit source. A 64-bit value widening to a 64-bit slot is just a copy --
                        # the same guard the i128 sext path above needs -- so avoid the truncating encoding.
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => $src_bits >= 64 ? 'mov' : 'movsx',
                                operands => [ $dst, $src ],
                                comment  => 'sext ' . ( $val->name || $val->value )
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::SIToFP') ) {
                    my ($val) = $inst->operands->@*;
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    my $src;
                    if ( $val->type && $val->type->bits == 128 && !$val->isa('Brocken::Lindsay::IR::Constant') ) {
                        $src = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $val->name . '_lo',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                    }
                    else {
                        $src = $self->_lower_opnd($val);
                        if ( $src->kind eq 'imm' ) {
                            my $tmp
                                = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '_tmp', type => $val->type );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $tmp, $src ],
                                    comment  => 'sitofp imm into gp'
                                )
                            );
                            $src = $tmp;
                        }
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'scvtf',
                            operands => [ $dst, $src ],
                            comment  => 'sitofp ' . ( $val->name || $val->value )
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FPToSI') ) {
                    my ($val) = $inst->operands->@*;
                    my $src = $self->_materialize( $mbb, $val );
                    if ( $inst->type && $inst->type->bits == 128 ) {
                        my $lo = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_lo',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $hi = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_hi',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'fcvtzs',
                                operands => [ $lo, $src ],
                                comment  => 'i128 fptosi lo'
                            )
                        );
                        if ( $inst->type->is_signed ) {
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $hi, $lo ],
                                    comment  => 'i128 fptosi hi copy'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'ashr',
                                    operands => [ $hi, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 63 ) ],
                                    comment  => 'i128 fptosi hi = sign-ext lo'
                                )
                            );
                        }
                        else {
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $hi, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                    comment  => 'i128 fptosi hi = 0'
                                )
                            );
                        }
                    }
                    else {
                        my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'fcvtzs',
                                operands => [ $dst, $src ],
                                comment  => 'fptosi ' . ( $val->name || $val->value )
                            )
                        );
                    }
                }
                elsif ( $opcode eq 'neg' || $opcode eq 'abs' || $opcode eq 'sqrt' ) {
                    my ($val) = $inst->operands->@*;
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    if ( $inst->type && $inst->type->kind eq 'float' ) {
                        my $src = $self->_materialize( $mbb, $val );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'fmov',
                                operands => [ $dst, $src ],
                                comment  => 'load ' . $opcode . ' operand'
                            )
                        );
                        my $mop = $opcode eq 'neg' ? 'fneg' : ( $opcode eq 'abs' ? 'fabs' : 'fsqrt' );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => $mop, operands => [ $dst, $dst ], comment => $mop ) );
                    }
                    elsif ( $opcode eq 'neg' ) {
                        my $is_i128 = $inst->type && $inst->type->kind eq 'int' && $inst->type->bits == 128;
                        if ($is_i128) {
                            my ( $lo_src, $hi_src ) = $self->_split_i128($val);
                            my $lo_dst = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_lo',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $hi_dst = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_hi',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $borrow = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_b',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $zero
                                = Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => Brocken::Lindsay::IR::Type::i64() );
                            if ( $lo_src->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_rl',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $r, $lo_src ],
                                        comment  => 'i128 neg lo src'
                                    )
                                );
                                $lo_src = $r;
                            }
                            if ( $hi_src->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_rh',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mv',
                                        operands => [ $r, $hi_src ],
                                        comment  => 'i128 neg hi src'
                                    )
                                );
                                $hi_src = $r;
                            }
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mv',
                                    operands => [ $borrow, $zero ],
                                    comment  => 'i128 neg borrow = 0'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'sltu',
                                    operands => [ $borrow, $lo_src ],
                                    comment  => 'i128 neg borrow = (0 < lo_src)'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mv',
                                    operands => [ $lo_dst, $zero ],
                                    comment  => 'i128 neg lo = 0'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'sub',
                                    operands => [ $lo_dst, $lo_src ],
                                    comment  => 'i128 neg lo = 0 - lo_src'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mv',
                                    operands => [ $hi_dst, $zero ],
                                    comment  => 'i128 neg hi = 0'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'sub',
                                    operands => [ $hi_dst, $hi_src ],
                                    comment  => 'i128 neg hi = 0 - hi_src'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'sub',
                                    operands => [ $hi_dst, $borrow ],
                                    comment  => 'i128 neg hi -= borrow'
                                )
                            );
                        }
                        else {
                            my $src = $self->_materialize( $mbb, $val );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                    comment  => 'neg load 0'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'sub',
                                    operands => [ $dst, $src ],
                                    comment  => 'neg (0 - val)'
                                )
                            );
                        }
                    }
                    elsif ( $opcode eq 'abs' ) {
                        my $src = $self->_materialize( $mbb, $val );
                        my $tmp = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_abs_tmp',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ $tmp, $src ],
                                comment  => 'abs copy src to tmp'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'ashr',
                                operands => [ $tmp, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 63 ) ],
                                comment  => 'abs ashr 63'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ $dst, $src ],
                                comment  => 'abs copy src to dst'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'xor', operands => [ $dst, $tmp ], comment => 'abs xor' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'sub', operands => [ $dst, $tmp ], comment => 'abs sub' ) );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Br') ) {
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'jmp',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'label', value => $inst->dest_block->name ) ],
                            comment  => 'br ' . $inst->dest_block->name
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::CondBr') ) {
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'bne',
                            operands => [
                                $self->_lower_opnd( $inst->operands->[0] ),
                                Brocken::Jenny::MIR::MachineOperand->new( kind => 'label', value => $inst->true_block->name )
                            ],
                            comment => 'cond_br: true'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'jmp',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'label', value => $inst->false_block->name ) ],
                            comment  => 'cond_br: false'
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Alloca') ) {
                    my $dst  = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    my $size = int( ( $inst->allocated_type->bits + 7 ) / 8 ) || 1;
                    $size *= ( $inst->count ? $inst->count->value : 1 );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'alloca',
                            operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $size ) ],
                            comment  => "alloca $size bytes"
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Load') ) {
                    my $ptr     = $inst->operands->[0];
                    my $is_i128 = $inst->type && $inst->type->kind eq 'int' && $inst->type->bits == 128;
                    if ($is_i128) {
                        my $lo_dst = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_lo',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $hi_dst = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_hi',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $mem_lo = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'mem',
                            value => { base => $ptr->name, disp => 0 },
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $mem_hi = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'mem',
                            value => { base => $ptr->name, disp => 8 },
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'load',
                                operands => [ $lo_dst, $mem_lo ],
                                comment  => 'i128 load lo'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'load',
                                operands => [ $hi_dst, $mem_hi ],
                                comment  => 'i128 load hi'
                            )
                        );
                    }
                    else {
                        my $mem_type = $self->_find_alloca_stored_type( $ir_func, $ptr->name ) // $inst->type;
                        my $mem      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => $ptr->name, disp => 0 },
                            type => $mem_type );
                        my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        my $lop = ( $inst->type && $inst->type->kind eq 'float' ) ? 'fload' : 'load';
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => $lop, operands => [ $dst, $mem ], comment => $lop ) );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Store') ) {
                    my ( $val, $ptr ) = $inst->operands->@*;
                    my $store_type
                        = ( $inst->type && $inst->type->kind ne 'void' ) ? $inst->type : $self->_find_alloca_stored_type( $ir_func, $ptr->name );
                    my $is_i128 = $val->type && $val->type->kind eq 'int' && $val->type->bits == 128 && ( !$store_type || $store_type->bits >= 128 );
                    if ($is_i128) {
                        my ( $lo, $hi ) = $self->_split_i128($val);
                        my $mem_lo = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'mem',
                            value => { base => $ptr->name, disp => 0 },
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $mem_hi = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'mem',
                            value => { base => $ptr->name, disp => 8 },
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => ( $lo->kind eq 'imm' ? 'store_imm' : 'store' ),
                                operands => [ $mem_lo, $lo ],
                                comment  => 'i128 store lo'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => ( $hi->kind eq 'imm' ? 'store_imm' : 'store' ),
                                operands => [ $mem_hi, $hi ],
                                comment  => 'i128 store hi'
                            )
                        );
                    }
                    else {
                        $store_type //= $val->type;
                        my $mem = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'mem',
                            value => { base => $ptr->name, disp => 0 },
                            type  => $store_type
                        );
                        if ( $val->type && $val->type->kind eq 'float' ) {
                            my $src = $val->isa('Brocken::Lindsay::IR::Constant') ? $self->_materialize( $mbb, $val ) : $self->_lower_opnd($val);
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'fstore', operands => [ $mem, $src ], comment => 'fstore' ) );
                        }
                        else {
                            if ( $val->isa('Brocken::Lindsay::IR::RodataRef') ) {
                                my $tmp = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $val->label . '.rodata',
                                    type  => Brocken::Lindsay::IR::Type::ptr()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'lea_rodata',
                                        operands =>
                                            [ $tmp, Brocken::Jenny::MIR::MachineOperand->new( kind => 'rodata_label', value => $val->label ) ],
                                        comment => 'string addr'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'store',
                                        operands => [ $mem, $tmp ],
                                        comment  => 'store string'
                                    )
                                );
                            }
                            else {
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => ( $val->isa('Brocken::Lindsay::IR::Constant') ? 'store_imm' : 'store' ),
                                        operands => [ $mem, $self->_lower_opnd_wide( $val, $store_type ) ],
                                        comment  => 'store'
                                    )
                                );
                            }
                        }
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Box') ) {
                    my $val       = $inst->operands->[0];
                    my $heap_base = $inst->operands->[1];
                    my $is_wide   = $val->type && $val->type->kind eq 'int' && $val->type->bits == 128;
                    my $size      = $is_wide ? 32 : 16;
                    my $dyn       = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    if ($heap_base) {
                        my @arg_regs = $self->_abi->param_registers->@*;
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $arg_regs[0] ),
                                    $self->_lower_opnd($heap_base)
                                ],
                                comment => 'box: arg 0 heap_base'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $arg_regs[1] ),
                                    Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'imm',
                                        value => $size,
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    )
                                ],
                                comment => 'box: arg 1 size'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'call_func',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => 'Brocken::Runtime::bump_alloc' ) ],
                                comment  => 'box: call bump_alloc'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands =>
                                    [ $dyn, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $self->_abi->return_register ) ],
                                comment => 'box: bump_alloc result'
                            )
                        );
                    }
                    else {
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'alloca',
                                operands => [ $dyn, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $size ) ],
                                comment  => 'box: alloca 16'
                            )
                        );
                    }
                    my $header_val = $self->_type_tag( $val->type ) << 24;
                    $header_val |= 1 << 32 if $is_wide && !$val->type->is_signed;
                    my $header_mem = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'mem',
                        value => { base => $inst->name, disp => 0 },
                        type  => Brocken::Lindsay::IR::Type::i64()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store_imm',
                            operands => [
                                $header_mem,
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'imm',
                                    value => $header_val,
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                )
                            ],
                            comment => 'box: store header'
                        )
                    );
                    if ($is_wide) {
                        my ( $lo, $hi ) = $self->_split_i128($val);
                        my $i64 = Brocken::Lindsay::IR::Type::i64();
                        for my $half ( [ $lo, 8, 'lo' ], [ $hi, 16, 'hi' ] ) {
                            my ( $src, $disp, $label ) = @$half;
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => $src->kind eq 'imm' ? 'store_imm' : 'store',
                                    operands => [
                                        Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'mem',
                                            value => { base => $inst->name, disp => $disp },
                                            type  => $i64
                                        ),
                                        $src
                                    ],
                                    comment => "box: store i128 $label"
                                )
                            );
                        }
                    }
                    else {
                        my $payload_mem = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'mem',
                            value => { base => $inst->name, disp => 8 },
                            type  => $val->type
                        );

                        # A float payload goes out through the FP store. `store_imm` cannot express one, so a float
                        # constant reached the box as its integer value and the float was lost here.
                        my $is_float = $val->type && $val->type->kind eq 'float';
                        my $store_op = $is_float ? 'fstore' : $val->isa('Brocken::Lindsay::IR::Constant') ? 'store_imm' : 'store';

                        # A string literal arrives as a RodataRef, which carries a label but no register name;
                        # `_lower_opnd` would hand the store an unnamed virt_reg and the boxed pointer would be garbage.
                        # `_materialize` emits the `lea_rodata` first. Constants and ordinary values pass unchanged.
                        my $payload_src = $self->_materialize( $mbb, $val );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => $store_op,
                                operands => [ $payload_mem, $payload_src ],
                                comment  => 'box: store payload'
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Unbox') ) {
                    my $dyn = $inst->operands->[0];
                    my $mem
                        = Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => $dyn->name, disp => 8 }, type => $inst->type );
                    my $dst      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    my $is_float = $inst->type && $inst->type->kind eq 'float';
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => $is_float ? 'fload' : 'load',
                            operands => [ $dst, $mem ],
                            comment  => 'unbox: load payload'
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::BuildI128') ) {
                    my ( $lo,     $hi )     = $inst->operands->@*;
                    my ( $lo_dst, $hi_dst ) = $self->_split_i128($inst);
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ $lo_dst, $self->_lower_opnd($lo) ],
                            comment  => 'build_i128 lo'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ $hi_dst, $self->_lower_opnd($hi) ],
                            comment  => 'build_i128 hi'
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::I128Word') ) {
                    my ($wide) = $inst->operands->@*;
                    my ( $lo_src, $hi_src ) = $self->_split_i128($wide);
                    my $src = $inst->word == 0 ? $lo_src : $hi_src;
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'virt_reg',
                        value => $inst->name,
                        type  => Brocken::Lindsay::IR::Type::i64()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ $dst, $src ],
                            comment  => 'i128_word ' . $inst->word
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Incref') || $inst->isa('Brocken::Lindsay::IR::Instruction::Decref') ) {
                    my $val       = $inst->operands->[0];
                    my $op_name   = $inst->opcode;
                    my $has_heap  = $inst->operands->[1]                                                 ? 1         : 0;
                    my $suffix    = $inst->isa('Brocken::Lindsay::IR::Instruction::Incref') && $has_heap ? '_shared' : '';
                    my $func_name = 'Brocken::Runtime::' . $op_name . $suffix;
                    my @arg_regs  = $self->_abi->param_registers->@*;
                    my $reg       = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $arg_regs[0] );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ $reg, $self->_lower_opnd($val) ],
                            comment  => "$op_name arg 0"
                        )
                    );

                    if ($has_heap) {
                        my $reg1 = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $arg_regs[1] );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ $reg1, $self->_lower_opnd( $inst->operands->[1] ) ],
                                comment  => "$op_name arg 1 (heap_base)"
                            )
                        );
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'call_func',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => $func_name ) ],
                            comment  => "call \@$func_name"
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::GetElementPtr') ) {
                    my ( $ptr, @indices ) = $inst->operands->@*;
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );

                    # mv dst, ptr  (copy base pointer to result)
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $ptr->name ) ],
                            comment  => 'gep: mv ptr'
                        )
                    );
                    if ( $inst->base_type->kind eq 'struct' ) {
                        my $field_idx = $indices[1]->value;
                        my $offset    = $inst->base_type->field_offset($field_idx);
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'add',
                                operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $offset ) ],
                                comment  => 'gep: struct field offset ' . $offset
                            )
                        );
                    }
                    elsif ( $indices[0]->isa('Brocken::Lindsay::IR::Constant') ) {
                        my $scale  = $inst->base_type->byte_size;
                        my $offset = $indices[0]->value * $scale;
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'add',
                                operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $offset ) ],
                                comment  => 'gep: add const ' . $offset
                            )
                        );
                    }
                    else {
                        my $scale = $inst->base_type->byte_size;
                        if ( $scale == 1 ) {
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'add',
                                    operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $indices[0]->name ) ],
                                    comment  => 'gep: add index'
                                )
                            );
                        }
                        else {
                            # The index counts elements, not bytes, so it has to be scaled by the element size before
                            # it is added to the base. The add below only takes an unscaled register, so shift the
                            # index into dst first (the base copy above is dead once overwritten) and add the base back.
                            my $shift = 0;
                            my $s     = $scale;
                            while ( $s > 1 ) { $s >>= 1; $shift++; }
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $indices[0]->name ) ],
                                    comment  => 'gep: idx'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'shl',
                                    operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $shift ) ],
                                    comment  => 'gep: scale index by ' . $scale
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'add',
                                    operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $ptr->name ) ],
                                    comment  => 'gep: add scaled index'
                                )
                            );
                        }
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ICmp') ) {
                    my ( $lhs, $rhs ) = $inst->operands->@*;
                    my $pred = $inst->predicate;
                    my %cond = (
                        eq  => 'cset_eq',
                        ne  => 'cset_ne',
                        slt => 'cset_lt',
                        sgt => 'cset_gt',
                        sle => 'cset_le',
                        sge => 'cset_ge',
                        ult => 'cset_cc',
                        ugt => 'cset_hi',
                        ule => 'cset_ls',
                        uge => 'cset_cs'
                    );
                    my %fcond = ( eq => 'cset_eq', ne => 'cset_ne', lt => 'cset_lt', le => 'cset_le', gt => 'cset_gt', ge => 'cset_ge' );
                    my $dst   = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    if ( $lhs->type && $lhs->type->kind eq 'float' ) {
                        my $lhs_op = $self->_materialize( $mbb, $lhs );
                        my $rhs_op = $self->_materialize( $mbb, $rhs );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'fcmp',
                                operands => [ $lhs_op, $rhs_op ],
                                comment  => 'fcmp ' . $pred
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                comment  => 'zero dst'
                            )
                        );
                        my $tmp = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_pf',
                            type  => Brocken::Lindsay::IR::Type::i1()
                        );
                        if ( $pred eq 'ne' ) {
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_vs', operands => [$dst], comment => 'unordered' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_ne', operands => [$tmp], comment => 'ne' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'or',
                                    operands => [ $dst, $tmp ],
                                    comment  => 'unordered OR ne'
                                )
                            );
                        }
                        else {
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_vc', operands => [$dst], comment => 'ordered' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => $fcond{$pred}, operands => [$tmp], comment => $pred ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'and',
                                    operands => [ $dst, $tmp ],
                                    comment  => 'ordered AND condition'
                                )
                            );
                        }
                    }
                    elsif ( $lhs->type && $lhs->type->kind eq 'int' && $lhs->type->bits == 128 ) {
                        my ( $lo_lhs, $hi_lhs ) = $self->_split_i128($lhs);
                        my ( $lo_rhs, $hi_rhs ) = $self->_split_i128($rhs);
                        my $t0 = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_t0',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $t1 = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_t1',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $t2 = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_t2',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        if ( $pred eq 'eq' || $pred eq 'ne' ) {
                            if ( $lo_rhs->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_rl',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mov',
                                        operands => [ $r, $lo_rhs ],
                                        comment  => 'i128 icmp rhs lo'
                                    )
                                );
                                $lo_rhs = $r;
                            }
                            if ( $hi_rhs->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_rh',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mov',
                                        operands => [ $r, $hi_rhs ],
                                        comment  => 'i128 icmp rhs hi'
                                    )
                                );
                                $hi_rhs = $r;
                            }
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $t0, $lo_lhs ],
                                    comment  => 'i128 icmp lo'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'xor',
                                    operands => [ $t0, $lo_rhs ],
                                    comment  => 'i128 icmp lo_diff'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $t1, $hi_lhs ],
                                    comment  => 'i128 icmp hi'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'xor',
                                    operands => [ $t1, $hi_rhs ],
                                    comment  => 'i128 icmp hi_diff'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'or',
                                    operands => [ $t0, $t1 ],
                                    comment  => 'i128 icmp combined'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'cmp',
                                    operands => [ $t0, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                    comment  => 'i128 icmp test'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => ( $pred eq 'eq' ? 'cset_eq' : 'cset_ne' ),
                                    operands => [$dst],
                                    comment  => 'i128 icmp ' . $pred
                                )
                            );
                        }
                        elsif ( $pred eq 'ult' || $pred eq 'slt' ) {
                            my $cset_hi = $pred eq 'ult' ? 'cset_cc' : 'cset_lt';
                            if ( $hi_rhs->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_rh',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mov',
                                        operands => [ $r, $hi_rhs ],
                                        comment  => 'i128 icmp rhs hi'
                                    )
                                );
                                $hi_rhs = $r;
                            }
                            if ( $lo_rhs->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_rl',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mov',
                                        operands => [ $r, $lo_rhs ],
                                        comment  => 'i128 icmp rhs lo'
                                    )
                                );
                                $lo_rhs = $r;
                            }
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $t0, $hi_lhs ],
                                    comment  => 'i128 icmp hi'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'cmp',
                                    operands => [ $t0, $hi_rhs ],
                                    comment  => 'i128 icmp hi_cmp'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => $cset_hi,
                                    operands => [$t0],
                                    comment  => 'i128 icmp hi_' . $pred
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_eq', operands => [$t1], comment => 'i128 icmp hi_eq' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $t2, $lo_lhs ],
                                    comment  => 'i128 icmp lo'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'cmp',
                                    operands => [ $t2, $lo_rhs ],
                                    comment  => 'i128 icmp lo_cmp'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_cc', operands => [$t2], comment => 'i128 icmp lo_lt' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'and',
                                    operands => [ $t1, $t2 ],
                                    comment  => 'i128 icmp hi_eq&lo_lt'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'or',
                                    operands => [ $t0, $t1 ],
                                    comment  => 'i128 icmp result'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $dst, $t0 ],
                                    comment  => 'i128 icmp ' . $pred
                                )
                            );
                        }
                        elsif ( $pred eq 'ugt' || $pred eq 'sgt' ) {
                            my $cset_hi = $pred eq 'ugt' ? 'cset_cc' : 'cset_lt';
                            if ( $hi_lhs->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_lh',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mov',
                                        operands => [ $r, $hi_lhs ],
                                        comment  => 'i128 icmp lhs hi'
                                    )
                                );
                                $hi_lhs = $r;
                            }
                            if ( $lo_lhs->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_ll',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mov',
                                        operands => [ $r, $lo_lhs ],
                                        comment  => 'i128 icmp lhs lo'
                                    )
                                );
                                $lo_lhs = $r;
                            }
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $t0, $hi_rhs ],
                                    comment  => 'i128 icmp hi (swapped)'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'cmp',
                                    operands => [ $t0, $hi_lhs ],
                                    comment  => 'i128 icmp hi_cmp'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => $cset_hi,
                                    operands => [$t0],
                                    comment  => 'i128 icmp hi_' . $pred
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_eq', operands => [$t1], comment => 'i128 icmp hi_eq' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $t2, $lo_rhs ],
                                    comment  => 'i128 icmp lo (swapped)'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'cmp',
                                    operands => [ $t2, $lo_lhs ],
                                    comment  => 'i128 icmp lo_cmp'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_cc', operands => [$t2], comment => 'i128 icmp lo_lt' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'and',
                                    operands => [ $t1, $t2 ],
                                    comment  => 'i128 icmp hi_eq&lo_lt'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'or',
                                    operands => [ $t0, $t1 ],
                                    comment  => 'i128 icmp result'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $dst, $t0 ],
                                    comment  => 'i128 icmp ' . $pred
                                )
                            );
                        }
                        else {
                            my ( $cset_hi, $swap )
                                = $pred eq 'ule' ? ( 'cset_cc', 1 ) :
                                $pred eq 'uge'   ? ( 'cset_cc', 0 ) :
                                $pred eq 'sle'   ? ( 'cset_lt', 1 ) :
                                ( 'cset_lt', 0 );
                            my ( $hi_a, $hi_b, $lo_a, $lo_b )
                                = $swap ? ( $hi_rhs, $hi_lhs, $lo_rhs, $lo_lhs ) : ( $hi_lhs, $hi_rhs, $lo_lhs, $lo_rhs );
                            if ( $hi_b->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_bh',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mov',
                                        operands => [ $r, $hi_b ],
                                        comment  => 'i128 icmp hi rhs'
                                    )
                                );
                                $hi_b = $r;
                            }
                            if ( $lo_b->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_bl',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mov',
                                        operands => [ $r, $lo_b ],
                                        comment  => 'i128 icmp lo rhs'
                                    )
                                );
                                $lo_b = $r;
                            }
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $t0, $hi_a ],
                                    comment  => 'i128 icmp hi'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'cmp',
                                    operands => [ $t0, $hi_b ],
                                    comment  => 'i128 icmp hi_cmp'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => $cset_hi, operands => [$t0], comment => 'i128 icmp hi_lt' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_eq', operands => [$t1], comment => 'i128 icmp hi_eq' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $t2, $lo_a ],
                                    comment  => 'i128 icmp lo'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'cmp',
                                    operands => [ $t2, $lo_b ],
                                    comment  => 'i128 icmp lo_cmp'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'cset_cc', operands => [$t2], comment => 'i128 icmp lo_lt' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'and',
                                    operands => [ $t1, $t2 ],
                                    comment  => 'i128 icmp hi_eq&lo_lt'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'or',
                                    operands => [ $t0, $t1 ],
                                    comment  => 'i128 icmp result'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                    comment  => 'i128 icmp zero dst'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'cmp',
                                    operands => [ $t0, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                    comment  => 'i128 icmp not test'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'cset_eq',
                                    operands => [$dst],
                                    comment  => 'i128 icmp ' . $pred
                                )
                            );
                        }
                    }
                    else {
                        my $cmp_type = $lhs->type // $rhs->type // Brocken::Lindsay::IR::Type::i64();
                        my $cmp_reg
                            = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '_cmp', type => $cmp_type );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ $cmp_reg, $self->_lower_opnd($lhs) ],
                                comment  => 'load lhs'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'cmp',
                                operands => [ $cmp_reg, $self->_lower_opnd($rhs) ],
                                comment  => 'icmp ' . $pred
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => $cond{$pred}, operands => [$dst], comment => $pred ) );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Select') ) {
                    my ( $cond, $true_val, $false_val ) = $inst->operands->@*;
                    my $cond_op = $self->_lower_opnd($cond);

                    # Both arms go through `_materialize` rather than `_lower_opnd`: a string literal arrives as a
                    # RodataRef, which carries a label but no register name, and must be turned into a `lea_rodata`
                    # first; a float constant likewise has to be built in an FP register. `_materialize` passes an
                    # ordinary value straight through, so this changes nothing for a plain vreg or integer constant.
                    my $true_op     = $self->_materialize( $mbb, $true_val );
                    my $false_op    = $self->_materialize( $mbb, $false_val );
                    my $result_type = $inst->type;
                    my $is_i128     = $result_type && $result_type->kind eq 'int' && $result_type->bits == 128;
                    if ($is_i128) {
                        my ( $true_lo,  $true_hi )  = $self->_split_i128($true_val);
                        my ( $false_lo, $false_hi ) = $self->_split_i128($false_val);
                        my $dst_lo = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_lo',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $dst_hi = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_hi',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        my $else_lbl = Brocken::Jenny::MIR::MachineOperand->new( kind => 'label', value => $inst->name . '_sel_else' );
                        my $end_lbl  = Brocken::Jenny::MIR::MachineOperand->new( kind => 'label', value => $inst->name . '_sel_end' );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'beq',
                                operands => [ $cond_op, $else_lbl ],
                                comment  => 'select i128'
                            )
                        );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mov',   operands => [ $dst_lo, $true_lo ] ) );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mov',   operands => [ $dst_hi, $true_hi ] ) );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'jmp',   operands => [$end_lbl] ) );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'label', operands => [$else_lbl] ) );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mov', operands => [ $dst_lo, $false_lo ] ) );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mov', operands => [ $dst_hi, $false_hi ] ) );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'label', operands => [$end_lbl] ) );
                    }
                    else {
                        my $is_float = $result_type && $result_type->kind eq 'float';
                        my $dst      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $result_type );
                        my $else_lbl = Brocken::Jenny::MIR::MachineOperand->new( kind => 'label',    value => $inst->name . '_sel_else' );
                        my $end_lbl  = Brocken::Jenny::MIR::MachineOperand->new( kind => 'label',    value => $inst->name . '_sel_end' );
                        my $move_op  = $is_float ? 'fmov' : 'mov';
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'beq', operands => [ $cond_op, $else_lbl ], comment => 'select' )
                        );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => $move_op, operands => [ $dst, $true_op ] ) );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'jmp',    operands => [$end_lbl] ) );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'label',  operands => [$else_lbl] ) );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => $move_op, operands => [ $dst, $false_op ] ) );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'label',  operands => [$end_lbl] ) );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Call') || $inst->isa('Brocken::Lindsay::IR::Instruction::CallIndirect') ) {
                    my $callee  = $inst->callee;
                    my @args    = $inst->operands->@*;
                    my $abi     = $self->_abi;
                    my @gp_regs = $abi->param_registers->@*;
                    my @fp_regs = $abi->fp_param_registers->@*;

                    # An argument that no longer fits in its register file is stored at a raw displacement off the stack
                    # pointer.  The area is reserved in the frame rather than pushed at the call, so sp stays 16-byte
                    # aligned across the call and the allocator's spill slots keep the displacements they were given.
                    my $slot = sub ( $disp, $type ) {
                        return Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'mem',
                            value => { base => $platform->stack_reg, disp => $disp, raw => 'stack' },
                            ( defined $type ? ( type => $type ) : () )
                        );
                    };

                    # Where each argument goes is decided before anything is
                    # emitted: the stack index counts only the arguments that overflowed, and the two register files are
                    # sized independently, so an integer overflow is not charged to the floating-point one.
                    my @where;
                    my ( $gp_idx, $fp_idx, $stk_idx ) = ( 0, 0, 0 );
                    my $is_darwin_var = $platform->is_macos && $callee->can('variadic') && $callee->variadic;

                    # Windows' ARM64 ABI diverges sharply from AAPCS64 for a variadic callee: SIMD and
                    # floating-point registers are not used at all, and every argument -- the named ones as
                    # well as the variable ones -- is allocated as if to a stack whose first 64 bytes are
                    # loaded into x0-x7.  A double therefore has to travel as its raw bit pattern in a general
                    # register, or `sprintf`'s `va_arg` (which reads the integer home area) sees whatever
                    # happened to be in that register instead of the value.
                    my $is_win_var = $platform->is_windows && $callee->can('variadic') && $callee->variadic;

                    # An indirect call's `callee` is the IR value holding the code pointer (a `Load`), not a
                    # `Function`, so it has no `params`; the fixed-argument count only feeds the variadic paths above,
                    # which an indirect call does not take.
                    my $num_fixed = $callee->can('params') ? scalar( $callee->params->@* ) : 0;
                    for my $i ( 0 .. $#args ) {
                        my $arg_type = $args[$i]->type;
                        my $is_float = $arg_type  && $arg_type->kind eq 'float';
                        my $is_i128  = !$is_float && $arg_type && $arg_type->kind eq 'int' && $arg_type->bits == 128;
                        if ( $is_darwin_var && $i >= $num_fixed ) {
                            if ($is_i128) {
                                $where[$i] = [ 'stack', $stk_idx, $stk_idx + 1 ];
                                $stk_idx += 2;
                            }
                            else {
                                $where[$i] = [ 'stack', $stk_idx++ ];
                            }
                            next;
                        }
                        if ($is_i128) {

                            # A 128-bit value takes a consecutive register pair, so it goes to the stack whole when only
                            # one is left rather than straddling the two.
                            my ( $lo_reg_name, $hi_reg_name ) = $self->_abi->param_pair_registers($gp_idx);
                            if ( defined $hi_reg_name ) {
                                $where[$i] = [ 'reg', $lo_reg_name, $hi_reg_name ];
                                $gp_idx += 2;
                            }
                            else {
                                $where[$i] = [ 'stack', $stk_idx, $stk_idx + 1 ];
                                $stk_idx += 2;
                            }
                        }
                        elsif ( $is_float && !$is_win_var ) {
                            $where[$i] = $fp_idx < @fp_regs ? [ 'reg', $fp_regs[ $fp_idx++ ] ] : [ 'stack', $stk_idx++ ];
                        }
                        else {
                            $where[$i] = $gp_idx < @gp_regs ? [ 'reg', $gp_regs[ $gp_idx++ ] ] : [ 'stack', $stk_idx++ ];
                        }
                    }

                    # Forward order, unlike x86-64, which emits in reverse so arg0 lands last.  A float literal is
                    # placed straight in the register its argument goes to (see _place_float_constant), so the order no
                    # longer decides
                    # which registers are still free when one is materialized: a scratch the allocator picked itself
                    # could land on the register an earlier argument had just been given.
                    for my $i ( 0 .. $#args ) {
                        my $arg_type = $args[$i]->type;
                        my $is_float = $arg_type  && $arg_type->kind eq 'float';
                        my $is_i128  = !$is_float && $arg_type && $arg_type->kind eq 'int' && $arg_type->bits == 128;
                        my $w        = $where[$i];
                        if ( $w->[0] eq 'stack' ) {
                            my $off = $abi->caller_stack_param_offset( $w->[1] );
                            if ($is_i128) {
                                my ( $lo, $hi ) = $self->_split_i128( $args[$i] );
                                my $hi_off = $abi->caller_stack_param_offset( $w->[2] );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'store',
                                        operands => [ $slot->( $off, $arg_type ), $lo ],
                                        comment  => "arg $i lo to stack+$off"
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'store',
                                        operands => [ $slot->( $hi_off, $arg_type ), $hi ],
                                        comment  => "arg $i hi to stack+$hi_off"
                                    )
                                );
                            }
                            elsif ( $is_float && $args[$i]->isa('Brocken::Lindsay::IR::Constant') ) {

                                # A stack slot holds the same bits an FP register would, so the pattern goes straight
                                # out of the general register it is built in and no FP scratch is needed.  Every target
                                # this backend emits for is little-endian, which is what puts the pattern in the slot
                                # the way a float load reads it back.
                                $self->_place_float_bits( $mbb, $args[$i], $slot->( $off, undef ) );
                            }
                            else {
                                my $val = $is_float ? $self->_materialize( $mbb, $args[$i] ) : $self->_lower_opnd( $args[$i] );

                                # The store encoder only understands a register
                                # source, so an integer literal is given one
                                # first.
                                if ( !$is_float && $val->kind eq 'imm' ) {
                                    my $scratch
                                        = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%arg_' . $i, type => $arg_type );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'mov',
                                            operands => [ $scratch, $val ],
                                            comment  => "arg $i literal"
                                        )
                                    );
                                    $val = $scratch;
                                }
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => $is_float ? 'fstore' : 'store',
                                        operands => [ $slot->( $off, $arg_type ), $val ],
                                        comment  => "arg $i to stack+$off"
                                    )
                                );
                            }
                        }
                        elsif ($is_i128) {
                            my $lo_reg_name = $w->[1];
                            my $hi_reg_name = $w->[2];
                            my $lo_reg      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $lo_reg_name );
                            my $hi_reg      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $hi_reg_name );
                            my ( $lo, $hi ) = $self->_split_i128( $args[$i] );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $lo_reg, $lo ],
                                    comment  => "arg $i lo to $lo_reg_name"
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $hi_reg, $hi ],
                                    comment  => "arg $i hi to $hi_reg_name"
                                )
                            );
                        }
                        else {
                            my $reg_name = $w->[1];
                            my $reg      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $reg_name );
                            if ( $args[$i]->isa('Brocken::Lindsay::IR::RodataRef') ) {
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'lea_rodata',
                                        operands =>
                                            [ $reg, Brocken::Jenny::MIR::MachineOperand->new( kind => 'rodata_label', value => $args[$i]->label ) ],
                                        comment => "arg $i (string) to $reg_name"
                                    )
                                );
                            }
                            elsif ( $is_win_var && $is_float ) {
                                $self->_place_variadic_float_gp( $mbb, $args[$i], $reg_name, $i );
                            }
                            elsif ( $is_float && $args[$i]->isa('Brocken::Lindsay::IR::Constant') ) {

                                # A literal is placed in the register the argument goes to rather than in a
                                # floating-point scratch a `fmov` then copies across.  The scratch was a virtual
                                # register, so the allocator chose it from the same pool as everything else and it could
                                # land on the register an earlier argument had already been given.
                                $self->_place_float_constant( $mbb, $args[$i], $reg );
                            }
                            else {
                                my $val = $is_float ? $self->_materialize( $mbb, $args[$i] ) : $self->_lower_opnd( $args[$i] );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => $is_float ? 'fmov' : 'mov',
                                        operands => [ $reg, $val ],
                                        comment  => "arg $i to $reg_name"
                                    )
                                );
                            }
                        }
                    }
                    if ( $inst->isa('Brocken::Lindsay::IR::Instruction::Call') ) {
                        my @call_ops = ( Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => $callee->name ) );
                        if ( $platform->is_macos && !$is_darwin_var && $callee->params && scalar( $callee->params->@* ) > 0 ) {
                            my $num_named   = scalar $callee->params->@*;
                            my $num_unnamed = scalar @args - $num_named;
                            $num_unnamed = 0 if $num_unnamed < 0;
                            if ( $num_unnamed > 0 ) {
                                push @call_ops, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $num_named );
                                push @call_ops, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $num_unnamed );
                            }
                        }
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode      => 'call_func',
                                operands    => \@call_ops,
                                comment     => "call @" . $callee->name,
                                ffi_library => ( $callee->is_foreign ? $callee->foreign_library : undef )
                            )
                        );
                    }
                    else {
                        # An indirect call: `$callee` is the IR value holding the closure's code pointer. The argument
                        # registers were set above; the pointer lands in a register of its own, which the allocator
                        # never assigns to a parameter register because those are excluded once an argument-setup move
                        # writes them. The result operand names a destination so the allocator knows the call defines
                        # it; the value arrives in the return register and the retval block below moves it into place.
                        state $closure_ret = 0;
                        my $fn_op  = $self->_lower_opnd($callee);
                        my $result = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name // ( '%closure_ret_' . $closure_ret++ ),
                            type  => $inst->type
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'call_indirect',
                                operands => [ $result, $fn_op ],
                                comment  => 'call closure (indirect)'
                            )
                        );
                    }
                    if ( defined $inst->name ) {
                        my $dst     = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        my $is_i128 = $inst->type && $inst->type->kind eq 'int' && $inst->type->bits == 128;
                        if ( $inst->type->kind eq 'float' ) {
                            my $fp_ret = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $abi->fp_return_register );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'fmov',
                                    operands => [ $dst, $fp_ret ],
                                    comment  => "retval from " . $abi->fp_return_register
                                )
                            );
                        }
                        elsif ($is_i128) {
                            my ( $lo_reg_name, $hi_reg_name ) = $abi->return_pair_registers;
                            my $lo_reg = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $lo_reg_name );
                            my $hi_reg = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $hi_reg_name );
                            my ( $lo, $hi ) = $self->_split_i128($inst);
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $lo, $lo_reg ],
                                    comment  => "retval i128 lo from $lo_reg_name"
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $hi, $hi_reg ],
                                    comment  => "retval i128 hi from $hi_reg_name"
                                )
                            );
                        }
                        else {
                            my $ret_reg = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $abi->return_register );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'mov',
                                    operands => [ $dst, $ret_reg ],
                                    comment  => "retval from " . $abi->return_register
                                )
                            );
                        }
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Ret') ) {
                    if ( $inst->type->kind ne 'void' ) {
                        my $val = $inst->operands->[0];
                        my $abi = $self->_abi;
                        if ( $inst->type->kind eq 'float' ) {
                            my $fp_ret = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $abi->fp_return_register );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'fmov',
                                    operands => [ $fp_ret, $self->_materialize( $mbb, $val ) ],
                                    comment  => '=> ' . $abi->fp_return_register
                                )
                            );
                        }
                        else {
                            my $is_i128 = $val->type && $val->type->kind eq 'int' && $val->type->bits == 128;
                            if ($is_i128) {
                                my ( $lo_reg_name, $hi_reg_name ) = $abi->return_pair_registers;
                                my $lo_reg = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $lo_reg_name );
                                my $hi_reg = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $hi_reg_name );
                                my ( $lo, $hi ) = $self->_split_i128($val);
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mov',
                                        operands => [ $lo_reg, $lo ],
                                        comment  => '=> ' . $lo_reg_name . ' (i128 lo)'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mov',
                                        operands => [ $hi_reg, $hi ],
                                        comment  => '=> ' . $hi_reg_name . ' (i128 hi)'
                                    )
                                );
                            }
                            else {
                                my $ret_reg = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $abi->return_register );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'mov',
                                        operands => [ $ret_reg, $self->_materialize( $mbb, $val ) ],
                                        comment  => '=> ' . $abi->return_register
                                    )
                                );
                            }
                        }
                    }
                    $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'ret', operands => [], comment => '' ) );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FiberCreate') ) {
                    my $callee   = $inst->callee;
                    my $stack_sz = 64 * 1024;
                    my $stack    = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'virt_reg',
                        value => $inst->name . '.stk',
                        type  => Brocken::Lindsay::IR::Type::ptr()
                    );

                    # The stack and FCB are one process-owned allocation. A nested create runs on another fiber's
                    # stack, so carving either object out of that fixed 64 KiB frame would overwrite live parent state.
                    # The managed fiber record owns this block and releases it from its destructor: free() on a malloc'd
                    # block, munmap() on an OpenBSD MAP_STACK mapping.
                    Brocken::Jenny::ThreadHeap::alloc_stack( $mbb, $platform, $stack, $stack_sz + $fcl->{size}, $inst->name . ' fiber block' );
                    my $fptr = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'virt_reg',
                        value => $inst->name . '.fptr',
                        type  => Brocken::Lindsay::IR::Type::ptr()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'lea_func',
                            operands => [ $fptr, Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => $callee->name ) ],
                            comment  => 'load fiber entry addr'
                        )
                    );
                    my $fcb = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'virt_reg',
                        value => $inst->name . '.fcb',
                        type  => Brocken::Lindsay::IR::Type::ptr()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mov', operands => [ $fcb, $stack ], comment => 'fiber FCB = block' )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'add',
                            operands => [
                                $fcb,
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'imm',
                                    value => $stack_sz,
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                )
                            ],
                            comment => 'fiber FCB += stack_sz'
                        )
                    );
                    Brocken::Jenny::ThreadHeap::zero( $mbb, $fcb, $fcl->{size}, $inst->name . '.fcb' );
                    my $saved_sp = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'virt_reg',
                        value => $inst->name . '.sp',
                        type  => Brocken::Lindsay::IR::Type::i64()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ $saved_sp, $stack ],
                            comment  => 'saved_sp = stack'
                        )
                    );
                    my $tmp = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'virt_reg',
                        value => $inst->name . '.tmp',
                        type  => Brocken::Lindsay::IR::Type::i64()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [
                                $tmp,
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'imm',
                                    value => $stack_sz,
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                )
                            ],
                            comment => 'tmp = stack_sz'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'add',
                            operands => [ $saved_sp, $tmp ],
                            comment  => 'saved_sp += stack_sz'
                        )
                    );
                    my $fcb_sp_field = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'mem',
                        value => { base => $inst->name . '.fcb', disp => $fcl->{saved_sp} },
                        type  => Brocken::Lindsay::IR::Type::i64()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [ $fcb_sp_field, $saved_sp ],
                            comment  => 'FCB.saved_sp'
                        )
                    );

                    # Zero out the link register so entry fn crashes cleanly instead of infinite loop
                    my $fcb_lr_field = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'mem',
                        value => { base => $inst->name . '.fcb', disp => $fcl->{regs}{x30} },
                        type  => Brocken::Lindsay::IR::Type::i64()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store_imm',
                            operands => [
                                $fcb_lr_field,
                                Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => Brocken::Lindsay::IR::Type::i64() )
                            ],
                            comment => 'FCB.x30 = 0 (crash on ret)'
                        )
                    );

                    # Store entry function address in FCB.resume_pc
                    my $fcb_resume_field = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'mem',
                        value => { base => $inst->name . '.fcb', disp => $fcl->{resume_pc} },
                        type  => Brocken::Lindsay::IR::Type::i64()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [ $fcb_resume_field, $fptr ],
                            comment  => 'FCB.resume_pc = entry addr'
                        )
                    );
                    my $fcb_self_field = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'mem',
                        value => { base => $inst->name . '.fcb', disp => $fcl->{self} },
                        type  => Brocken::Lindsay::IR::Type::i64()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [ $fcb_self_field, $fcb ],
                            comment  => 'FCB.self = FCB addr'
                        )
                    );
                    my $fcb_parent_field = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'mem',
                        value => { base => $inst->name . '.fcb', disp => $fcl->{parent} },
                        type  => Brocken::Lindsay::IR::Type::i64()
                    );
                    my $fiber_reg = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x28' );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [ $fcb_parent_field, $fiber_reg ],
                            comment  => 'FCB.parent = current fiber'
                        )
                    );

                    # Copy the thread ICB pointer from the current fiber's FCB.os_thread to the new FCB.os_thread. The slot
                    # holds the per-thread os_thread/ICB pointer -- x28 itself is the FCB address, not the ICB, so storing
                    # x28 would leave the child fiber's ctx_swap limit exchange reading a stale base.
                    my $arm_thread_icb = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'virt_reg',
                        value => $inst->name . '.os',
                        type  => Brocken::Lindsay::IR::Type::ptr()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'load',
                            operands => [
                                $arm_thread_icb,
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => 'x28', disp => $fcl->{os_thread} },
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                )
                            ],
                            comment => 'load thread ICB from current fiber'
                        )
                    );
                    my $fcb_os_thread = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'mem',
                        value => { base => $inst->name . '.fcb', disp => $fcl->{os_thread} },
                        type  => Brocken::Lindsay::IR::Type::i64()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [ $fcb_os_thread, $arm_thread_icb ],
                            comment  => 'FCB.os_thread = thread ICB'
                        )
                    );

                    # Seed the fiber's own stack limit: 16 KiB above the bottom of the 64 KiB stack so the guard fires
                    # before the creating frame's reserved scratch runs out.
                    my $arm_fiber_limit = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'virt_reg',
                        value => $inst->name . '.stklim',
                        type  => Brocken::Lindsay::IR::Type::ptr()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ $arm_fiber_limit, $stack ],
                            comment  => 'fiber stack limit = stack base'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'add',
                            operands => [
                                $arm_fiber_limit,
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'imm',
                                    value => $stack_sz / 4,
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                )
                            ],
                            comment => 'fiber stack limit += stack_sz/4 (16 KiB cushion)'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $inst->name . '.fcb', disp => $fcl->{stack_limit} },
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                ),
                                $arm_fiber_limit
                            ],
                            comment => 'FCB.stack_limit = stack + 16 KiB'
                        )
                    );

                    # Seed the fiber's transfer slot. FiberTransfer overwrites it before every switch into this fiber,
                    # so this only keeps a never-switched-to fiber's slot from reading uninitialised frame memory.
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store_imm',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $inst->name . '.fcb', disp => $fcl->{transfer_value} },
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                ),
                                Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => Brocken::Lindsay::IR::Type::i64() )
                            ],
                            comment => 'FCB.transfer_value = 0'
                        )
                    );
                    my @entry_args = $inst->operands->@*;
                    my $zero       = Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => Brocken::Lindsay::IR::Type::i64() );
                    for my $i ( 0 .. 1 ) {
                        my $field = $i == 0         ? 'entry_want'                          : 'entry_env';
                        my $src   = $entry_args[$i] ? $self->_lower_opnd( $entry_args[$i] ) : $zero;
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => ( $src->kind eq 'imm' ? 'store_imm' : 'store' ),
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'mem',
                                        value => { base => $inst->name . '.fcb', disp => $fcl->{$field} },
                                        type  => Brocken::Lindsay::IR::Type::i64()
                                    ),
                                    $src
                                ],
                                comment => "FCB.$field"
                            )
                        );
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store_imm',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $inst->name . '.fcb', disp => $fcl->{done} },
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                ),
                                $zero
                            ],
                            comment => 'FCB.done = 0'
                        )
                    );
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ $dst, $fcb ],
                            comment  => 'fiber_create result = FCB'
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FiberTransfer') ) {
                    my ( $fiber, $val ) = $inst->operands->@*;
                    my $fiber_reg = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x28' );
                    my $i64       = Brocken::Lindsay::IR::Type::i64();
                    my $target    = $self->_lower_opnd($fiber);

                    # Hand the transfer value to the target through its own FCB instead of through x0. x0 is also the
                    # first argument register on AArch64 and swap_stack_limit needs it for the ICB that a fresh fiber
                    # reads as its hidden %__heap_base, so the two cannot share the register. The resumed side reads the
                    # value back from its own FCB once ctx_swap has restored x28 to point at it.
                    my $lowered_val = $self->_lower_opnd($val);
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => ( $lowered_val->kind eq 'imm' ? 'store_imm' : 'store' ),
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $target->value, disp => $fcl->{transfer_value} },
                                    type  => $i64
                                ),
                                $lowered_val
                            ],
                            comment => 'transfer value -> target FCB'
                        )
                    );

                    # The resume parent is dynamic: a target created by another fiber may be awaited by a third fiber.
                    # Reparent before ctx_swap so yield/return lands back on the fiber that actually resumed it.
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $target->value, disp => $fcl->{parent} },
                                    type  => $i64
                                ),
                                $fiber_reg
                            ],
                            comment => 'FCB.parent = resuming fiber'
                        )
                    );

                    # Keep the shared ICB's stack_limit pointing at the fiber that is about to run.
                    Brocken::Jenny::StackGuard::swap_stack_limit( $mbb, $platform, $inst->name // 'xfer', 'x28', $target );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'ctx_swap',
                            operands => [ $fiber_reg, $target ],
                            comment  => 'swap to target FCB'
                        )
                    );
                    if ( defined $inst->name ) {
                        my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'load',
                                operands => [
                                    $dst,
                                    Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'mem',
                                        value => { base => 'x28', disp => $fcl->{transfer_value} },
                                        type  => $i64
                                    )
                                ],
                                comment => 'transfer result from own FCB'
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FiberYield') ) {
                    my ($val)      = $inst->operands->@*;
                    my $fiber_reg  = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x28' );
                    my $ptr        = Brocken::Lindsay::IR::Type::ptr();
                    my $i64        = Brocken::Lindsay::IR::Type::i64();
                    my $parent_tmp = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '.parent', type => $ptr );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'load',
                            operands => [
                                $parent_tmp,
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => 'x28', disp => $fcl->{parent} },
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                )
                            ],
                            comment => 'load parent FCB from current FCB'
                        )
                    );

                    # Hand the yield value to the parent through its FCB, for the same reason FiberTransfer does: x0
                    # carries the ICB into a fresh fiber and so cannot also carry the yield value.
                    my $lowered_val = $self->_lower_opnd($val);
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => ( $lowered_val->kind eq 'imm' ? 'store_imm' : 'store' ),
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $parent_tmp->value, disp => $fcl->{transfer_value} },
                                    type  => $i64
                                ),
                                $lowered_val
                            ],
                            comment => 'yield value -> parent FCB'
                        )
                    );

                    # Keep the shared ICB's stack_limit pointing at the parent we are about to resume.
                    Brocken::Jenny::StackGuard::swap_stack_limit( $mbb, $platform, $inst->name // 'yield', 'x28', $parent_tmp );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'ctx_swap',
                            operands => [ $fiber_reg, $parent_tmp ],
                            comment  => 'swap to parent FCB'
                        )
                    );
                    if ( defined $inst->name ) {
                        my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'load',
                                operands => [
                                    $dst,
                                    Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'mem',
                                        value => { base => 'x28', disp => $fcl->{transfer_value} },
                                        type  => $i64
                                    )
                                ],
                                comment => 'yield result from own FCB'
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FiberReturn') ) {
                    my ($val)      = $inst->operands->@*;
                    my $fiber_reg  = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x28' );
                    my $i64        = Brocken::Lindsay::IR::Type::i64();
                    my $parent_tmp = Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'virt_reg',
                        value => $inst->name . '.parent',
                        type  => Brocken::Lindsay::IR::Type::ptr()
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store_imm',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => 'x28', disp => $fcl->{done} },
                                    type  => $i64
                                ),
                                Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 1, type => $i64 )
                            ],
                            comment => 'FCB.done = 1'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'load',
                            operands => [
                                $parent_tmp,
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => 'x28', disp => $fcl->{parent} },
                                    type  => $i64
                                )
                            ],
                            comment => 'load parent FCB from current FCB'
                        )
                    );
                    my $lowered_val = $self->_lower_opnd($val);
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => ( $lowered_val->kind eq 'imm' ? 'store_imm' : 'store' ),
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $parent_tmp->value, disp => $fcl->{transfer_value} },
                                    type  => $i64
                                ),
                                $lowered_val
                            ],
                            comment => 'fiber return value -> parent FCB'
                        )
                    );
                    Brocken::Jenny::StackGuard::swap_stack_limit( $mbb, $platform, $inst->name // 'fret', 'x28', $parent_tmp );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'ctx_swap',
                            operands => [ $fiber_reg, $parent_tmp ],
                            comment  => 'return to parent FCB'
                        )
                    );

                    if ( defined $inst->name ) {
                        my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'load',
                                operands => [
                                    $dst,
                                    Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'mem',
                                        value => { base => 'x28', disp => $fcl->{transfer_value} },
                                        type  => $i64
                                    )
                                ],
                                comment => 'next transfer value after fiber return'
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FiberDone') ) {
                    my ($fiber) = $inst->operands->@*;
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'load',
                            operands => [
                                $dst,
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $self->_lower_opnd($fiber)->value, disp => $fcl->{done} },
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                )
                            ],
                            comment => 'fiber done bit'
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FiberId') ) {
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => $inst->type ) ],
                            comment  => 'fiber_id = 0'
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FiberPin') ) {
                    my $i64      = Brocken::Lindsay::IR::Type::i64();
                    my $ptr      = Brocken::Lindsay::IR::Type::ptr();
                    my $inst_tag = 'fp' . ( $inst->name // int( $inst + 0 ) );
                    my ( $fiber, $mask_opnd ) = $inst->operands->@*;
                    if ( $platform->is_linux || $platform->is_freebsd ) {
                        my $mask_slot = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst_tag . '.msk', type => $ptr );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'alloca',
                                operands => [ $mask_slot, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 8, type => $i64 ) ],
                                comment  => 'mask slot'
                            )
                        );
                        my $mask_lowered = $self->_lower_opnd($mask_opnd);
                        my $store_op     = $mask_lowered->kind eq 'imm' ? 'store_imm' : 'store';
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => $store_op,
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'mem',
                                        value => { base => $inst_tag . '.msk', disp => 0 },
                                        type  => $i64
                                    ),
                                    $mask_lowered
                                ],
                                comment => 'store mask'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x0' ),
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => $i64 )
                                ],
                                comment => 'pid = 0 (current thread)'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x1' ),
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 8, type => $i64 )
                                ],
                                comment => 'cpusetsize = 8'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x2' ), $mask_slot ],
                                comment  => 'mask ptr'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'call_func',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => 'sched_setaffinity' ) ],
                                comment  => 'sched_setaffinity'
                            )
                        );
                    }
                    elsif ( $platform->is_dragonflybsd ) {
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode  => 'nop',
                                comment => 'DragonFly uses pthread_setaffinity_np; pin not yet implemented'
                            )
                        );
                    }
                    elsif ( $platform->is_netbsd ) {
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode  => 'nop',
                                comment => 'NetBSD lacks sched_setaffinity; pin not implemented'
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::IsolateCreate') ) {
                    my $callee       = $inst->callee;
                    my $shared       = $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadCreate');
                    my @ir_args      = $inst->operands->@*;
                    my $shared_state = $shared ? shift @ir_args                           : undef;
                    my $stack_sz     = $shared ? Brocken::Jenny::ThreadHeap::STACK_SIZE() : 64 * 1024;
                    my $i64          = Brocken::Lindsay::IR::Type::i64();
                    my $ptr          = Brocken::Lindsay::IR::Type::ptr();
                    my $stack        = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '.stk', type => $ptr );

                    if ($shared) {
                        Brocken::Jenny::ThreadHeap::alloc( $mbb, $platform, $stack, $stack_sz, $inst->name . ' thread stack' );
                    }
                    else {
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'alloca',
                                operands => [ $stack, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $stack_sz, type => $i64 ) ],
                                comment  => 'isolate stack'
                            )
                        );
                    }
                    my $fptr = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '.fptr', type => $ptr );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'lea_func',
                            operands => [ $fptr, Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => $callee->name ) ],
                            comment  => 'load isolate entry addr'
                        )
                    );
                    my $fcb = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '.fcb', type => $ptr );
                    if ($shared) {
                        Brocken::Jenny::ThreadHeap::alloc( $mbb, $platform, $fcb, $fcl->{size}, $inst->name . ' thread FCB' );
                        Brocken::Jenny::ThreadHeap::zero( $mbb, $fcb, $fcl->{size}, $inst->name . '.fcb' );
                    }
                    else {
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'alloca',
                                operands => [ $fcb, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $fcl->{size}, type => $i64 ) ],
                                comment  => 'isolate FCB'
                            )
                        );
                    }
                    my $saved_sp = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '.sps', type => $i64 );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ $saved_sp, $stack ],
                            comment  => 'saved_sp = stack'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'add',
                            operands =>
                                [ $saved_sp, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $stack_sz - 8, type => $i64 ) ],
                            comment => 'saved_sp += stack_sz - 8'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $inst->name . '.fcb', disp => $fcl->{saved_sp} },
                                    type  => $i64
                                ),
                                $saved_sp
                            ],
                            comment => 'FCB.saved_sp'
                        )
                    );

                    # Zero every spilled callee slot except saved_sp, which was just seeded; the named fields are
                    # written explicitly below. The list comes from the shared FCB layout so it always covers the
                    # registers ctx_swap will later restore.
                    my $saved_regs = $fcl->{saved};
                    for my $idx ( 0 .. $#$saved_regs ) {
                        my $off = $idx * 8;
                        next if $off == $fcl->{saved_sp};
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'store_imm',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'mem',
                                        value => { base => $inst->name . '.fcb', disp => $off },
                                        type  => $i64
                                    ),
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => $i64 )
                                ],
                                comment => "FCB.callee[$idx] = 0"
                            )
                        );
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $inst->name . '.fcb', disp => $fcl->{self} },
                                    type  => $i64
                                ),
                                $fcb
                            ],
                            comment => 'FCB.self = FCB addr'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store_imm',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $inst->name . '.fcb', disp => $fcl->{parent} },
                                    type  => $i64
                                ),
                                Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => $i64 )
                            ],
                            comment => 'FCB.parent = NULL'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $inst->name . '.fcb', disp => $fcl->{resume_pc} },
                                    type  => $i64
                                ),
                                $fptr
                            ],
                            comment => 'FCB.resume_pc = entry addr'
                        )
                    );
                    my $icb = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '.icb', type => $ptr );
                    if ($shared) {
                        my $sh_op = $self->_lower_opnd($shared_state);
                        Brocken::Jenny::ThreadHeap::emit_view( $mbb, $platform, $icb, $sh_op, $inst->name );
                    }
                    else {
                        Brocken::Jenny::IsolateHeap::emit_create( $mbb, $platform, $icb, $inst->name );
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $inst->name . '.fcb', disp => $fcl->{os_thread} },
                                    type  => $i64
                                ),
                                $icb
                            ],
                            comment => 'FCB.os_thread = ICB'
                        )
                    );

                    # The isolate's guards run on its own 64 KiB stack; seed the same cushion the fibers use so a
                    # guarded isolate function compares sp against this stack, not the main thread's budget.
                    my $arm_isol_limit
                        = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '.stklim', type => $ptr );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ $arm_isol_limit, $stack ],
                            comment  => 'isolate stack limit = stack base'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'add',
                            operands =>
                                [ $arm_isol_limit, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $stack_sz / 4, type => $i64 ) ],
                            comment => 'isolate stack limit += stack_sz/4 (16 KiB cushion)'
                        )
                    );
                    if ($shared) {

                        # The trampoline runs the worker on the OS thread's own stack, not on the malloc'd region used for
                        # FCB bookkeeping. A heap-derived limit would look far above the real stack pointer and trip the
                        # stack guard immediately; zero disables that guard for shared workers.
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'store_imm',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'mem',
                                        value => { base => $inst->name . '.icb', disp => Brocken::ICB::STACK_LIMIT },
                                        type  => $i64
                                    ),
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => $i64 )
                                ],
                                comment => 'ICB.stack_limit = unlimited (shared worker uses the OS thread stack)'
                            )
                        );
                    }
                    else {
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'store',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'mem',
                                        value => { base => $inst->name . '.icb', disp => Brocken::ICB::STACK_LIMIT },
                                        type  => $i64
                                    ),
                                    $arm_isol_limit
                                ],
                                comment => 'ICB.stack_limit = stack + 16 KiB'
                            )
                        );
                    }

                    # The trampoline loads arg0..arg5 from offsets 16+. Slot 0 now carries the isolate's ICB, matching the
                    # hidden %__heap_base parameter of a compiled Brocken function, so user operands start at slot 1.
                    my $max_args = 5;
                    my $num_args = scalar @ir_args;
                    $num_args = $max_args if $num_args > $max_args;
                    my $arg_size = 24 + 8 * $num_args;
                    my $arg      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '.arg', type => $ptr );
                    if ($shared) {
                        Brocken::Jenny::ThreadHeap::alloc( $mbb, $platform, $arg, $arg_size, $inst->name . ' thread args' );
                        Brocken::Jenny::ThreadHeap::zero( $mbb, $arg, $arg_size, $inst->name . '.arg' );
                    }
                    else {
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'alloca',
                                operands => [ $arg, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $arg_size, type => $i64 ) ],
                                comment  => "isolate arg {FCB,ICB,ICB,$num_args args}"
                            )
                        );
                    }

                    # Create the handle record before filling the trampoline argument block: a shared worker receives
                    # the record as its hidden argument so it can release every process-owned allocation on exit.
                    my $handle = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '.handle', type => $ptr );
                    if ($shared) {
                        Brocken::Jenny::ThreadHeap::emit_record( $mbb, $platform, $handle, $icb, $self->_lower_opnd($shared_state),
                            $stack, $fcb, $arg, $inst->name );
                    }
                    else {
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'alloca',
                                operands => [ $handle, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 16, type => $i64 ) ],
                                comment  => 'handle {thread,heap} storage'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'store',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'mem',
                                        value => { base => $inst->name . '.handle', disp => 8 },
                                        type  => $ptr
                                    ),
                                    $icb
                                ],
                                comment => 'handle.heap = isolate ICB'
                            )
                        );
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $inst->name . '.arg', disp => 0 },
                                    type  => $ptr
                                ),
                                $fcb
                            ],
                            comment => 'arg.fcb'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $inst->name . '.arg', disp => 8 },
                                    type  => $ptr
                                ),
                                $icb
                            ],
                            comment => 'arg.icb'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'store',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => $inst->name . '.arg', disp => 16 },
                                    type  => $ptr
                                ),
                                $shared ? $handle : $icb
                            ],
                            comment => $shared ? 'arg.thread_record (worker %__record)' : 'arg.heap_base (worker %__heap_base)'
                        )
                    );
                    for my $ai ( 0 .. $num_args - 1 ) {
                        my $av = $self->_lower_opnd( $ir_args[$ai] );
                        my $am = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'mem',
                            value => { base => $inst->name . '.arg', disp => 24 + 8 * $ai },
                            type  => $ptr
                        );
                        my $op = $av->kind eq 'imm' ? 'store_imm' : 'store';
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => $op, operands => [ $am, $av ], comment => "arg[$ai]" ) );
                    }
                    my $tramp = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '.tramp', type => $ptr );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'lea_func',
                            operands => [ $tramp, Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => '_isolate_trampoline' ) ],
                            comment  => 'load trampoline addr'
                        )
                    );
                    if ( $platform->is_windows ) {

                        # CreateThread respects ARM64 ABI: all 6 args in x0-x5
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x0' ),
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => $i64 )
                                ],
                                comment => 'arg1: NULL'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x1' ),
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => $i64 )
                                ],
                                comment => 'arg2: default stack size'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x2' ), $tramp ],
                                comment  => 'arg3: start_routine'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x3' ), $arg ],
                                comment  => 'arg4: arg'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x4' ),
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => $i64 )
                                ],
                                comment => 'arg5: flags = 0'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x5' ),
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => $i64 )
                                ],
                                comment => 'arg6: threadId = NULL'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'call_func',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => 'CreateThread' ) ],
                                comment  => 'CreateThread'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'store',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new(
                                        kind  => 'mem',
                                        value => { base => $inst->name . '.handle', disp => 0 },
                                        type  => $i64
                                    ),
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x0' )
                                ],
                                comment => 'save handle from return value'
                            )
                        );
                    }
                    else {
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x0' ), $handle ],
                                comment  => 'arg1: &thread'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x1' ),
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0, type => $i64 )
                                ],
                                comment => 'arg2: NULL attr'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x2' ), $tramp ],
                                comment  => 'arg3: start_routine'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x3' ), $arg ],
                                comment  => 'arg4: arg'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'call_func',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => 'pthread_create' ) ],
                                comment  => 'pthread_create'
                            )
                        );
                    }
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ $dst, $handle ],
                            comment  => 'isolate_create result = handle record'
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::IsolateJoin') ) {
                    my $i64            = Brocken::Lindsay::IR::Type::i64();
                    my $ptr            = Brocken::Lindsay::IR::Type::ptr();
                    my $shared         = $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadJoin');
                    my $checked        = $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadJoinResult');
                    my $isolate        = $inst->operands->[0];
                    my $reg            = $self->_lower_opnd($isolate);
                    my $tag            = $inst->name // 'anon' . int($inst);
                    my $value_slot     = $checked ? $self->_lower_opnd( $inst->operands->[1] )          : undef;
                    my $exception_slot = $checked ? $self->_lower_opnd( $inst->operands->[2] )          : undef;
                    my $release_op     = $checked ? Brocken::Jenny::ThreadHeap::RELEASE_JOIN_CONSUMED() : 2;

                    # $reg is the handle record from isolate_create: { thread, heap base }. Load both halves now; the
                    # base is only released once the OS thread has been reaped.
                    my $thr = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $tag . '.thr', type => $ptr );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'load',
                            operands => [
                                $thr,
                                Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => $reg->value, disp => 0 }, type => $ptr )
                            ],
                            comment => 'handle.thread'
                        )
                    );
                    my $heap = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $tag . '.heap', type => $ptr );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'load',
                            operands => [
                                $heap,
                                Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => $reg->value, disp => 8 }, type => $ptr )
                            ],
                            comment => 'handle.heap'
                        )
                    );
                    if ( $platform->is_windows ) {
                        my $retv_slot = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $tag . '.rv', type => $ptr );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'alloca',
                                operands => [ $retv_slot, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 8, type => $i64 ) ],
                                comment  => 'retval slot'
                            )
                        );
                        my $i32 = Brocken::Lindsay::IR::Type::i32();
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x0' ), $thr ],
                                comment  => 'arg1: handle'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x1' ),
                                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0xFFFFFFFF, type => $i32 )
                                ],
                                comment => 'arg2: INFINITE'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'call_func',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => 'WaitForSingleObject' ) ],
                                comment  => 'WaitForSingleObject'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x0' ), $thr ],
                                comment  => 'arg1: handle'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x1' ), $retv_slot ],
                                comment  => 'arg2: &retval'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'call_func',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => 'GetExitCodeThread' ) ],
                                comment  => 'GetExitCodeThread'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x0' ), $thr ],
                                comment  => 'arg1: handle'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'call_func',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => 'CloseHandle' ) ],
                                comment  => 'CloseHandle'
                            )
                        );

                        if ($shared) {

                            # The worker publishes completion on exit; join's release call below is the only owner that
                            # frees the record after GetExitCodeThread copies the result into $tag.rv.
                        }
                        else {
                            Brocken::Jenny::IsolateHeap::emit_reclaim( $mbb, $platform, $heap, $tag );
                        }
                        if ($checked) {
                            Brocken::Jenny::ThreadHeap::emit_join_boxes( $mbb, $platform, $reg, $value_slot, $exception_slot, $tag );
                        }
                        elsif ( defined $inst->name ) {
                            my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'load',
                                    operands => [
                                        $dst,
                                        Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'mem',
                                            value => { base => $tag . '.rv', disp => 0 },
                                            type  => $i64
                                        )
                                    ],
                                    comment => 'isolate_join result'
                                )
                            );
                        }
                        Brocken::Jenny::ThreadHeap::emit_release( $mbb, $platform, $reg, $release_op, $tag ) if $shared;
                    }
                    else {
                        my $retv_slot = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $tag . '.rv', type => $ptr );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'alloca',
                                operands => [ $retv_slot, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 8, type => $i64 ) ],
                                comment  => 'retval slot'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x0' ), $thr ],
                                comment  => 'arg1: thread handle'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x1' ), $retv_slot ],
                                comment  => 'arg2: &retval'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'call_func',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => 'pthread_join' ) ],
                                comment  => 'pthread_join'
                            )
                        );
                        if ($shared) {

                            # Shared workers publish completion on exit; the release call below frees process-owned records exactly once.
                        }
                        else {
                            Brocken::Jenny::IsolateHeap::emit_reclaim( $mbb, $platform, $heap, $tag );
                        }
                        if ($checked) {
                            Brocken::Jenny::ThreadHeap::emit_join_boxes( $mbb, $platform, $reg, $value_slot, $exception_slot, $tag );
                        }
                        elsif ( defined $inst->name ) {
                            my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'load',
                                    operands => [
                                        $dst,
                                        Brocken::Jenny::MIR::MachineOperand->new(
                                            kind  => 'mem',
                                            value => { base => $tag . '.rv', disp => 0 },
                                            type  => $i64
                                        )
                                    ],
                                    comment => 'isolate_join result'
                                )
                            );
                        }
                        Brocken::Jenny::ThreadHeap::emit_release( $mbb, $platform, $reg, $release_op, $tag ) if $shared;
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadDetach') ) {
                    my $reg = $self->_lower_opnd( $inst->operands->[0] );
                    Brocken::Jenny::ThreadHeap::emit_detach( $mbb, $platform, $reg, $inst->name // 'detach' );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadId') ) {
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    Brocken::Jenny::ThreadHeap::emit_id( $mbb, $platform, $dst, $inst->name // 'thread_id' );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadYield') ) {
                    Brocken::Jenny::ThreadHeap::emit_yield( $mbb, $platform, $inst->name // 'thread_yield' );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadSleep') ) {
                    my ( $ms, $seconds, $nanos ) = map { $self->_lower_opnd($_) } $inst->operands->@*;
                    Brocken::Jenny::ThreadHeap::emit_sleep( $mbb, $platform, $ms, $seconds, $nanos, $inst->name // 'thread_sleep' );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadIsAlive') ) {
                    my $record = $self->_lower_opnd( $inst->operands->[0] );
                    my $dst    = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    Brocken::Jenny::ThreadHeap::emit_is_alive( $mbb, $platform, $record, $dst, $inst->name // 'thread_is_alive' );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::AtomicOp') ) {
                    my @ops = map { $self->_lower_opnd($_) } $inst->operands->@*;
                    Brocken::Jenny::Atomic::emit( $mbb, $platform, $inst, \@ops );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::MutexOp') ) {
                    my @ops = map { $self->_lower_opnd($_) } $inst->operands->@*;
                    Brocken::Jenny::Mutex::emit( $mbb, $platform, $inst, \@ops );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::CondvarOp') ) {
                    my @ops = map { $self->_lower_opnd($_) } $inst->operands->@*;
                    Brocken::Jenny::Condvar::emit( $mbb, $platform, $inst, \@ops );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::RwLockOp') ) {
                    my @ops = map { $self->_lower_opnd($_) } $inst->operands->@*;
                    Brocken::Jenny::RwLock::emit( $mbb, $platform, $inst, \@ops );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::BarrierOp') ) {
                    my @ops = map { $self->_lower_opnd($_) } $inst->operands->@*;
                    Brocken::Jenny::Barrier::emit( $mbb, $platform, $inst, \@ops );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::OnceOp') ) {
                    my @ops = map { $self->_lower_opnd($_) } $inst->operands->@*;
                    Brocken::Jenny::Once::emit( $mbb, $platform, $inst, \@ops );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::SemaphoreOp') ) {
                    my @ops = map { $self->_lower_opnd($_) } $inst->operands->@*;
                    Brocken::Jenny::Semaphore::emit( $mbb, $platform, $inst, \@ops );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Syscall') ) {
                    my @args     = $inst->operands->@*;
                    my $num_reg  = $platform->syscall_num_reg;
                    my $ret_reg  = $platform->syscall_ret_reg;
                    my @arg_regs = qw(x0 x1 x2 x3 x4 x5);
                    my $num_opnd = $self->_lower_opnd( shift @args );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'mov',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $num_reg ), $num_opnd ],
                            comment  => 'syscall number'
                        )
                    );
                    for my $i ( 0 .. $#args ) {
                        my $arg_reg  = $arg_regs[$i] // last;
                        my $arg_opnd = $self->_lower_opnd( $args[$i] );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $arg_reg ), $arg_opnd ],
                                comment  => "syscall arg $i"
                            )
                        );
                    }
                    $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'syscall' ) );
                    if ( defined $inst->name ) {
                        my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'mov',
                                operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $ret_reg ) ],
                                comment  => 'syscall result'
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FrameAddr') ) {
                    my $dst    = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    my $fp_reg = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $self->_abi->frame_reg );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mov', operands => [ $dst, $fp_reg ], comment => "frame_addr" ) );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FuncAddr') ) {
                    my $dst  = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    my $func = Brocken::Jenny::MIR::MachineOperand->new( kind => 'func',     value => $inst->target );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'lea_func', operands => [ $dst, $func ], comment => "func_addr" ) );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ChanCreate') ) {
                    my $ptr    = Brocken::Lindsay::IR::Type::ptr();
                    my $dst    = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $ptr );
                    my $callee = $inst->opcode eq 'chan_create_shared' ? 'Brocken::Runtime::chan_create_shared' : 'Brocken::Runtime::chan_create';
                    Brocken::Jenny::Channel::emit_call( $mbb, $platform, $callee, [ $self->_lower_opnd( $inst->operands->[0] ) ], $dst, 1 );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ChanSend') ) {
                    Brocken::Jenny::Channel::emit_call( $mbb, $platform, 'Brocken::Runtime::chan_send',
                        [ map { $self->_lower_opnd($_) } $inst->operands->@* ], undef );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ChanRecv') ) {
                    my $i64 = Brocken::Lindsay::IR::Type::i64();
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $i64 );
                    Brocken::Jenny::Channel::emit_call( $mbb, $platform, 'Brocken::Runtime::chan_recv',
                        [ $self->_lower_opnd( $inst->operands->[0] ) ],
                        $dst, 1 );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ChanClose') ) {
                    Brocken::Jenny::Channel::emit_call(
                        $mbb, $platform,
                        'Brocken::Runtime::chan_close',
                        [ $self->_lower_opnd( $inst->operands->[0] ) ], undef
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ChanTrySend') ) {
                    my $i1  = Brocken::Lindsay::IR::Type::i1();
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $i1 );
                    Brocken::Jenny::Channel::emit_call(
                        $mbb, $platform,
                        'Brocken::Runtime::chan_try_send',
                        [ map { $self->_lower_opnd($_) } $inst->operands->@* ], $dst
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ChanTryRecv') ) {
                    my $i64 = Brocken::Lindsay::IR::Type::i64();
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $i64 );
                    Brocken::Jenny::Channel::emit_call(
                        $mbb, $platform,
                        'Brocken::Runtime::chan_try_recv',
                        [ $self->_lower_opnd( $inst->operands->[0] ) ],
                        $dst, 1
                    );
                }
                my $after_mir = scalar $mbb->instructions->@*;
                for my $mi_idx ( $before_mir .. $after_mir - 1 ) {
                    $mbb->instructions->[$mi_idx]->set_ir_inst_idx($inst_idx);
                }
                $inst_idx++;
            }
            $mf->add_block($mbb);
        }
        $mf->add_block($_) for @stk_tail;
        $mf->compute_cfg;
        return $mf;
    }

    # `movzx`/`movsx` encode a register or memory source, never an immediate, so an extending copy of a constant has to
    # stage the constant through a register first. A boolean boxed into an `Any` reaches here as `sext i1 1 to i32`,
    # which used to die in the encoder with "Unexpected operand kind: imm".
    method _materialize_ext_src( $mbb, $ir_val, $name ) {
        my $src = $self->_lower_opnd($ir_val);
        return $src unless $src->kind eq 'imm';
        my $tmp = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $name, type => $ir_val->type );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mov', operands => [ $tmp, $src ], comment => 'ext src imm' ) );
        return $tmp;
    }

    method _materialize( $mbb, $ir_val ) {
        state $fc = 0;
        if ( $ir_val->isa('Brocken::Lindsay::IR::RodataRef') ) {
            my $reg = Brocken::Jenny::MIR::MachineOperand->new(
                kind  => 'virt_reg',
                value => $ir_val->label . '.rodata',
                type  => Brocken::Lindsay::IR::Type::ptr()
            );
            $mbb->add_instruction(
                Brocken::Jenny::MIR::MachineInstruction->new(
                    opcode   => 'lea_rodata',
                    operands => [ $reg, Brocken::Jenny::MIR::MachineOperand->new( kind => 'rodata_label', value => $ir_val->label ) ],
                    comment  => 'load string addr'
                )
            );
            return $reg;
        }
        if ( $ir_val->isa('Brocken::Lindsay::IR::Constant') && $ir_val->type && $ir_val->type->kind eq 'float' ) {
            my $bits        = $ir_val->type->bits;
            my $value       = $ir_val->value;
            my $bit_pattern = $bits >= 64 ? unpack( 'Q', pack( 'd', $value ) ) : unpack( 'V', pack( 'f', $value ) );
            my $gp_name     = '%fmcgp_' . $fc++;
            my $fp_name     = '%fmcfp_' . $fc++;
            my $gp_type     = Brocken::Lindsay::IR::Type::i64();
            my $gp          = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $gp_name, type => $gp_type );
            my $fp          = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $fp_name, type => $ir_val->type );
            $mbb->add_instruction(
                Brocken::Jenny::MIR::MachineInstruction->new(
                    opcode   => 'mov',
                    operands => [ $gp, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $bit_pattern, type => $gp_type ) ],
                    comment  => 'fmc: bit pattern'
                )
            );
            $mbb->add_instruction(
                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'fmov_gp2f', operands => [ $fp, $gp ], comment => 'fmc: gp->fp' ) );
            return $fp;
        }
        return $self->_lower_opnd($ir_val);
    }

    # A float constant's bit pattern, built in a general register and moved straight into $dest.  This is _materialize
    # without the floating-point
    # scratch: $dest is a register the caller already knows it wants, so there is nothing left for the allocator to
    # pick.  The GPR scratch is still a virtual register, but its lifetime is the two instructions here.
    method _place_float_constant( $mbb, $ir_val, $dest ) {
        my $bits        = $ir_val->type->bits;
        my $value       = $ir_val->value;
        my $bit_pattern = $bits >= 64 ? unpack( 'Q', pack( 'd', $value ) ) : unpack( 'V', pack( 'f', $value ) );
        my $gp_type     = Brocken::Lindsay::IR::Type::i64();
        my $gp          = $self->_float_bits_scratch($gp_type);
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ $gp, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $bit_pattern, type => $gp_type ) ],
                comment  => 'fmc: bit pattern'
            )
        );

        # The destination is a physical register, which carries no type of its own, and `fmov_gp2f` takes the width of
        # the move from there.  Left untyped an f32 came out as the double-register form; unlike RISC-V there is no
        # NaN-boxing, so the low half still read correctly, but the width now comes from the literal like every other
        # move.
        my $dest_typed = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $dest->value, type => $ir_val->type );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'fmov_gp2f', operands => [ $dest_typed, $gp ], comment => 'fmc: gp->fp' ) );
    }

    # A Windows ARM64 variadic callee receives floating-point arguments as raw bit patterns in the general register
    # file -- the ABI does not use v0-v7 at all for such a call.  A literal is built directly in the destination
    # register; a computed value is materialized in an FP register and its bits copied across.
    method _place_variadic_float_gp( $mbb, $ir_val, $reg_name, $arg_idx ) {
        my $reg = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $reg_name );
        if ( $ir_val->isa('Brocken::Lindsay::IR::Constant') ) {
            my $bits        = $ir_val->type->bits;
            my $bit_pattern = $bits >= 64 ? unpack( 'Q', pack( 'd', $ir_val->value ) ) : unpack( 'V', pack( 'f', $ir_val->value ) );
            my $gp_type     = $bits >= 64 ? Brocken::Lindsay::IR::Type::i64() : Brocken::Lindsay::IR::Type::i32();
            my $dst         = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $reg_name, type => $gp_type );
            $mbb->add_instruction(
                Brocken::Jenny::MIR::MachineInstruction->new(
                    opcode   => 'mov',
                    operands => [ $dst, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $bit_pattern, type => $gp_type ) ],
                    comment  => "arg $arg_idx (float bits) to $reg_name"
                )
            );
            return;
        }
        my $val = $self->_materialize( $mbb, $ir_val );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'fmov_f2gp',
                operands => [ $reg, $val ],
                comment  => "arg $arg_idx (float bits) to $reg_name"
            )
        );
    }

    # The same bit pattern, stored straight to a stack slot, for the argument the register set cannot carry.  A memory
    # slot holds the same bits an FP register would, so this needs no floating-point register at all.  The scratch is
    # typed to the float's own width so the store comes out 4 bytes for an f32 and 8 for an f64.
    method _place_float_bits( $mbb, $ir_val, $mem ) {
        my $bits        = $ir_val->type->bits;
        my $value       = $ir_val->value;
        my $bit_pattern = $bits >= 64 ? unpack( 'Q', pack( 'd', $value ) ) : unpack( 'V', pack( 'f', $value ) );
        my $gp_type     = $bits >= 64 ? Brocken::Lindsay::IR::Type::i64()  : Brocken::Lindsay::IR::Type::i32();
        my $gp          = $self->_float_bits_scratch($gp_type);
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ $gp, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $bit_pattern, type => $gp_type ) ],
                comment  => 'fmc: bit pattern'
            )
        );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'store', operands => [ $mem, $gp ], comment => 'fmc: to stack' ) );
    }

    # A fresh general register for a float constant's bit pattern.  One per
    # literal, named so the allocator keeps them apart.
    method _float_bits_scratch($gp_type) {
        state $fb = 0;
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%fmcfp_gp_' . $fb++, type => $gp_type );
    }

    method _lower_opnd($ir_val) {
        if ( $ir_val->isa('Brocken::Lindsay::IR::Constant') ) {
            my $value = $ir_val->value;
            if ( ref($value) && $value->isa('Math::BigInt') ) {
                my $mask64 = ( Math::BigInt->new(1) << 64 ) - 1;
                $value = ( $value & $mask64 )->numify;
                $value = -( ~$value & 0xFFFFFFFFFFFFFFFF ) - 1 if $value >= 0x8000000000000000;
            }
            return Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $value, type => $ir_val->type );
        }
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $ir_val->name, type => $ir_val->type );
    }

    method _lower_opnd_wide( $ir_val, $op_type ) {
        if ( $ir_val->isa('Brocken::Lindsay::IR::Constant') ) {
            my $value = $ir_val->value;
            if ( ref($value) && $value->isa('Math::BigInt') ) {
                my $mask64 = ( Math::BigInt->new(1) << 64 ) - 1;
                $value = ( $value & $mask64 )->numify;
                $value = -( ~$value & 0xFFFFFFFFFFFFFFFF ) - 1 if $value >= 0x8000000000000000;
            }
            return Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $value, type => $ir_val->type );
        }
        if ( $ir_val->type && $ir_val->type->kind eq 'int' && $ir_val->type->bits >= 128 ) {
            return Brocken::Jenny::MIR::MachineOperand->new(
                kind  => 'virt_reg',
                value => $ir_val->name . '_lo',
                type  => Brocken::Lindsay::IR::Type::i64()
            );
        }
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $ir_val->name, type => $ir_val->type );
    }

    method _type_tag($type) {
        return 1 if $type->kind eq 'int' && $type->bits <= 32;
        return 2 if $type->kind eq 'int' && $type->bits == 64;
        return 6 if $type->kind eq 'int' && $type->bits == 128;
        return 3 if $type->kind eq 'float';
        return 4 if $type->kind eq 'ptr';
        return 5 if $type->kind eq 'dynamic';
        return 7 if $type->kind eq 'list';
        return 8 if $type->kind eq 'hash';
        return 0;
    }

    method _split_i128($ir_val) {
        if ( $ir_val->isa('Brocken::Lindsay::IR::Constant') ) {
            my $val = $ir_val->value;
            my $lo;
            my $hi;
            require Math::BigInt;
            my $n      = ref($val) && $val->isa('Math::BigInt') ? $val->copy : Math::BigInt->new($val);
            my $mask64 = ( Math::BigInt->new(1) << 64 ) - 1;
            $lo = ( $n & $mask64 )->numify;
            $hi = ( ( $n >> 64 ) & $mask64 )->numify;
            $hi = -( ~$hi & 0xFFFFFFFFFFFFFFFF ) - 1 if $hi >= 0x8000000000000000;
            $lo = -( ~$lo & 0xFFFFFFFFFFFFFFFF ) - 1 if $lo >= 0x8000000000000000;
            return (
                Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $lo, type => Brocken::Lindsay::IR::Type::i64() ),
                Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $hi, type => Brocken::Lindsay::IR::Type::i64() )
            );
        }
        return (
            Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $ir_val->name . '_lo', type => Brocken::Lindsay::IR::Type::i64() ),
            Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $ir_val->name . '_hi', type => Brocken::Lindsay::IR::Type::i64() )
        );
    }

    method _find_alloca_stored_type( $ir_func, $ptr_name ) {
        for my $block ( $ir_func->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                next unless $inst->isa('Brocken::Lindsay::IR::Instruction::Alloca');
                next unless defined $inst->name && $inst->name eq $ptr_name;
                return $inst->allocated_type;
            }
        }
        return undef;
    }
};
#
1;
