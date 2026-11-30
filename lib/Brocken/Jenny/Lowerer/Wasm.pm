use v5.42;
use feature qw[class];
no warnings qw[portable experimental::class];
#
class Brocken::Jenny::Lowerer::Wasm v0.0.1 {
    use Brocken::Jenny::MIR;
    use Brocken::Jenny::Channel;
    use Brocken::ICB ();
    use List::Util   qw[min max];
    use Carp         ();

    method lower($ir_func) {
        my $mf       = Brocken::Jenny::MIR::MachineFunction->new( name => $ir_func->name );
        my $inst_idx = 0;

        # Point the frame bump pointer at the heap base once, in the entry, before anything is allocated. %heap_ptr is a
        # lowering-only register: the allocator reads it and adds to it, but nothing ever loaded the base into it, so it
        # started at zero and the first alloca handed out address 0. That is the same address the entry preamble stores
        # __heap_base into, and the same region the runtime keeps its globals and arena in, so a boxed value could be
        # written over by -- or read back as -- one of those, and the address that came back was then used for the next
        # store. The result was a trap on an address that tracked the box tag, or a silently wrong value. One boxed
        # variable happened to survive it; a second did not.
        #
        # Only the entry seeds it. The pointer is a module global, so every function shares one; re-seeding it on every
        # call would hand the callee the addresses the caller had just handed out, which is the collision the global
        # exists to remove.
        my $heap_base_param;
        for my $p ( $ir_func->params->@* ) {
            next unless defined $p->name;
            if ( $p->name eq '%__heap_base' ) { $heap_base_param = $p; last }
        }
        my $is_entry = ( $ir_func->name // '' ) eq '_BROCKEN_ENTRY';
        for my $block ( $ir_func->blocks->@* ) {
            my $mbb = Brocken::Jenny::MIR::MachineBasicBlock->new( name => $block->name );
            if ( $heap_base_param && $is_entry && $ir_func->blocks->[0] == $block ) {

                # Seed at the arena base, not at %__heap_base itself. The ICB that %__heap_base points at is
                # ICB::SIZE bytes of runtime state and the Immix block header starts right after it, so handing out
                # frames from the base itself made the first few allocas land on
                # top of it: the block metadata at base+ICB::SIZE, and -- the visible one -- the fuel counter at base+64,
                # which every function reads to decide whether to keep recursing. That is why fib(8) returned 21 and
                # fib(9) returned 0: eight frames of 24 bytes each just reached the end of the header, and the ninth
                # overwrote the fuel the next call was about to read.
                #
                # The frame region cannot share the arena. An Immix block runs from base+ICB::SIZE for HEAP_SIZE bytes, and
                # `bump_alloc` hands out boxed values and lists from it. Seeding the frames at the same base then made
                # the first `bump_alloc` return the address the frame was already using, so a box overwrote
                # `%__heap_base.addr` with its own header (tag << 24). A later `decref` read that header back as the
                # heap base and faulted at tag+48 -- the address in the trap tracked the *box tag*, 0x2000031 for an i64
                # and 0x7000030 for a list, which is how the aliasing was identified. Frames now sit above the whole
                # arena.
                $mbb->add_instruction( $self->_wasm_push_vreg( '%__heap_base', 'heap_ptr: seed from base', Brocken::Lindsay::IR::Type::ptr() ) );
                $mbb->add_instruction(
                    Brocken::Jenny::MIR::MachineInstruction->new(
                        opcode   => 'i64_const',
                        operands =>
                            [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => Brocken::ICB::SIZE() + Brocken::ICB::HEAP_SIZE() ) ],
                        comment => 'heap_ptr: start above ICB and arena'
                    )
                );
                $mbb->add_instruction(
                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'heap_ptr: arena base' ) );
                $mbb->add_instruction( $self->_wasm_set_vreg( '%heap_ptr', 'heap_ptr: seed', Brocken::Lindsay::IR::Type::ptr() ) );
            }

            # Every other function brackets its frame: keep the frame pointer it was called with, and hand it back on
            # the way out. Sharing one module global removes the collision between a callee's frame and its caller's,
            # but on its own the bump only ever grows -- nothing ever lowered it back -- so a loop that called a
            # function 40000 times walked the pointer off the end of the 1MB heap and trapped with "out of bounds memory
            # access". A callee restores the value it was given, so each frame is released when its call returns and
            # recursion nests instead of accumulating. The caller's frame sits below the saved pointer, so it is
            # untouched.
            if ( !$is_entry && $ir_func->blocks->[0] == $block ) {
                $mbb->add_instruction( $self->_wasm_push_global( '%heap_ptr', 'heap_ptr: save incoming' ) );
                $mbb->add_instruction( $self->_wasm_set_vreg( '%__heap_save', 'heap_ptr: save incoming', Brocken::Lindsay::IR::Type::ptr() ) );
            }
            if ( $ir_func->blocks->[0] != $block ) {
                $mbb->add_instruction(
                    Brocken::Jenny::MIR::MachineInstruction->new(
                        opcode   => 'label',
                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'label', value => $block->name ) ],
                        comment  => 'block: ' . $block->name
                    )
                );
            }
            for my $inst ( $block->instructions->@* ) {
                my $before_mir = scalar $mbb->instructions->@*;
                my $opcode     = $inst->opcode;

                # Shared-memory threads reuse the isolate IR shapes, so ThreadCreate/ThreadJoin would otherwise fall
                # through to the isolate stubs below and silently pretend to work on Wasm. The lifecycle and atomic IR
                # classes have no Wasm shared-memory lowering either. Reject the whole shared-memory domain before any
                # stub is emitted; the source front end already rejects the intrinsics, but IR can also arrive from a
                # builder or another lowering pass. Existing isolate diagnostics and lowering stay untouched.
                if ( $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadCreate') ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadJoin')  ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadDetach') ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadId')    ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadYield') ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadSleep') ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadIsAlive') ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::AtomicOp') ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::MutexOp') ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::CondvarOp') ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::RwLockOp') ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::BarrierOp') ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::OnceOp') ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::SemaphoreOp') ) {
                    $self->_reject_wasm_thread($inst);
                }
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
                    if (
                        $inst->type                &&
                        $inst->type->kind eq 'int' &&
                        $inst->type->bits == 128   &&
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
                        if ( $opcode eq 'shl' || $opcode eq 'lshr' || $opcode eq 'ashr' ) {
                            my ( $lo_lhs, $hi_lhs ) = $self->_split_i128($lhs);
                            my ( $lo_dst, $hi_dst ) = $self->_split_i128($inst);
                            my $lo_tmp = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_t',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            if ( $rhs->isa('Brocken::Lindsay::IR::Constant') ) {
                                my $amt = $rhs->value;
                                if ( $amt == 0 ) {
                                    $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'local_set',
                                            operands => [$lo_dst],
                                            comment  => 'store lo'
                                        )
                                    );
                                    $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new(
                                            opcode   => 'local_set',
                                            operands => [$hi_dst],
                                            comment  => 'store hi'
                                        )
                                    );
                                }
                                elsif ( $opcode eq 'shl' ) {
                                    if ( $amt < 64 ) {
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $amt ) ],
                                                comment  => 'amt ' . $amt
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shl',
                                                operands => [],
                                                comment  => 'lo<<' . $amt
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_dst],
                                                comment  => 'store lo'
                                            )
                                        );
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 64 - $amt ) ],
                                                comment  => 'amt ' . ( 64 - $amt )
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shr_u',
                                                operands => [],
                                                comment  => 'carry>>' . ( 64 - $amt )
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_tmp],
                                                comment  => 'save carry'
                                            )
                                        );
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $amt ) ],
                                                comment  => 'amt ' . $amt
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shl',
                                                operands => [],
                                                comment  => 'hi<<' . $amt
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_get',
                                                operands => [$lo_tmp],
                                                comment  => 'push carry'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_or',
                                                operands => [],
                                                comment  => 'hi|=carry'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$hi_dst],
                                                comment  => 'store hi'
                                            )
                                        );
                                    }
                                    elsif ( $amt == 64 ) {
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$hi_dst],
                                                comment  => 'store hi=lo'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                                comment  => '0'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_dst],
                                                comment  => 'store lo=0'
                                            )
                                        );
                                    }
                                    elsif ( $amt < 128 ) {
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $amt - 64 ) ],
                                                comment  => 'amt ' . ( $amt - 64 )
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shl',
                                                operands => [],
                                                comment  => 'hi<<' . ( $amt - 64 )
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$hi_dst],
                                                comment  => 'store hi'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                                comment  => '0'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_dst],
                                                comment  => 'store lo=0'
                                            )
                                        );
                                    }
                                    else {
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                                comment  => '0'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_dst],
                                                comment  => 'store lo=0'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                                comment  => '0'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$hi_dst],
                                                comment  => 'store hi=0'
                                            )
                                        );
                                    }
                                }
                                elsif ( $opcode eq 'lshr' ) {
                                    if ( $amt < 64 ) {
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $amt ) ],
                                                comment  => 'amt ' . $amt
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shr_u',
                                                operands => [],
                                                comment  => 'hi>>' . $amt
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$hi_dst],
                                                comment  => 'store hi'
                                            )
                                        );
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 64 - $amt ) ],
                                                comment  => 'amt ' . ( 64 - $amt )
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shl',
                                                operands => [],
                                                comment  => 'carry<<' . ( 64 - $amt )
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_tmp],
                                                comment  => 'save carry'
                                            )
                                        );
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $amt ) ],
                                                comment  => 'amt ' . $amt
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shr_u',
                                                operands => [],
                                                comment  => 'lo>>' . $amt
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_get',
                                                operands => [$lo_tmp],
                                                comment  => 'push carry'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_or',
                                                operands => [],
                                                comment  => 'lo|=carry'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_dst],
                                                comment  => 'store lo'
                                            )
                                        );
                                    }
                                    elsif ( $amt == 64 ) {
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_dst],
                                                comment  => 'store lo=hi'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                                comment  => '0'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$hi_dst],
                                                comment  => 'store hi=0'
                                            )
                                        );
                                    }
                                    elsif ( $amt < 128 ) {
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $amt - 64 ) ],
                                                comment  => 'amt ' . ( $amt - 64 )
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shr_u',
                                                operands => [],
                                                comment  => 'lo>>' . ( $amt - 64 )
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_dst],
                                                comment  => 'store lo'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                                comment  => '0'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$hi_dst],
                                                comment  => 'store hi=0'
                                            )
                                        );
                                    }
                                    else {
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                                comment  => '0'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_dst],
                                                comment  => 'store lo=0'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                                comment  => '0'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$hi_dst],
                                                comment  => 'store hi=0'
                                            )
                                        );
                                    }
                                }
                                else {
                                    if ( $amt < 64 ) {
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $amt ) ],
                                                comment  => 'amt ' . $amt
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shr_s',
                                                operands => [],
                                                comment  => 'hi>>' . $amt
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$hi_dst],
                                                comment  => 'store hi'
                                            )
                                        );
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 64 - $amt ) ],
                                                comment  => 'amt ' . ( 64 - $amt )
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shl',
                                                operands => [],
                                                comment  => 'carry<<' . ( 64 - $amt )
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_tmp],
                                                comment  => 'save carry'
                                            )
                                        );
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $amt ) ],
                                                comment  => 'amt ' . $amt
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shr_u',
                                                operands => [],
                                                comment  => 'lo>>' . $amt
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_get',
                                                operands => [$lo_tmp],
                                                comment  => 'push carry'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_or',
                                                operands => [],
                                                comment  => 'lo|=carry'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_dst],
                                                comment  => 'store lo'
                                            )
                                        );
                                    }
                                    elsif ( $amt == 64 ) {
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_dst],
                                                comment  => 'store lo=hi'
                                            )
                                        );
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 63 ) ],
                                                comment  => '63'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shr_s',
                                                operands => [],
                                                comment  => 'sign extend'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$hi_dst],
                                                comment  => 'store hi sign'
                                            )
                                        );
                                    }
                                    elsif ( $amt < 128 ) {
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $amt - 64 ) ],
                                                comment  => 'amt ' . ( $amt - 64 )
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shr_s',
                                                operands => [],
                                                comment  => 'lo>>' . ( $amt - 64 )
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_dst],
                                                comment  => 'store lo'
                                            )
                                        );
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 63 ) ],
                                                comment  => '63'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_shr_s',
                                                operands => [],
                                                comment  => 'sign extend'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$hi_dst],
                                                comment  => 'store hi sign'
                                            )
                                        );
                                    }
                                    else {
                                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'i64_const',
                                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 63 ) ],
                                                comment  => '63'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shr_s', operands => [], comment => 'sign' )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_tmp],
                                                comment  => 'save sign'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_get',
                                                operands => [$lo_tmp],
                                                comment  => 'push sign'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$lo_dst],
                                                comment  => 'store lo'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_get',
                                                operands => [$lo_tmp],
                                                comment  => 'push sign'
                                            )
                                        );
                                        $mbb->add_instruction(
                                            Brocken::Jenny::MIR::MachineInstruction->new(
                                                opcode   => 'local_set',
                                                operands => [$hi_dst],
                                                comment  => 'store hi'
                                            )
                                        );
                                    }
                                }
                            }
                            else {
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_set',
                                        operands => [$lo_dst],
                                        comment  => 'store lo'
                                    )
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_set',
                                        operands => [$hi_dst],
                                        comment  => 'store hi'
                                    )
                                );
                            }
                        }
                        elsif ( $opcode eq 'mul' ) {
                            my ( $lo_lhs, $hi_lhs ) = $self->_split_i128($lhs);
                            my ( $lo_rhs, $hi_rhs ) = $self->_split_i128($rhs);
                            my ( $lo_dst, $hi_dst ) = $self->_split_i128($inst);
                            my $al = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_al',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $ah = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_ah',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $bl = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_bl',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $bh = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_bh',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $p0 = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_p0',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $p1 = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_p1',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $p2 = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_p2',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $p3 = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_p3',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $carry = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_carry',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );

                            # umulh(a_lo, b_lo) via 32-bit schoolbook decomposition
                            # al = a_lo & 0xFFFFFFFF
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0xFFFFFFFF ) ],
                                    comment  => 'mask'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_and', operands => [], comment => 'al' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$al], comment => 'save al' ) );

                            # ah = a_lo >> 32
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 32 ) ],
                                    comment  => '32'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shr_u', operands => [], comment => 'ah' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$ah], comment => 'save ah' ) );

                            # bl = b_lo & 0xFFFFFFFF
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'lo_rhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0xFFFFFFFF ) ],
                                    comment  => 'mask'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_and', operands => [], comment => 'bl' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$bl], comment => 'save bl' ) );

                            # bh = b_lo >> 32
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'lo_rhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 32 ) ],
                                    comment  => '32'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shr_u', operands => [], comment => 'bh' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$bh], comment => 'save bh' ) );

                            # p0 = al * bl
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$al], comment => 'al' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$bl], comment => 'bl' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_mul', operands => [], comment => 'p0' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$p0], comment => 'save p0' ) );

                            # p1 = al * bh
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$al], comment => 'al' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$bh], comment => 'bh' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_mul', operands => [], comment => 'p1' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$p1], comment => 'save p1' ) );

                            # p2 = ah * bl
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$ah], comment => 'ah' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$bl], comment => 'bl' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_mul', operands => [], comment => 'p2' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$p2], comment => 'save p2' ) );

                            # p3 = ah * bh
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$ah], comment => 'ah' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$bh], comment => 'bh' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_mul', operands => [], comment => 'p3' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$p3], comment => 'save p3' ) );

                            # carry = (p0>>32) + (p1&0xFFFFFFFF) + (p2&0xFFFFFFFF)
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$p0], comment => 'p0' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 32 ) ],
                                    comment  => '32'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shr_u', operands => [], comment => '>>32' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$p1], comment => 'p1' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0xFFFFFFFF ) ],
                                    comment  => 'mask'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_and', operands => [], comment => '&mask' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => '+' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$p2], comment => 'p2' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0xFFFFFFFF ) ],
                                    comment  => 'mask'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_and', operands => [], comment => '&mask' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'carry0' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$carry], comment => 'save carry0' )
                            );

                            # carry = carry0 >> 32  (carry1)
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$carry], comment => 'carry0' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 32 ) ],
                                    comment  => '32'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shr_u', operands => [], comment => 'carry1' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$carry], comment => 'save carry1' )
                            );

                            # hi_dst = (p1>>32) + (p2>>32) + p3 + carry1  (= umulh(a_lo,b_lo))
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$p1], comment => 'p1' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 32 ) ],
                                    comment  => '32'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shr_u', operands => [], comment => '>>32' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$p2], comment => 'p2' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 32 ) ],
                                    comment  => '32'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shr_u', operands => [], comment => '>>32' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => '+' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$p3], comment => 'p3' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => '+p3' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$carry], comment => 'carry1' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'umulh(a_lo,b_lo)' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$hi_dst],
                                    comment  => 'save hi (umulh)'
                                )
                            );

                            # lo_dst = a_lo * b_lo (low 64 bits)
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'lo_rhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_mul', operands => [], comment => 'lo = a_lo*b_lo' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$lo_dst], comment => 'save lo' ) );

                            # hi_dst += a_lo * b_hi
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $hi_rhs, 'hi_rhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_mul', operands => [], comment => 'a_lo*b_hi' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$hi_dst], comment => 'hi' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'hi += a_lo*b_hi' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$hi_dst], comment => 'save hi' ) );

                            # hi_dst += a_hi * b_lo
                            $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'lo_rhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_mul', operands => [], comment => 'a_hi*b_lo' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$hi_dst], comment => 'hi' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'hi += a_hi*b_lo' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$hi_dst], comment => 'save hi' ) );
                        }
                        elsif ( $opcode eq 'div' || $opcode eq 'rem' || $opcode eq 'udiv' || $opcode eq 'urem' ) {

                            # The shift-subtract loop below shifts and compares with i64_shr_u and i64_lt_u, so it is an
                            # unsigned algorithm and the abs prologue and sign epilogue are the only signedness in it. A
                            # u128 operand took both of them, so a dividend above 2^127 was divided by its magnitude.
                            my $is_signed = $opcode eq 'div' || $opcode eq 'rem';
                            my ( $lo_lhs, $hi_lhs ) = $self->_split_i128($lhs);
                            my ( $lo_rhs, $hi_rhs ) = $self->_split_i128($rhs);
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

                            # Q = 0, R = 0
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ]
                                )
                            );
                            $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$q_lo] ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ]
                                )
                            );
                            $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$q_hi] ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ]
                                )
                            );
                            $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$r_lo] ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ]
                                )
                            );
                            $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$r_hi] ) );
                            my $orig_lo_lhs = $lo_lhs;
                            my $orig_hi_lhs = $hi_lhs;
                            my $orig_lo_rhs = $lo_rhs;
                            my $orig_hi_rhs = $hi_rhs;

                            # signed i128 div/rem: materialize imm operands to virt_reg
                            if ( $lo_lhs->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_mlo',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$r] ) );
                                $lo_lhs = $r;
                            }
                            if ( $hi_lhs->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_mhi',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$r] ) );
                                $hi_lhs = $r;
                            }
                            if ( $lo_rhs->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_rmlo',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'lo_rhs' ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$r] ) );
                                $lo_rhs = $r;
                            }
                            if ( $hi_rhs->kind eq 'imm' ) {
                                my $r = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_rmhi',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_rhs, 'hi_rhs' ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$r] ) );
                                $hi_rhs = $r;
                            }

                            # end materialization
                            # signed i128 div/rem: abs inputs via xor+sub with sign mask
                            my $do_mask128 = sub ( $lo, $hi, $mask ) {
                                my $tmp = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_dmtmp',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                my $bor = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_dmbor',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo, 'lo' ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$mask] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_xor',   operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$tmp] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$tmp] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$mask] ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_lt_u', operands => [], comment => 'mask128 borrow' )
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_extend_i32_u', operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$bor] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$tmp] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$mask] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_sub',   operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$lo] ) );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi, 'hi' ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$mask] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_xor',   operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$mask] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_sub',   operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$bor] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_sub',   operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$hi] ) );
                            };
                            my ( $sign_d, $sign_v );
                            if ($is_signed) {
                                $sign_d = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_sgnd',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_const',
                                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 63 ) ]
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shr_s', operands => [], comment => 'i128 sign d' ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$sign_d] ) );
                                $do_mask128->( $lo_lhs, $hi_lhs, $sign_d );
                                $sign_v = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_signv',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_rhs, 'hi_rhs' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_const',
                                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 63 ) ]
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shr_s', operands => [], comment => 'i128 sign v' ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$sign_v] ) );
                                $do_mask128->( $lo_rhs, $hi_rhs, $sign_v );
                            }

                            # end input abs
                            for my $ii ( reverse 0 .. 127 ) {
                                my $val   = $ii >= 64 ? $hi_lhs  : $lo_lhs;
                                my $shift = $ii >= 64 ? $ii - 64 : $ii;

                                # bit = (val >> $shift) & 1
                                $mbb->add_instruction( $self->_wasm_push_opnd( $val, "bit$ii" ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_const',
                                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $shift ) ]
                                    )
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shr_u', operands => [] ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_const',
                                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 1 ) ]
                                    )
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_and', operands => [] ) );
                                my $bit = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . "_b$ii",
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$bit] ) );

                                # carry = r_lo >> 63
                                $mbb->add_instruction( $self->_wasm_push_opnd( $r_lo, 'r_lo' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_const',
                                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 63 ) ]
                                    )
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shr_u', operands => [] ) );
                                my $carry = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . "_c$ii",
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$carry] ) );

                                # r_lo = (r_lo << 1) | bit
                                $mbb->add_instruction( $self->_wasm_push_opnd( $r_lo, 'r_lo' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_const',
                                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 1 ) ]
                                    )
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shl',   operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$bit] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_or',    operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$r_lo] ) );

                                # r_hi = (r_hi << 1) | carry
                                $mbb->add_instruction( $self->_wasm_push_opnd( $r_hi, 'r_hi' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_const',
                                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 1 ) ]
                                    )
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_shl',   operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$carry] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_or',    operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$r_hi] ) );

                                # Compare R >= D
                                # cond_hi_gt = r_hi > d_hi
                                $mbb->add_instruction( $self->_wasm_push_opnd( $r_hi,   'r_hi' ) );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_rhs, 'd_hi' ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_gt_u', operands => [] ) );
                                my $cond_hi_gt = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . "_hgt$ii",
                                    type  => Brocken::Lindsay::IR::Type::i32()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$cond_hi_gt] ) );

                                # cond_hi_eq = r_hi == d_hi
                                $mbb->add_instruction( $self->_wasm_push_opnd( $r_hi,   'r_hi' ) );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_rhs, 'd_hi' ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_eq', operands => [] ) );
                                my $cond_hi_eq = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . "_heq$ii",
                                    type  => Brocken::Lindsay::IR::Type::i32()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$cond_hi_eq] ) );

                                # cond_lo_ge = !(r_lo < d_lo)
                                $mbb->add_instruction( $self->_wasm_push_opnd( $r_lo,   'r_lo' ) );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'd_lo' ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_lt_u', operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i32_eqz',  operands => [] ) );
                                my $cond_lo_ge = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . "_lge$ii",
                                    type  => Brocken::Lindsay::IR::Type::i32()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$cond_lo_ge] ) );

                                # cond = cond_hi_gt | (cond_hi_eq & cond_lo_ge)
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$cond_hi_eq] ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$cond_lo_ge] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i32_and', operands => [] ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$cond_hi_gt] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i32_or',           operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_extend_i32_u', operands => [] ) );
                                my $cond = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . "_cond$ii",
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$cond] ) );

                                # neg_cond = -cond = 0 - cond
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_const',
                                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ]
                                    )
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$cond] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_sub',   operands => [] ) );
                                my $neg_cond = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . "_neg$ii",
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$neg_cond] ) );

                                # masked_d_lo = d_lo & neg_cond
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'd_lo' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$neg_cond] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_and', operands => [] ) );
                                my $masked_d_lo = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . "_mdl$ii",
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$masked_d_lo] ) );

                                # borrow = r_lo < masked_d_lo
                                $mbb->add_instruction( $self->_wasm_push_opnd( $r_lo, 'r_lo' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$masked_d_lo] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_lt_u', operands => [] ) );
                                my $borrow = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . "_bor$ii",
                                    type  => Brocken::Lindsay::IR::Type::i32()
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$borrow] ) );

                                # r_lo -= masked_d_lo
                                $mbb->add_instruction( $self->_wasm_push_opnd( $r_lo, 'r_lo' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$masked_d_lo] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_sub',   operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$r_lo] ) );

                                # masked_d_hi = d_hi & neg_cond
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_rhs, 'd_hi' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$neg_cond] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_and', operands => [] ) );
                                my $masked_d_hi = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . "_mdh$ii",
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$masked_d_hi] ) );

                                # r_hi -= masked_d_hi + borrow
                                $mbb->add_instruction( $self->_wasm_push_opnd( $r_hi, 'r_hi' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$masked_d_hi] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$borrow] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_extend_i32_u', operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add',          operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_sub',          operands => [] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$r_hi] ) );

                                # Q_bit = (1 << ($ii % 64)) & neg_cond
                                my $qbit_val = 1 << ( $ii % 64 );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_const',
                                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $qbit_val ) ]
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$neg_cond] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_and', operands => [] ) );
                                my $qbit = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . "_qb$ii",
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$qbit] ) );
                                if ( $ii >= 64 ) {
                                    $mbb->add_instruction( $self->_wasm_push_opnd( $q_hi, 'q_hi' ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$qbit] ) );
                                    $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_or', operands => [] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$q_hi] ) );
                                }
                                else {
                                    $mbb->add_instruction( $self->_wasm_push_opnd( $q_lo, 'q_lo' ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$qbit] ) );
                                    $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_or', operands => [] ) );
                                    $mbb->add_instruction(
                                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$q_lo] ) );
                                }
                            }

                            # signed i128 div/rem: apply sign to quotient and remainder
                            # sign_d and sign_v are already 0/-1 masks from i64_shr_s
                            my $sign_q;
                            if ($is_signed) {
                                $sign_q = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_sgnq',
                                    type  => Brocken::Lindsay::IR::Type::i64()
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$sign_d] ) );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$sign_v] ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_xor',
                                        operands => [],
                                        comment  => 'i128 q sign = d ^ v'
                                    )
                                );
                                $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$sign_q] ) );
                                $do_mask128->( $q_lo, $q_hi, $sign_q );
                                $do_mask128->( $r_lo, $r_hi, $sign_d );
                            }

                            # end signed handling
                            my $is_div = $opcode eq 'div' || $opcode eq 'udiv';
                            my $out_lo = $is_div ? $q_lo : $r_lo;
                            my $out_hi = $is_div ? $q_hi : $r_hi;
                            $mbb->add_instruction( $self->_wasm_push_opnd( $out_lo, 'out_lo' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$lo_dst],
                                    comment  => 'i128 div store lo'
                                )
                            );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $out_hi, 'out_hi' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$hi_dst],
                                    comment  => 'i128 div store hi'
                                )
                            );
                        }
                        elsif ( $opcode eq 'min' || $opcode eq 'max' ) {
                            my ( $lo_lhs, $hi_lhs ) = $self->_split_i128($lhs);
                            my ( $lo_rhs, $hi_rhs ) = $self->_split_i128($rhs);
                            my ( $lo_dst, $hi_dst ) = $self->_split_i128($inst);
                            my $mask_tmp = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_mask',
                                type  => Brocken::Lindsay::IR::Type::i32()
                            );
                            my $tmp_lhs_lo = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_llo',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $tmp_lhs_hi = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_lhi',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $tmp_rhs_lo = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_rlo',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );
                            my $tmp_rhs_hi = Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'virt_reg',
                                value => $inst->name . '_rhi',
                                type  => Brocken::Lindsay::IR::Type::i64()
                            );

                            # Save operands to locals
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'i128 minmax lo_lhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$tmp_lhs_lo],
                                    comment  => 'i128 minmax save lo_lhs'
                                )
                            );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'i128 minmax hi_lhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$tmp_lhs_hi],
                                    comment  => 'i128 minmax save hi_lhs'
                                )
                            );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'i128 minmax lo_rhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$tmp_rhs_lo],
                                    comment  => 'i128 minmax save lo_rhs'
                                )
                            );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $hi_rhs, 'i128 minmax hi_rhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$tmp_rhs_hi],
                                    comment  => 'i128 minmax save hi_rhs'
                                )
                            );

                            # Compute mask: hi_lt | (hi_eq & lo_lt)
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$tmp_lhs_hi],
                                    comment  => 'i128 minmax lhs_hi'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$tmp_rhs_hi],
                                    comment  => 'i128 minmax rhs_hi'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_lt_s', operands => [], comment => 'i128 minmax hi_lt' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$tmp_lhs_hi],
                                    comment  => 'i128 minmax lhs_hi'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$tmp_rhs_hi],
                                    comment  => 'i128 minmax rhs_hi'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_eq', operands => [], comment => 'i128 minmax hi_eq' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$tmp_lhs_lo],
                                    comment  => 'i128 minmax lhs_lo'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$tmp_rhs_lo],
                                    comment  => 'i128 minmax rhs_lo'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_lt_u', operands => [], comment => 'i128 minmax lo_lt' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i32_and',
                                    operands => [],
                                    comment  => 'i128 minmax hi_eq&lo_lt'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i32_or', operands => [], comment => 'i128 minmax mask' ) );

                            if ( $opcode eq 'max' ) {
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i32_eqz',
                                        operands => [],
                                        comment  => 'i128 max invert mask'
                                    )
                                );
                            }

                            # Extend mask to i64 for AND with i64 values
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_extend_i32_u',
                                    operands => [],
                                    comment  => 'i128 minmax mask extend'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$mask_tmp],
                                    comment  => 'i128 minmax save mask64'
                                )
                            );

                            # lo_dst = ((lo_lhs XOR lo_rhs) AND mask) XOR lo_rhs
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$tmp_lhs_lo],
                                    comment  => 'i128 minmax lhs_lo'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$tmp_rhs_lo],
                                    comment  => 'i128 minmax rhs_lo'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_xor', operands => [], comment => 'i128 minmax lo xor' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$mask_tmp],
                                    comment  => 'i128 minmax mask'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_and', operands => [], comment => 'i128 minmax lo and' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$tmp_rhs_lo],
                                    comment  => 'i128 minmax rhs_lo'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_xor', operands => [], comment => 'i128 minmax lo sel' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$lo_dst],
                                    comment  => 'i128 minmax store lo'
                                )
                            );

                            # hi_dst = ((hi_lhs XOR hi_rhs) AND mask) XOR hi_rhs
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$tmp_lhs_hi],
                                    comment  => 'i128 minmax lhs_hi'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$tmp_rhs_hi],
                                    comment  => 'i128 minmax rhs_hi'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_xor', operands => [], comment => 'i128 minmax hi xor' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$mask_tmp],
                                    comment  => 'i128 minmax mask'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_and', operands => [], comment => 'i128 minmax hi and' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$tmp_rhs_hi],
                                    comment  => 'i128 minmax rhs_hi'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_xor', operands => [], comment => 'i128 minmax hi sel' )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$hi_dst],
                                    comment  => 'i128 minmax store hi'
                                )
                            );
                        }
                        else {
                            my ( $lo_lhs, $hi_lhs ) = $self->_split_i128($lhs);
                            my ( $lo_rhs, $hi_rhs ) = $self->_split_i128($rhs);
                            my ( $lo_dst, $hi_dst ) = $self->_split_i128($inst);
                            if ( $opcode eq 'add' ) {
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'lo_rhs' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'lo add' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_set',
                                        operands => [$lo_dst],
                                        comment  => 'store lo'
                                    )
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_get',
                                        operands => [$lo_dst],
                                        comment  => 'push lo_dst'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_gt_u', operands => [], comment => 'carry' ) );
                                my $carry = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_carry',
                                    type  => Brocken::Lindsay::IR::Type::i32()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_set',
                                        operands => [$carry],
                                        comment  => 'save carry'
                                    )
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_rhs, 'hi_rhs' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'hi add' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_get',
                                        operands => [$carry],
                                        comment  => 'push carry'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_extend_i32_u',
                                        operands => [],
                                        comment  => 'carry i32->i64'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'hi add carry' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_set',
                                        operands => [$hi_dst],
                                        comment  => 'store hi'
                                    )
                                );
                            }
                            elsif ( $opcode eq 'sub' ) {
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'lo_rhs' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_sub', operands => [], comment => 'lo sub' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_set',
                                        operands => [$lo_dst],
                                        comment  => 'store lo'
                                    )
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'lo_rhs' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_lt_u', operands => [], comment => 'borrow' ) );
                                my $borrow = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name . '_carry',
                                    type  => Brocken::Lindsay::IR::Type::i32()
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_set',
                                        operands => [$borrow],
                                        comment  => 'save borrow'
                                    )
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_rhs, 'hi_rhs' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_sub', operands => [], comment => 'hi sub' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_get',
                                        operands => [$borrow],
                                        comment  => 'push borrow'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_extend_i32_u',
                                        operands => [],
                                        comment  => 'borrow i32->i64'
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_sub', operands => [], comment => 'hi sub borrow' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_set',
                                        operands => [$hi_dst],
                                        comment  => 'store hi'
                                    )
                                );
                            }
                            else {
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'lo_lhs' ) );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'lo_rhs' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => "i64_$opcode", operands => [], comment => "lo $opcode" )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_set',
                                        operands => [$lo_dst],
                                        comment  => 'store lo'
                                    )
                                );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'hi_lhs' ) );
                                $mbb->add_instruction( $self->_wasm_push_opnd( $hi_rhs, 'hi_rhs' ) );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => "i64_$opcode", operands => [], comment => "hi $opcode" )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_set',
                                        operands => [$hi_dst],
                                        comment  => 'store hi'
                                    )
                                );
                            }
                        }
                    }
                    else {
                        my $p;
                        if ( $inst->type && $inst->type->kind eq 'float' ) {
                            $p = $inst->type->bits >= 64 ? 'f64' : 'f32';
                        }
                        else {
                            my $bits = $self->_scalar_bits( $inst->type ) || 32;
                            $p = $bits >= 64 ? 'i64' : 'i32';
                        }
                        if ( ( $opcode eq 'min' || $opcode eq 'max' ) && $p =~ /^i/ ) {

                            # WebAssembly has no integer min/max opcode -- only the float ones exist -- so select the
                            # operand with a signed comparison plus `select`: stack lhs, rhs, (lhs<rhs) for min.
                            my $lt = $p eq 'i64' ? Brocken::Lindsay::IR::Type::i64() : Brocken::Lindsay::IR::Type::i32();
                            my $ta = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '_ma', type => $lt );
                            my $tb = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name . '_mb', type => $lt );
                            $mbb->add_instruction( $self->_wasm_push( $lhs, 'minmax lhs' ) );
                            $self->_wasm_fit( $mbb, $lhs, $p );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$ta],
                                    comment  => 'minmax save lhs'
                                )
                            );
                            $mbb->add_instruction( $self->_wasm_push( $rhs, 'minmax rhs' ) );
                            $self->_wasm_fit( $mbb, $rhs, $p );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$tb],
                                    comment  => 'minmax save rhs'
                                )
                            );

                            for ( 1 .. 2 ) {
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$ta], comment => 'minmax lhs' )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$tb], comment => 'minmax rhs' )
                                );
                            }
                            my $cmp = $opcode eq 'min' ? "${p}_lt_s" : "${p}_gt_s";
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => $cmp, operands => [], comment => "$opcode cmp" ) );
                            $mbb->add_instruction( $self->_wasm_select( $inst->type, $opcode ) );
                        }
                        else {
                            $mbb->add_instruction( $self->_wasm_push( $lhs, 'LHS' ) );
                            $self->_wasm_fit( $mbb, $lhs, $p );
                            $mbb->add_instruction( $self->_wasm_push( $rhs, 'RHS' ) );
                            $self->_wasm_fit( $mbb, $rhs, $p );

                            # Arithmetic/bitwise op (consumes 2, produces 1 on stack)
                            #
                            # `div` and `rem` are the signed operations and have to pick the signed opcode. They used to
                            # map to the unsigned one, which agreed with the signed answer for every positive operand and
                            # disagreed for every negative
                            # one: `i64 -20 / 3` came out as a quotient of two's complement bits. Only the signedness of
                            # the operands separates the two, so a positive-operand test cannot see the difference.
                            #
                            # Wasm has no float remainder and no float bitwise or shift instruction, and the integer ones
                            # cannot be applied to a float operand as-is.
                            #
                            # A float never arrives here from the frontend: `lower_binop` truncates one toward zero before
                            # an integer-only operator applies, so this target is handed an integer operation. The guard
                            # stays for IR that reaches the backend by another route, and to refuse by name rather than map
                            # onto an opcode like "f32_rem_u", which could never encode.
                            if ( $p =~ /^f/ && $opcode =~ /\A(?:rem|urem|and|or|xor|shl|lshr|ashr)\z/ ) {
                                die "Wasm has no $opcode for $p; float bitwise, shift and remainder " . "are not implemented on this target\n";
                            }
                            my %map = (
                                add  => "${p}_add",
                                sub  => "${p}_sub",
                                mul  => "${p}_mul",
                                div  => $p =~ /^f/ ? "${p}_div" : "${p}_div_s",
                                rem  => "${p}_rem_s",
                                udiv => "${p}_div_u",
                                urem => "${p}_rem_u",
                                and  => "${p}_and",
                                or   => "${p}_or",
                                xor  => "${p}_xor",
                                shl  => "${p}_shl",
                                lshr => "${p}_shr_u",
                                ashr => "${p}_shr_s",
                                min  => "${p}_min",
                                max  => "${p}_max"
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => $map{$opcode}, operands => [], comment => $opcode ) );
                        }

                        # Store result from stack to a local
                        my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'local_set',
                                operands => [$dst],
                                comment  => 'store ' . $inst->name
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Zext') ) {
                    my ($val)    = $inst->operands->@*;
                    my $src_bits = $self->_scalar_bits( $val->type )  || 32;
                    my $dst_bits = $self->_scalar_bits( $inst->type ) || 64;
                    my $dst      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    $mbb->add_instruction( $self->_wasm_push( $val, 'zext val' ) );
                    if ( $dst_bits > 32 && $src_bits <= 32 ) {

                        # A narrow source arrives as an i32, and zero-extending it is the whole of what a zext asks for.
                        # Widening it into the i64 the destination holds is that same extension.
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_extend_i32_u', operands => [], comment => 'zext widen' ) );
                    }
                    elsif ( $src_bits < $dst_bits ) {
                        my $mask = ( 1 << $src_bits ) - 1;
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'i64_const',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $mask ) ],
                                comment  => 'mask'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_and', operands => [], comment => 'zext' ) );
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$dst], comment => 'store ' . $inst->name )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::SIToFP') ) {
                    my ($val) = $inst->operands->@*;
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    if ( $val->type && $val->type->bits == 128 && !$val->isa('Brocken::Lindsay::IR::Constant') ) {
                        my ( $lo_src, $hi_src ) = $self->_split_i128($val);
                        $mbb->add_instruction( $self->_wasm_push_opnd( $lo_src, 'sitofp lo' ) );
                    }
                    else {
                        $mbb->add_instruction( $self->_wasm_push( $val, 'sitofp val' ) );
                    }
                    my $sitofp_op = $self->_sitofp_opcode( $val->type, $inst->type );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => $sitofp_op, operands => [], comment => 'sitofp' ) );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$dst], comment => 'store ' . $inst->name )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FPToSI') ) {
                    my ($val) = $inst->operands->@*;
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
                        my $fptosi_op = $self->_fptosi_opcode( $val->type, $inst->type );
                        $mbb->add_instruction( $self->_wasm_push( $val, 'fptosi val' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => $fptosi_op, operands => [], comment => 'fptosi' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'local_set',
                                operands => [$lo],
                                comment  => 'store ' . $inst->name . '_lo'
                            )
                        );
                        if ( $inst->type->is_signed ) {
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo, 'fptosi hi' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 63 ) ],
                                    comment  => 'shift 63'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_shr_s',
                                    operands => [],
                                    comment  => 'fptosi hi = sign-ext'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$hi],
                                    comment  => 'store ' . $inst->name . '_hi'
                                )
                            );
                        }
                        else {
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                    comment  => 'hi = 0'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$hi],
                                    comment  => 'store ' . $inst->name . '_hi'
                                )
                            );
                        }
                    }
                    else {
                        my $dst       = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        my $fptosi_op = $self->_fptosi_opcode( $val->type, $inst->type );
                        $mbb->add_instruction( $self->_wasm_push( $val, 'fptosi val' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => $fptosi_op, operands => [], comment => 'fptosi' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'local_set',
                                operands => [$dst],
                                comment  => 'store ' . $inst->name
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Sext') ) {
                    my ($val)    = $inst->operands->@*;
                    my $src_bits = $val->type ? $val->type->bits : 64;
                    my $dst_bits = $self->_scalar_bits( $inst->type ) || 64;
                    my $dst      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    $mbb->add_instruction( $self->_wasm_push( $val, 'sext val' ) );

                    # Wasm sign-extends from i32 and from i64 only, and `extend_i32_s` reads bit 31, so a narrower
                    # source is moved into place by hand: mask it to its own width, shift up until the sign bit reaches
                    # the top of the word, then shift back down with an arithmetic shift, which is what replicates the
                    # sign into the bits above.
                    #
                    # Shifting up and stopping left the value sitting in the high bits with the low bits clear, so `my
                    # i32 $k = 7; my i8 $j = $k;` read back 0 -- the narrowing was fine and the comparison promoting the
                    # i8 back to i64 was what broke. Wasm has no 8- or 16-bit locals, so every narrow signed value comes
                    # through here and this was wrong for all of them.
                    if ( $dst_bits > 32 && $src_bits <= 32 ) {

                        # The value is on the stack as an i32, so widen it before the 64-bit shifts below.
                        # Zero-extending is right even for a
                        # negative one: the mask keeps the low $src_bits and the shift back down is what puts the sign
                        # in.
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_extend_i32_u', operands => [], comment => 'sext widen' ) );
                    }
                    if ( $src_bits < $dst_bits ) {
                        my $p    = $dst_bits > 32 ? 'i64' : 'i32';
                        my $move = $dst_bits - $src_bits;

                        # Mask to the source width, shift the sign bit up to the top of the word, then shift back down.
                        # Each shift pushes its own amount, so the mask has to be the first thing on the stack.
                        my @steps = (
                            [ "${p}_const", ( 1 << $src_bits ) - 1 ],
                            [ "${p}_and",   undef ],
                            [ "${p}_const", $move ],
                            [ "${p}_shl",   undef ],
                            [ "${p}_const", $move ],
                            [ "${p}_shr_s", undef ]
                        );
                        for my $step (@steps) {
                            my ( $op, $imm ) = @$step;
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => $op,
                                    operands => ( defined $imm ? [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $imm ) ] : [] ),
                                    comment  => 'sext'
                                )
                            );
                        }
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$dst], comment => 'store ' . $inst->name )
                    );
                }
                elsif ( $opcode eq 'neg' || $opcode eq 'abs' || $opcode eq 'sqrt' ) {
                    my ($val) = $inst->operands->@*;
                    my $kind = $inst->type ? $inst->type->kind : '';
                    my $wide_result = 0;
                    if ( $kind eq 'float' ) {
                        my $p = $inst->type->bits >= 64 ? 'f64' : 'f32';
                        $mbb->add_instruction( $self->_wasm_push( $val, 'unop: val' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => "${p}_${opcode}", operands => [], comment => $opcode ) );
                    }
                    elsif ( $opcode eq 'neg' && $kind eq 'int' && $inst->type->bits == 128 ) {

                        # A 128-bit negation is a two-word two's-complement subtract. The low word borrows whenever it is
                        # nonzero; that borrow has to come out of the high word as well. Emitting one `i64.sub` and storing
                        # a single local left every consumer of `%name_lo`/`%name_hi` reading the old (or undefined) halves.
                        my ( $lo_src, $hi_src ) = $self->_split_i128($val);
                        my ( $lo_dst, $hi_dst ) = $self->_split_i128($inst);
                        my $zero = Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 );
                        $mbb->add_instruction( $self->_wasm_push_opnd( $zero, 'neg zero lo' ) );
                        $mbb->add_instruction( $self->_wasm_push_opnd( $lo_src, 'neg lo_src' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_sub', operands => [], comment => 'neg lo' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'local_set',
                                operands => [$lo_dst],
                                comment  => 'store neg lo'
                            )
                        );
                        $mbb->add_instruction( $self->_wasm_push_opnd( $zero, 'neg zero borrow' ) );
                        $mbb->add_instruction( $self->_wasm_push_opnd( $lo_src, 'neg borrow src' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_lt_u', operands => [], comment => 'neg borrow' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'i64_extend_i32_u',
                                operands => [],
                                comment  => 'neg borrow i32->i64'
                            )
                        );
                        my $borrow = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_borrow',
                            type  => Brocken::Lindsay::IR::Type::i64()
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'local_set',
                                operands => [$borrow],
                                comment  => 'save neg borrow'
                            )
                        );
                        $mbb->add_instruction( $self->_wasm_push_opnd( $zero, 'neg zero hi' ) );
                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_src, 'neg hi_src' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_sub', operands => [], comment => 'neg hi' ) );
                        $mbb->add_instruction( $self->_wasm_push_opnd( $borrow, 'neg borrow' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_sub', operands => [], comment => 'neg hi borrow' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'local_set',
                                operands => [$hi_dst],
                                comment  => 'store neg hi'
                            )
                        );
                        $wide_result = 1;
                    }
                    elsif ( $opcode eq 'neg' ) {

                        # Wasm has no integer negate, so subtract from zero.
                        my $p = $inst->type && $inst->type->bits > 32 ? 'i64' : 'i32';
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => "${p}_const",
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                comment  => 'neg zero'
                            )
                        );
                        $mbb->add_instruction( $self->_wasm_push( $val, 'unop: val' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => "${p}_sub", operands => [], comment => 'neg' ) );
                    }
                    elsif ( $opcode eq 'abs' ) {

                        # Branchless (x ^ mask) - mask, where mask is all ones when x is negative.
                        my $p     = $inst->type && $inst->type->bits > 32 ? 'i64' : 'i32';
                        my $shift = $p eq 'i64'                           ? 63    : 31;
                        my $mask  = $inst->name . '_absmask';
                        $mbb->add_instruction( $self->_wasm_push( $val, 'unop: val' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => "${p}_const",
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $shift ) ],
                                comment  => 'abs shift'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => "${p}_shr_s", operands => [], comment => 'abs mask' ) );
                        $mbb->add_instruction( $self->_wasm_set_vreg( $mask, 'abs mask', $inst->type ) );
                        $mbb->add_instruction( $self->_wasm_push( $val, 'abs x' ) );
                        $mbb->add_instruction( $self->_wasm_push_vreg( $mask, 'abs mask', $inst->type ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => "${p}_xor", operands => [], comment => 'abs xor' ) );
                        $mbb->add_instruction( $self->_wasm_push_vreg( $mask, 'abs mask', $inst->type ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => "${p}_sub", operands => [], comment => 'abs sub' ) );
                    }
                    else {
                        die "Wasm has no integer sqrt";
                    }
                    unless ($wide_result) {
                        my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$dst], comment => 'store ' . $inst->name )
                        );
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
                    $self->_wasm_push_cond( $mbb, $inst->operands->[0] );

                    # Both edges are named on the one branch. A Wasm branch ends the block it is in, so a following jmp
                    # for the false edge would sit past a terminator and never run; the code generator needs the false
                    # target here to branch either way.
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'bne',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new( kind => 'label', value => $inst->true_block->name ),
                                Brocken::Jenny::MIR::MachineOperand->new( kind => 'label', value => $inst->false_block->name )
                            ],
                            comment => 'cond_br'
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Alloca') ) {
                    my $elem = int( ( $inst->allocated_type->bits + 7 ) / 8 ) || 1;

                    # save current heap_ptr as result
                    $mbb->add_instruction( $self->_wasm_push_vreg( '%heap_ptr', 'alloca: push heap', Brocken::Lindsay::IR::Type::ptr() ) );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'local_set',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name ) ],
                            comment  => 'alloca: save to ' . $inst->name
                        )
                    );

                    # heap_ptr += size
                    $mbb->add_instruction( $self->_wasm_push_vreg( '%heap_ptr', 'alloca: push heap', Brocken::Lindsay::IR::Type::ptr() ) );

                    # A non-constant count is a runtime value: push it, widen it to the 64-bit size arithmetic, and
                    # multiply by the element byte size at runtime.
                    if ( $inst->count && !$inst->count->isa('Brocken::Lindsay::IR::Constant') ) {
                        my $count_type = $inst->count->type;
                        $mbb->add_instruction( $self->_wasm_push_vreg( $inst->count->name, 'alloca: count', $count_type ) );
                        if ( !$count_type || $count_type->bits < 64 ) {
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_extend_i32_u',
                                    operands => [],
                                    comment  => 'alloca: extend count'
                                )
                            );
                        }
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'i64_const',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $elem ) ],
                                comment  => "alloca: elem $elem bytes"
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_mul', operands => [], comment => 'alloca: count*elem' ) );
                    }
                    else {
                        my $size = $elem;
                        $size *= ( $inst->count ? $inst->count->value : 1 );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'i64_const',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $size ) ],
                                comment  => "alloca: size $size"
                            )
                        );
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'alloca: add' ) );
                    $mbb->add_instruction( $self->_wasm_set_vreg( '%heap_ptr', 'alloca: save heap', Brocken::Lindsay::IR::Type::ptr() ) );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Load') ) {
                    my $ptr = $inst->operands->[0];
                    if ( $inst->type && $inst->type->kind eq 'int' && $inst->type->bits == 128 ) {
                        my ( $lo_dst, $hi_dst ) = $self->_split_i128($inst);
                        $self->_wasm_push_addr( $mbb, $ptr, 'load: ptr' );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_load', operands => [], comment => 'load lo' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$lo_dst], comment => 'load lo' ) );
                        $self->_wasm_push_addr( $mbb, $ptr, 'load: ptr' );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'i32_const',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 8 ) ],
                                comment  => 'offset 8'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i32_add', operands => [], comment => 'ptr+8' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_load', operands => [], comment => 'load hi' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$hi_dst], comment => 'load hi' ) );
                    }
                    else {
                        my $op;
                        if ( $inst->type && $inst->type->kind eq 'float' ) {
                            $op = $inst->type->bits >= 64 ? 'f64_load' : 'f32_load';
                        }
                        else {
                            my $mem_ty   = $self->_find_alloca_stored_type( $ir_func, $ptr->name ) // $inst->type;
                            my $mem_bits = $self->_scalar_bits($mem_ty)       || 32;
                            my $dst_bits = $self->_scalar_bits( $inst->type ) || 32;

                            # The narrow forms have to match the sign of the stored type. Choosing only on the width
                            # meant every load zero-extended, so a signed i8 came back as its
                            # unsigned twin: `i8 -20 / 3` divided 236 by 3 instead of -20 by 3, and `i8 -20 >> 2`
                            # shifted 236. Only a negative operand shows it.
                            my $sgn = ( $mem_ty && $mem_ty->kind eq 'int' && $mem_ty->is_signed ) ? 's' : 'u';
                            if ( $dst_bits >= 64 ) {
                                $op = $mem_bits > 32 ? 'i64_load' :
                                    ( $mem_bits > 16 ? "i64_load32_$sgn" : ( $mem_bits > 8 ? "i64_load16_$sgn" : "i64_load8_$sgn" ) );
                            }
                            else {
                                $op = $mem_bits > 32 ? 'i32_load' :
                                    ( $mem_bits > 16 ? 'i32_load' : ( $mem_bits > 8 ? "i32_load16_$sgn" : "i32_load8_$sgn" ) );
                            }
                        }
                        $self->_wasm_push_addr( $mbb, $ptr, 'load: ptr' );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => $op, operands => [], comment => 'load' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'local_set',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name ) ],
                                comment  => 'load: save to ' . $inst->name
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Store') ) {
                    my ( $val, $ptr ) = $inst->operands->@*;
                    if ( $val->type && $val->type->kind eq 'int' && $val->type->bits == 128 ) {
                        my ( $lo_val, $hi_val ) = $self->_split_i128($val);

                        # Store lo at [ptr+0]
                        $self->_wasm_push_addr( $mbb, $ptr, 'store: ptr' );
                        $mbb->add_instruction( $self->_wasm_push_opnd( $lo_val, 'store lo' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_store', operands => [], comment => 'store lo' ) );

                        # Store hi at [ptr+8]
                        $self->_wasm_push_addr( $mbb, $ptr, 'store: ptr' );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'i32_const',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 8 ) ],
                                comment  => 'offset 8'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i32_add', operands => [], comment => 'ptr+8' ) );
                        $mbb->add_instruction( $self->_wasm_push_opnd( $hi_val, 'store hi' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_store', operands => [], comment => 'store hi' ) );
                    }
                    else {
                        my $op;
                        if ( $val->type && $val->type->kind eq 'float' ) {
                            $op = $val->type->bits >= 64 ? 'f64_store' : 'f32_store';
                        }
                        else {
                            my $mem_ty = ( $inst->type && $inst->type->kind ne 'void' ) ? $inst->type :
                                ( $self->_find_alloca_stored_type( $ir_func, $ptr->name ) // $val->type );
                            my $mem_bits = $self->_scalar_bits($mem_ty)      || 32;
                            my $val_bits = $self->_scalar_bits( $val->type ) || 32;
                            if ( $val_bits >= 64 ) {
                                $op = $mem_bits > 32 ? 'i64_store' :
                                    ( $mem_bits > 16 ? 'i64_store32' : ( $mem_bits > 8 ? 'i64_store16' : 'i64_store8' ) );
                            }
                            else {
                                $op = $mem_bits > 32 ? 'i32_store' :
                                    ( $mem_bits > 16 ? 'i32_store' : ( $mem_bits > 8 ? 'i32_store16' : 'i32_store8' ) );
                            }
                        }
                        $self->_wasm_push_addr( $mbb, $ptr, 'store: ptr' );
                        $mbb->add_instruction( $self->_wasm_push( $val, 'store: val' ) );
                        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => $op, operands => [], comment => 'store' ) );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::GetElementPtr') ) {
                    my ( $ptr, @indices ) = $inst->operands->@*;
                    $mbb->add_instruction( $self->_wasm_push( $ptr, 'gep: ptr' ) );
                    my $offset;
                    if ( $inst->base_type->kind eq 'struct' ) {
                        my $field_idx = $indices[1]->value;
                        $offset = $inst->base_type->field_offset($field_idx);
                    }
                    else {
                        my $scale = $inst->base_type->byte_size;
                        my $idx   = $indices[0];
                        if ( $idx->isa('Brocken::Lindsay::IR::Constant') ) {
                            $offset = $idx->value * $scale;
                        }
                        else {
                            $mbb->add_instruction( $self->_wasm_push( $idx, 'gep: idx' ) );
                            if ( $scale > 1 ) {
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_const',
                                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $scale ) ],
                                        comment  => "gep: scale $scale"
                                    )
                                );
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_mul', operands => [], comment => 'gep: mul' ) );
                            }
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'gep: add' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name ) ],
                                    comment  => 'gep: save to ' . $inst->name
                                )
                            );
                            next;
                        }
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'i64_const',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $offset ) ],
                            comment  => "gep: const offset $offset"
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'gep: add' ) );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'local_set',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name ) ],
                            comment  => 'gep: save to ' . $inst->name
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Box') ) {
                    my $val       = $inst->operands->[0];
                    my $heap_base = $inst->operands->[1];
                    my $tag       = $self->_type_tag( $val->type );
                    my $is_wide   = $val->type && $val->type->kind eq 'int' && $val->type->bits == 128;
                    my $size      = $is_wide ? 32 : 16;
                    if ($heap_base) {

                        # Allocate from the Immix arena, not this frame's `%heap_ptr` region. A frame's bump region is
                        # reclaimed when it returns, so a box handed back to the caller was freed before the caller
                        # could read it -- a returned list trapped at its first element. `bump_alloc` takes the heap
                        # base and a size and returns the block, the same call the native backends and the list and hash
                        # builders already make.
                        $mbb->add_instruction( $self->_wasm_push( $heap_base, 'box: arg 0 heap_base' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'i64_const',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $size ) ],
                                comment  => 'box: arg 1 size'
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
                                opcode   => 'local_set',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name ) ],
                                comment  => 'box: save to ' . $inst->name
                            )
                        );
                    }
                    else {
                        # save heap_ptr as result
                        $mbb->add_instruction( $self->_wasm_push_vreg( '%heap_ptr', 'box: push heap', Brocken::Lindsay::IR::Type::ptr() ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'local_set',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name ) ],
                                comment  => 'box: save to ' . $inst->name
                            )
                        );

                        # heap_ptr += size
                        $mbb->add_instruction( $self->_wasm_push_vreg( '%heap_ptr', 'box: push heap', Brocken::Lindsay::IR::Type::ptr() ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'i64_const',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $size ) ],
                                comment  => 'box: bump size'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'box: add' ) );
                        $mbb->add_instruction( $self->_wasm_set_vreg( '%heap_ptr', 'box: save heap', Brocken::Lindsay::IR::Type::ptr() ) );
                    }

                    # store header (tag << 24, plus the u128 signedness bit) at [%dyn + 0]. Runtime helpers read the
                    # whole header as i64, so the store must be 64-bit for bit 32 to survive.
                    my $header_val = $tag << 24;
                    $header_val |= 1 << 32 if $is_wide && !$val->type->is_signed;
                    $mbb->add_instruction( $self->_wasm_push_vreg( $inst->name, 'box: push dyn' ) );
                    $self->_wasm_wrap_addr( $mbb, 'box: addr' );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'i64_const',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $header_val ) ],
                            comment  => 'box: header'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_store', operands => [], comment => 'box: store header' ) );

                    if ($is_wide) {
                        my ( $lo, $hi ) = $self->_split_i128($val);
                        for my $half ( [ $lo, 8, 'lo' ], [ $hi, 16, 'hi' ] ) {
                            my ( $src, $disp, $label ) = @$half;
                            $mbb->add_instruction( $self->_wasm_push_vreg( $inst->name, 'box: push dyn' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i64_const',
                                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $disp ) ],
                                    comment  => "box: offset $disp"
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'box: add offset' ) );
                            $self->_wasm_wrap_addr( $mbb, 'box: addr' );
                            if ( $src->kind eq 'imm' ) {
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i64_const',
                                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $src->value ) ],
                                        comment  => "box: i128 $label"
                                    )
                                );
                            }
                            else {
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'local_get',
                                        operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $src->value ) ],
                                        comment  => "box: i128 $label"
                                    )
                                );
                            }
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_store', operands => [], comment => "box: store i128 $label" ) );
                        }
                    }
                    else {
                        # store payload at [%dyn + 8]
                        $mbb->add_instruction( $self->_wasm_push_vreg( $inst->name, 'box: push dyn' ) );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'i64_const',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 8 ) ],
                                comment  => 'box: offset 8'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'box: add offset' ) );
                        $self->_wasm_wrap_addr( $mbb, 'box: addr' );
                        $mbb->add_instruction( $self->_wasm_push( $val, 'box: push val' ) );

                        # The payload keeps the width of the value it boxes. i32_store here truncated every boxed i64 to
                        # 32 bits, and because a Wasm store declares the value it takes, pushing an i64 at an i32_store is
                        # not a silent truncation but a validation error -- so an untyped `my`, which is boxed as an i64,
                        # made the whole module uncompilable. An untyped variable is the common case, so this broke nearly
                        # every program.
                        my $pay_op;
                        if ( $val->type && $val->type->kind eq 'float' ) {
                            $pay_op = $val->type->bits >= 64 ? 'f64_store' : 'f32_store';
                        }
                        else {
                            $pay_op = $val->type && $val->type->bits >= 64 ? 'i64_store' : 'i32_store';
                        }
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => $pay_op, operands => [], comment => 'box: store payload' ) );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Unbox') ) {
                    my $dyn = $inst->operands->[0];
                    $mbb->add_instruction( $self->_wasm_push( $dyn, 'unbox: push dyn' ) );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'i64_const',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 8 ) ],
                            comment  => 'unbox: offset 8'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_add', operands => [], comment => 'unbox: add offset' ) );
                    $self->_wasm_wrap_addr( $mbb, 'unbox: addr' );

                    # Mirrors the width the box wrote at payload offset 8. An i32_load of a boxed i64 read back only the
                    # low half, so a value that went in as 42 came out as 42 and one that went in as 256 came out as 0.
                    my $pay_ld;
                    if ( $inst->type && $inst->type->kind eq 'float' ) {
                        $pay_ld = $inst->type->bits >= 64 ? 'f64_load' : 'f32_load';
                    }
                    else {
                        $pay_ld = $inst->type && $inst->type->bits >= 64 ? 'i64_load' : 'i32_load';
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => $pay_ld, operands => [], comment => 'unbox: load payload' ) );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'local_set',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name ) ],
                            comment  => 'unbox: save to ' . $inst->name
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::BuildI128') ) {
                    my ( $lo, $hi ) = $inst->operands->@*;
                    my ( $lo_dst, $hi_dst ) = $self->_split_i128($inst);
                    $mbb->add_instruction( $self->_wasm_push( $lo, 'build_i128 lo' ) );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'local_set',
                            operands => [$lo_dst],
                            comment  => 'build_i128 store lo'
                        )
                    );
                    $mbb->add_instruction( $self->_wasm_push( $hi, 'build_i128 hi' ) );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'local_set',
                            operands => [$hi_dst],
                            comment  => 'build_i128 store hi'
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::I128Word') ) {
                    my ($wide)                  = $inst->operands->@*;
                    my ( $lo_src, $hi_src )     = $self->_split_i128($wide);
                    my $src                     = $inst->word == 0 ? $lo_src : $hi_src;
                    $mbb->add_instruction( $self->_wasm_push_opnd( $src, 'i128_word ' . $inst->word ) );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'local_set',
                            operands => [Brocken::Jenny::MIR::MachineOperand->new(
                                kind => 'virt_reg', value => $inst->name, type => Brocken::Lindsay::IR::Type::i64() )],
                            comment  => 'i128_word store ' . $inst->word
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Incref') || $inst->isa('Brocken::Lindsay::IR::Instruction::Decref') ) {
                    my $val       = $inst->operands->[0];
                    my $op_name   = $inst->opcode;
                    my $has_heap  = $inst->operands->[1] ? 1 : 0;
                    my $suffix    = $inst->isa('Brocken::Lindsay::IR::Instruction::Incref') && $has_heap ? '_shared' : '';
                    my $func_name = 'Brocken::Runtime::' . $op_name . $suffix;
                    $mbb->add_instruction( $self->_wasm_push( $val, "$op_name arg 0" ) );
                    if ( $has_heap ) {
                        $mbb->add_instruction( $self->_wasm_push( $inst->operands->[1], "$op_name arg 1 (heap_base)" ) );
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'call_func',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => $func_name ) ],
                            comment  => "call \@$func_name"
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ICmp') ) {
                    my ( $lhs, $rhs ) = $inst->operands->@*;
                    my $pred = $inst->predicate;
                    my $p;
                    my $float = $lhs->type && $lhs->type->kind eq 'float';
                    if ($float) {
                        $p = $lhs->type->bits >= 64 ? 'f64' : 'f32';
                    }
                    elsif ( $lhs->type && $lhs->type->kind eq 'int' && $lhs->type->bits == 128 ) {
                        my ( $lo_lhs, $hi_lhs ) = $self->_split_i128($lhs);
                        my ( $lo_rhs, $hi_rhs ) = $self->_split_i128($rhs);
                        my $t0 = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_t0',
                            type  => Brocken::Lindsay::IR::Type::i32()
                        );
                        my $t1 = Brocken::Jenny::MIR::MachineOperand->new(
                            kind  => 'virt_reg',
                            value => $inst->name . '_t1',
                            type  => Brocken::Lindsay::IR::Type::i32()
                        );
                        my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        if ( $pred eq 'eq' || $pred eq 'ne' ) {
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_lhs, 'i128 icmp lo_lhs' ) );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_rhs, 'i128 icmp lo_rhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_xor', operands => [], comment => 'i128 icmp lo_xor' ) );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $hi_lhs, 'i128 icmp hi_lhs' ) );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $hi_rhs, 'i128 icmp hi_rhs' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_xor', operands => [], comment => 'i128 icmp hi_xor' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_or', operands => [], comment => 'i128 icmp or' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_eqz', operands => [], comment => 'i128 icmp eqz' ) );

                            if ( $pred eq 'ne' ) {
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i32_eqz', operands => [], comment => 'i128 icmp ne' ) );
                            }
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$dst],
                                    comment  => 'i128 icmp store'
                                )
                            );
                        }
                        else {
                            my $swap   = ( $pred eq 'ugt' || $pred eq 'sgt' || $pred eq 'ule' || $pred eq 'sle' );
                            my $signed = ( $pred eq 'slt' || $pred eq 'sgt' || $pred eq 'sle' || $pred eq 'sge' );
                            my $cmp    = $signed ? 'i64_lt_s' : 'i64_lt_u';
                            my ( $hi_a, $hi_b, $lo_a, $lo_b )
                                = $swap ? ( $hi_rhs, $hi_lhs, $lo_rhs, $lo_lhs ) : ( $hi_lhs, $hi_rhs, $lo_lhs, $lo_rhs );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $hi_a, 'i128 icmp hi_a' ) );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $hi_b, 'i128 icmp hi_b' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => $cmp, operands => [], comment => 'i128 icmp hi_' . $cmp ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$t0],
                                    comment  => 'i128 icmp save hi_lt'
                                )
                            );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $hi_a, 'i128 icmp hi_a' ) );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $hi_b, 'i128 icmp hi_b' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_eq', operands => [], comment => 'i128 icmp hi_eq' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$t1],
                                    comment  => 'i128 icmp save hi_eq'
                                )
                            );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_a, 'i128 icmp lo_a' ) );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo_b, 'i128 icmp lo_b' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_lt_u', operands => [], comment => 'i128 icmp lo_lt' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$t1],
                                    comment  => 'i128 icmp push hi_eq'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'i32_and',
                                    operands => [],
                                    comment  => 'i128 icmp hi_eq&lo_lt'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_get',
                                    operands => [$t0],
                                    comment  => 'i128 icmp push hi_lt'
                                )
                            );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i32_or', operands => [], comment => 'i128 icmp result' ) );

                            if ( $pred eq 'ule' || $pred eq 'uge' || $pred eq 'sle' || $pred eq 'sge' ) {
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i32_eqz',
                                        operands => [],
                                        comment  => 'i128 icmp invert'
                                    )
                                );
                            }
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands => [$dst],
                                    comment  => 'i128 icmp store'
                                )
                            );
                        }
                        next;
                    }
                    else {
                        my $bits = $self->_scalar_bits( $lhs->type ) || 32;
                        $p = $bits >= 64 ? 'i64' : 'i32';
                    }
                    my %map = $float ? ( eq => "${p}_eq", ne => "${p}_ne", lt => "${p}_lt", gt => "${p}_gt", le => "${p}_le", ge => "${p}_ge" ) : (
                        eq  => "${p}_eq",
                        ne  => "${p}_ne",
                        slt => "${p}_lt_s",
                        sgt => "${p}_gt_s",
                        sle => "${p}_le_s",
                        sge => "${p}_ge_s",
                        ult => "${p}_lt_u",
                        ugt => "${p}_gt_u",
                        ule => "${p}_le_u",
                        uge => "${p}_ge_u"
                    );
                    $mbb->add_instruction( $self->_wasm_push( $lhs, 'icmp lhs' ) );
                    $mbb->add_instruction( $self->_wasm_push( $rhs, 'icmp rhs' ) );
                    $self->_wasm_fit( $mbb, $lhs, $p );
                    $self->_wasm_fit( $mbb, $rhs, $p );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => $map{$pred}, operands => [], comment => 'icmp ' . $pred ) );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode => 'local_set',

                            # A comparison yields 0 or 1 however wide what it compared was, so the result is recorded as
                            # an i32.
                            # Left to the width of its operands it would be held in an i64, and a branch cannot test
                            # that.
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'virt_reg',
                                    value => $inst->name,
                                    type  => Brocken::Lindsay::IR::Type::i32()
                                )
                            ],
                            comment => 'icmp store'
                        )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Select') ) {
                    my ( $cond, $true_val, $false_val ) = $inst->operands->@*;
                    my $result_type = $inst->type;
                    my $is_i128     = $result_type && $result_type->kind eq 'int' && $result_type->bits == 128;
                    if ($is_i128) {
                        my ( $true_lo,  $true_hi )  = $self->_split_i128($true_val);
                        my ( $false_lo, $false_hi ) = $self->_split_i128($false_val);
                        for my $half ( [ 'lo', $true_lo, $false_lo ], [ 'hi', $true_hi, $false_hi ] ) {
                            my ( $tag, $t, $f ) = $half->@*;
                            my $dst_name = $inst->name . '_' . $tag;
                            $mbb->add_instruction( $self->_wasm_push_opnd( $t, "select $tag true" ) );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $f, "select $tag false" ) );
                            $mbb->add_instruction( $self->_wasm_push( $cond, "select $tag cond" ) );
                            $mbb->add_instruction( $self->_wasm_select( $result_type, "select $tag" ) );
                            $mbb->add_instruction( $self->_wasm_set_vreg( $dst_name, "select $tag store", Brocken::Lindsay::IR::Type::i64() ) );
                        }
                    }
                    else {
                        $mbb->add_instruction( $self->_wasm_push( $true_val,  'select true' ) );
                        $mbb->add_instruction( $self->_wasm_push( $false_val, 'select false' ) );
                        $mbb->add_instruction( $self->_wasm_push( $cond,      'select cond' ) );
                        $mbb->add_instruction( $self->_wasm_select( $result_type, 'select' ) );
                        $mbb->add_instruction( $self->_wasm_set_vreg( $inst->name, 'select store', $result_type ) );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::CallIndirect') ) {
                    Carp::croak('Closures are not supported on the Wasm target (indirect calls are unimplemented)');
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Call') ) {
                    my $callee = $inst->callee;
                    for my $arg ( $inst->operands->@* ) {
                        my $is_i128 = $arg->type && $arg->type->kind eq 'int' && $arg->type->bits == 128;
                        if ($is_i128) {
                            my ( $lo, $hi ) = $self->_split_i128($arg);
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo, 'arg lo' ) );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $hi, 'arg hi' ) );
                        }
                        else {
                            $mbb->add_instruction( $self->_wasm_push( $arg, 'arg' ) );
                        }
                    }
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'call_func',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => $callee->name ) ],
                            comment  => "call @" . $callee->name
                        )
                    );
                    if ( defined $inst->name ) {
                        my $is_i128 = $inst->type && $inst->type->kind eq 'int' && $inst->type->bits == 128;
                        if ($is_i128) {
                            my ( $lo, $hi ) = $self->_split_i128($inst);
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$hi], comment => 'retval hi' ) );
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$lo], comment => 'retval lo' ) );
                        }
                        else {
                            $mbb->add_instruction(
                                Brocken::Jenny::MIR::MachineInstruction->new(
                                    opcode   => 'local_set',
                                    operands =>
                                        [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type ) ],
                                    comment => 'retval to ' . $inst->name
                                )
                            );
                        }
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FiberCreate') ) {
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    $mbb->add_instruction( $self->_wasm_push_const( 0, $inst->type, 'fiber_create stub' ) );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$dst], comment => 'fiber_create result' ) );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FiberTransfer') ) {
                    my ( $fiber, $val ) = $inst->operands->@*;
                    $mbb->add_instruction( $self->_wasm_push( $val, 'transfer val' ) );
                    if ( defined $inst->name ) {
                        my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'local_set',
                                operands => [$dst],
                                comment  => 'fiber_transfer result'
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FiberYield') ) {
                    my ($val) = $inst->operands->@*;
                    $mbb->add_instruction( $self->_wasm_push( $val, 'yield val' ) );
                    if ( defined $inst->name ) {
                        my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'local_set',
                                operands => [$dst],
                                comment  => 'fiber_yield result'
                            )
                        );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FiberId') ) {
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    $mbb->add_instruction( $self->_wasm_push_const( 0, $inst->type, 'fiber_id stub' ) );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$dst], comment => 'fiber_id result' ) );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::FiberPin') ) {
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::IsolateCreate') ) {
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'i64_const',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                            comment  => 'isolate_create stub (threading TBD)'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$dst], comment => 'isolate_create result' )
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::IsolateJoin') ) {
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'i64_const',
                            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                            comment  => 'isolate_join stub (threading TBD)'
                        )
                    );
                    $mbb->add_instruction(
                        Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$dst], comment => 'isolate_join result' ) );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Syscall') ) {
                    if ( defined $inst->name ) {
                        my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new(
                                opcode   => 'i64_const',
                                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 0 ) ],
                                comment  => 'syscall stub (Wasm cannot raw syscall)'
                            )
                        );
                        $mbb->add_instruction(
                            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_set', operands => [$dst], comment => 'syscall stub' ) );
                    }
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ChanCreate') ) {
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    my $callee = $inst->opcode eq 'chan_create_shared' ?
                        'Brocken::Runtime::chan_create_shared' : 'Brocken::Runtime::chan_create';
                    Brocken::Jenny::Channel::emit_wasm_call(
                        $self, $mbb, $callee,
                        [ $inst->operands->[0] ], $dst, 1
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ChanSend') ) {
                    Brocken::Jenny::Channel::emit_wasm_call(
                        $self, $mbb, 'Brocken::Runtime::chan_send',
                        $inst->operands, undef
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ChanRecv') ) {
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    Brocken::Jenny::Channel::emit_wasm_call(
                        $self, $mbb, 'Brocken::Runtime::chan_recv',
                        [ $inst->operands->[0] ], $dst, 1
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ChanClose') ) {
                    Brocken::Jenny::Channel::emit_wasm_call(
                        $self, $mbb, 'Brocken::Runtime::chan_close',
                        [ $inst->operands->[0] ], undef
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ChanTrySend') ) {
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    Brocken::Jenny::Channel::emit_wasm_call(
                        $self, $mbb, 'Brocken::Runtime::chan_try_send',
                        $inst->operands, $dst
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::ChanTryRecv') ) {
                    my $dst = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $inst->name, type => $inst->type );
                    Brocken::Jenny::Channel::emit_wasm_call(
                        $self, $mbb, 'Brocken::Runtime::chan_try_recv',
                        [ $inst->operands->[0] ], $dst, 1
                    );
                }
                elsif ( $inst->isa('Brocken::Lindsay::IR::Instruction::Ret') ) {
                    if ( $inst->type->kind ne 'void' ) {
                        my $val = $inst->operands->[0];
                        if ( $val->type && $val->type->kind eq 'int' && $val->type->bits == 128 ) {
                            my ( $lo, $hi ) = $self->_split_i128($val);
                            $mbb->add_instruction( $self->_wasm_push_opnd( $lo, 'retval lo' ) );
                            $mbb->add_instruction( $self->_wasm_push_opnd( $hi, 'retval hi' ) );
                        }
                        else {
                            $mbb->add_instruction( $self->_wasm_push( $val, 'retval' ) );

                            # Wasm returns are typed, so reconcile the value with the signature the way a 32-bit
                            # register write zero-extends.
                            # The width that matters is the one the linker puts in the function type, which comes from
                            # the function, not from this instruction.
                            my $rt       = $ir_func->return_type // $inst->type;
                            my $ret_bits = $self->_scalar_bits($rt);
                            my $val_bits = $self->_scalar_bits( $val->type );
                            if ( $ret_bits == 64 && $val_bits && $val_bits <= 32 ) {
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => ( $val->type && !$val->type->is_signed ) ? 'i64_extend_i32_u' : 'i64_extend_i32_s',
                                        operands => [],
                                        comment  => 'retval widen'
                                    )
                                );
                            }
                            elsif ( $ret_bits && $ret_bits <= 32 && $val_bits == 64 ) {
                                $mbb->add_instruction(
                                    Brocken::Jenny::MIR::MachineInstruction->new(
                                        opcode   => 'i32_wrap_i64',
                                        operands => [],
                                        comment  => 'retval narrow'
                                    )
                                );
                            }
                        }
                    }

                    # Give the frame back before returning. The return value is already on the operand stack and
                    # global.set does not touch that stack, so this cannot disturb it. The entry has no caller to hand
                    # the frame back to and keeps its own.
                    if ( !$is_entry ) {
                        $mbb->add_instruction( $self->_wasm_push_vreg( '%__heap_save', 'heap_ptr: restore', Brocken::Lindsay::IR::Type::ptr() ) );
                        $mbb->add_instruction( $self->_wasm_set_global( '%heap_ptr', 'heap_ptr: restore' ) );
                    }
                    $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'ret', operands => [], comment => '' ) );
                }
                my $after_mir = scalar $mbb->instructions->@*;
                for my $mi_idx ( $before_mir .. $after_mir - 1 ) {
                    $mbb->instructions->[$mi_idx]->set_ir_inst_idx($inst_idx);
                }
                $inst_idx++;
            }
            $mf->add_block($mbb);
        }
        $mf->compute_cfg;
        return $mf;
    }

    method _wasm_push( $ir_val, $label ) {
        if ( $ir_val->isa('Brocken::Lindsay::IR::Constant') ) {
            my $op;
            if ( $ir_val->type && $ir_val->type->kind eq 'float' ) {
                $op = $ir_val->type->bits >= 64 ? 'f64_const' : 'f32_const';
            }
            else {
                # A pointer or a boxed value is a 64-bit operand in Wasm just as an i64 is, so a constant standing in
                # for one -- the zero a fuel-exit stub returns from a function declared `-> ptr` or `-> Any` -- must be
                # pushed as an i64. Reading only `int` here made that stub push an i32 against a 64-bit return type and
                # the module failed to validate.
                my $bits = $self->_scalar_bits( $ir_val->type ) || 32;
                $op = $bits >= 64 ? 'i64_const' : 'i32_const';
            }
            my $value = $ir_val->value;
            if ( ref($value) && $value->isa('Math::BigInt') ) {
                my $mask64 = ( Math::BigInt->new(1) << 64 ) - 1;
                $value = ( $value & $mask64 )->numify;
                $value = -( ~$value & 0xFFFFFFFFFFFFFFFF ) - 1 if $value >= 0x8000000000000000;
            }
            return Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => $op,
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $value ) ],
                comment  => "push $label=" . $value
            );
        }

        # A string literal arrives as a `RodataRef`: it carries a content-derived label but no register name, so the
        # generic path below would emit `local_get undef` and the code generator would hand out an i32 local holding
        # nothing -- invalid Wasm at the first store or call that expects a 64-bit pointer. Instead emit a
        # `lea_rodata`, whose label the linker resolves to the address the literal is placed at in linear memory.
        if ( $ir_val->isa('Brocken::Lindsay::IR::RodataRef') ) {
            return Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'lea_rodata',
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'rodata_label', value => $ir_val->label ) ],
                comment  => 'lea_rodata ' . $ir_val->label
            );
        }

        # A 128-bit value has no local of its own: it lives in the `_lo`/`_hi` pair `_split_i128` writes, and a
        # consumer that wants one word gets the lo half, exactly as the constant path below pushes it. This is what
        # a narrowing `and` on a wide operand feeds -- the instruction's result type is the narrow target, so the
        # generic binop pushes the source and expects the lo word here.
        if ( $ir_val->type && $ir_val->type->kind eq 'int' && $ir_val->type->bits >= 128 && defined $ir_val->name ) {
            return Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'local_get',
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $ir_val->name . '_lo' ) ],
                comment  => "push $label=" . $ir_val->name . ' (lo)'
            );
        }
        return Brocken::Jenny::MIR::MachineInstruction->new(
            opcode   => 'local_get',
            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $ir_val->name ) ],
            comment  => "push $label=" . $ir_val->name
        );
    }

    # The type matters: the code generator declares a local from the type on the operand, and falls back to i32 when
    # there is none, so an untyped temporary used with 64-bit operations would be declared too narrow.
    method _wasm_push_vreg( $name, $label, $type = undef ) {
        return $self->_wasm_push_global( $name, $label ) if $name eq '%heap_ptr';
        return Brocken::Jenny::MIR::MachineInstruction->new(
            opcode   => 'local_get',
            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $name, type => $type ) ],
            comment  => $label
        );
    }

    method _wasm_set_vreg( $name, $label, $type = undef ) {
        return $self->_wasm_set_global( $name, $label ) if $name eq '%heap_ptr';
        return Brocken::Jenny::MIR::MachineInstruction->new(
            opcode   => 'local_set',
            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $name, type => $type ) ],
            comment  => $label
        );
    }

    # %heap_ptr lives in a module global rather than a function local. See
    # Brocken::Jenny::Linker::Wasm::_global_section for why a per-function copy let a callee hand out addresses its
    # caller was still using.
    method _wasm_push_global( $name, $label ) {
        return Brocken::Jenny::MIR::MachineInstruction->new(
            opcode   => 'global_get',
            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'global', value => 0 ) ],
            comment  => $label
        );
    }

    method _wasm_set_global( $name, $label ) {
        return Brocken::Jenny::MIR::MachineInstruction->new(
            opcode   => 'global_set',
            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'global', value => 0 ) ],
            comment  => $label
        );
    }

    method _wasm_push_opnd( $opnd, $label ) {
        if ( $opnd->kind eq 'imm' ) {
            return Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i64_const', operands => [$opnd],
                comment => "push $label=" . $opnd->value );
        }
        return Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'local_get', operands => [$opnd], comment => "push $label=" . $opnd->value );
    }

    # A Wasm memory access takes an i32 address. A pointer is a 64-bit value and its arithmetic stays that width, so the
    # address is narrowed here, right before the load or store that needs it, rather than at every step of the walk that
    # got there.
    method _wasm_wrap_addr( $mbb, $label ) {
        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i32_wrap_i64', operands => [], comment => $label ) );
    }

    # A literal at the width the value it stands in for needs, so a stub that
    # yields a pointer or a 64-bit integer is not left holding an i32.
    method _wasm_push_const( $value, $type, $label ) {
        my $op;
        if   ( $type && $type->kind eq 'float' ) { $op = $type->bits >= 64                ? 'f64_const' : 'f32_const' }
        else                                     { $op = $self->_scalar_bits($type) >= 64 ? 'i64_const' : 'i32_const' }
        return Brocken::Jenny::MIR::MachineInstruction->new(
            opcode   => $op,
            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $value ) ],
            comment  => $label
        );
    }

    # Reconcile a value that has just been pushed with the width the operation ahead of it expects. The IR lets a narrow
    # value stand in for a wide one,
    # which a 64-bit register hides and a Wasm operand stack does not: mixing an i32 with an i64 op is a type error, so
    # the value is widened or narrowed here instead. Signedness decides which way an i32 widens.
    method _wasm_fit( $mbb, $ir_val, $prefix ) {
        my $want = $prefix eq 'i64' ? 64 : $prefix eq 'i32' ? 32 : 0;
        return unless $want;
        my $have = $self->_scalar_bits( $ir_val->type );
        return unless $have && $have != $want;

        # A 128-bit value arrives here already split by the caller, so only the
        # 32/64 crossings are left to do.
        if ( $want == 64 && $have <= 32 ) {
            my $ext = ( $ir_val->type && !$ir_val->type->signed ) ? 'i64_extend_i32_u' : 'i64_extend_i32_s';
            $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => $ext, operands => [], comment => 'fit: widen' ) );
        }
        elsif ( $want == 32 && $have >= 64 ) {
            $mbb->add_instruction(
                Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'i32_wrap_i64', operands => [], comment => 'fit: narrow' ) );
        }
    }

    method _wasm_push_addr( $mbb, $ir_val, $label ) {
        $mbb->add_instruction( $self->_wasm_push( $ir_val, $label ) );
        return if $self->_scalar_bits( $ir_val->type ) <= 32;
        $self->_wasm_wrap_addr( $mbb, 'addr: wrap' );
    }

    # A Wasm branch tests an i32, but the IR gives a comparison the width of what it compared, so a condition over
    # 64-bit operands arrives holding an i64. The operand stack will not narrow it on the way to br_if, so it is
    # narrowed here. Anything 32 bits or narrower is already an i32.
    method _wasm_push_cond( $mbb, $ir_val ) {
        $mbb->add_instruction( $self->_wasm_push( $ir_val, 'cond' ) );
        my $bits = $self->_scalar_bits( $ir_val->type );
        return unless $bits && $bits > 32;
        $self->_wasm_wrap_addr( $mbb, 'cond: narrow' );
    }

    method _wasm_select( $type, $label ) {
        return Brocken::Jenny::MIR::MachineInstruction->new(
            opcode   => 'select',
            operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $self->_valtype($type) ) ],
            comment  => $label
        );
    }

    method _valtype($type) {
        return 0x7F if !$type;
        return 0x7E if $type->kind eq 'int' && $type->bits > 32;
        return 0x7E if $type->kind eq 'ptr';
        return 0x7E if $type->kind eq 'dynamic';
        return 0x7C if $type->kind eq 'float' && $type->bits >= 64;
        return 0x7D if $type->kind eq 'float';
        return 0x7F;
    }

    # The width a value of this type occupies in a Wasm local or on the stack.
    # A pointer counts as 64 bits because that is how the IR models it; it is narrowed to the i32 a memory access wants
    # separately, at the access. A boxed value is an address to linear memory, so it counts the same way.
    method _scalar_bits($type) {
        return 0           if !$type;
        return $type->bits if $type->kind eq 'int';
        return 64          if $type->kind eq 'ptr' || $type->kind eq 'dynamic';
        return 0;
    }

    # The width one side of an int/float conversion occupies, as 32 or 64. A float is not counted by `_scalar_bits`,
    # which is for the integer and pointer widths a local holds, so its own `bits` is read here. Anything wider than 32
    # -- a pointer, an i128 asked for one word at a time -- is a 64-bit operand in Wasm either way.
    method _convert_width($type) {
        return 64 if !$type;
        return $type->bits == 32 ? 32 : 64 if $type->kind eq 'float';
        return $self->_scalar_bits($type) > 32 ? 64 : 32;
    }

    # A Wasm conversion opcode names both widths, so the source and the
    # destination pick it rather than the direction alone: f64 to i32 is `i32.trunc_f64_s`, f32 to i64 is
    # `i64.trunc_f32_s`. Emitting one opcode for the whole direction is what made an f32 module fail to validate.
    method _sitofp_opcode( $src, $dst ) {
        return ( $self->_convert_width($dst) == 32 ? 'f32' : 'f64' ) . '_convert_' . ( $self->_convert_width($src) == 32 ? 'i32' : 'i64' ) . '_s';
    }

    method _fptosi_opcode( $src, $dst ) {
        return ( $self->_convert_width($dst) == 32 ? 'i32' : 'i64' ) . '_trunc_' . ( $self->_convert_width($src) == 32 ? 'f32' : 'f64' ) . '_s';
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

    # Keep the same diagnostic prefix as the source-level gate. Include whatever identity the IR carries so a dump can
    # be matched back to the offending instruction, but never skip the rejection just because a hand-built instruction
    # has no source location.
    method _reject_wasm_thread($inst) {
        my @where;
        my $file = $inst->file // '';
        push @where, $file if length $file;
        my $line = $inst->line // 0;
        my $col  = $inst->col // 0;
        push @where, 'line ' . $line if $line;
        push @where, 'col ' . $col  if $col;
        my $name = $inst->name;
        push @where, $name if defined $name && length $name;
        push @where, $inst->opcode unless @where;
        Carp::croak( 'Shared-memory threads are not supported on Wasm targets at ' . join( ', ', @where ) );
    }
};
#
1;
