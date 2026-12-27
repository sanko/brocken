use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
#
class Brocken::Jenny::Codegen::ARM64 v0.0.1 {
    use List::Util ();
    use Brocken::Katsuro::Platform;
    use Brocken::Jenny::Codegen ();
    use Brocken::Jenny::Lowerer::ARM64;
    use Brocken::Jenny::RegAlloc;
    use Brocken::Jenny::MIR;
    use Brocken::Jenny::StackGuard;
    use Brocken::Jenny::FCB qw[fcb_layout];
    use Brocken::ICB;
    use Brocken::Jenny::Codegen::ARM64::Inst      qw[:all];
    use Brocken::Jenny::Codegen::ARM64::Encodings qw[:all];
    #
    field $platform : param;
    field $output : param = {};
    field $core_cache_token : param = '';
    #
    method set_core_cache_token ($token = '') { $core_cache_token = defined $token ? $token : ''; }
    #
    method emit_function($ir_func) {
        my $lowerer = Brocken::Jenny::Lowerer::ARM64->new( platform => $platform );
        my $mf      = $lowerer->lower($ir_func);
        my $alloc   = Brocken::Jenny::RegAlloc::LinearScan->new();
        my $int_res = $alloc->allocate( $mf, $platform, 0 );
        $alloc->insert_spill_code( $mf, $int_res->{spill_slots}, $int_res->{spill_temp}, $platform->stack_reg, 0, $int_res->{spill_addr_temp} );
        my $fp_res = $alloc->allocate( $mf, $platform, 1, $int_res->{spill_slots} );
        $alloc->insert_spill_code( $mf, $fp_res->{spill_slots}, $fp_res->{spill_temp}, $platform->stack_reg, 1, $fp_res->{spill_addr_temp} );
        my %assignment = ( $int_res->{assignment}->%*, $fp_res->{assignment}->%* );
        my %skip;
        @skip{ $platform->return_register, $platform->fp_return_register } = ( 1, 1 );
        my @gp_caller   = grep { !$skip{$_} } $platform->registers('caller')->@*;
        my @fp_caller   = grep { !$skip{$_} } $platform->fp_registers('caller')->@*;
        my $caller_base = $self->_caller_save_base( $int_res->{spill_slots}, $fp_res->{spill_slots} );
        $alloc->insert_caller_save_code( $mf, \@gp_caller, $platform->stack_reg, 0, $caller_base );
        $alloc->insert_caller_save_code( $mf, \@fp_caller, $platform->stack_reg, 1, $caller_base + scalar(@gp_caller) );
        $alloc->remove_redundant_moves( $mf, \%assignment );
        $alloc->remove_redundant_caller_restores($mf);
        $alloc->fix_entry_shuffle( $mf, \%assignment, $int_res->{spill_temp}, $platform->abi->fp_entry_shuffle_temp );
        $alloc->fix_call_shuffle( $mf, \%assignment, $int_res->{spill_temp}, $platform->abi->fp_entry_shuffle_temp );
        my %callee_seen;
        @callee_seen{ $int_res->{used_callee}->@* } = ();
        @callee_seen{ $fp_res->{used_callee}->@* }  = ();

        if ( $self->_has_fiber_ops_mf($mf) ) {
            $callee_seen{ $platform->fiber_reg } = 1;
        }
        my @used_callee = sort keys %callee_seen;
        my ($bytes) = $self->_encode( $mf, \%assignment, \@used_callee );
        $mf->release;
        return $bytes;
    }

    method emit_functions($ir_funcs) {
        state %core_cache;
        my $strip    = Brocken::Jenny::Codegen::output_option( $output, 'strip_runtime_lines' );
        my $dce      = Brocken::Jenny::Codegen::output_option( $output, 'dce' );
        my $abi      = Brocken::Jenny::Codegen::runtime_abi_options( $output, $platform );
        my $plat_key = Brocken::Jenny::Codegen::core_cache_key( $platform, $output, $core_cache_token );
        my @core_ir;
        my @user_ir;
        my $has_fiber   = 0;
        my $has_isolate = 0;
        my $has_gate    = 0;
        my $entry_index = -1;

        for my $i ( 0 .. $#$ir_funcs ) {
            my $func = $ir_funcs->[$i];
            next unless $func->blocks->@*;
            next if Brocken::Jenny::Codegen::_is_native_eh_helper( $func, $platform );
            if ( _is_core_runtime_func($func) ) {
                push @core_ir, $func;
            }
            else {
                push @user_ir, [ $i, $func ];
                $entry_index = $i if $func->name eq '_BROCKEN_ENTRY';
                $has_isolate ||= $self->_has_isolate_ops_ir($func);
                $has_gate    ||= $self->_has_gate_ops_ir($func);
            }
        }
        my $cached_core = $core_cache{$plat_key};
        if ( !$cached_core && @core_ir ) {
            $cached_core = Brocken::Jenny::Codegen::load_core_blobs_disk($plat_key) if length $core_cache_token;
            if ( !$cached_core ) {
                my @built_core;
                for my $func (@core_ir) {
                    my $lowerer = Brocken::Jenny::Lowerer::ARM64->new( platform => $platform );
                    my $mf      = $lowerer->lower($func);
                    my $blob    = $self->_emit_single_mf( $mf, $func->name );
                    $blob->{line_locs} = Brocken::Jenny::Codegen::_collect_line_locs( $func, $blob, $strip );
                    push @built_core, $blob;
                }
                $cached_core = \@built_core;
                Brocken::Jenny::Codegen::store_core_blobs_disk( $plat_key, $cached_core ) if length $core_cache_token;
            }
            $core_cache{$plat_key} = $cached_core;
        }
        my @user_blobs;
        my @user_mfs;
        for my $pair (@user_ir) {
            my ( $fn_i, $func ) = @$pair;
            my $lowerer = Brocken::Jenny::Lowerer::ARM64->new( platform => $platform );
            my $mf      = $lowerer->lower($func);
            $has_fiber ||= $self->_has_fiber_ops_mf($mf);
            push @user_mfs, [ $mf, $fn_i, $func->name, $func ];
        }
        my $emit_init = $has_fiber && $entry_index >= 0;
        for my $entry (@user_mfs) {
            my ( $mf, $fn_i, $fname, $ir_fn ) = @$entry;
            if ( $emit_init && $fn_i == $entry_index ) {
                $fname = '_real_main';
            }
            my $blob = $self->_emit_single_mf( $mf, $fname );
            $blob->{line_locs} = Brocken::Jenny::Codegen::_collect_line_locs( $ir_fn, $blob, $strip );
            push @user_blobs, $blob;
        }
        my @result;
        if ($cached_core) {
            push @result, map { _clone_arm64_blob($_) } @$cached_core;
        }
        push @result, @user_blobs;
        if ($emit_init) {
            my $init_mf = $self->_build_fiber_init_mf;
            unshift @result, $self->_emit_single_mf($init_mf);
        }
        if ($has_isolate) {
            my $tramp_mf = $self->_build_isolate_trampoline_mf;
            push @result, $self->_emit_single_mf($tramp_mf);
        }
        if ($has_gate) {
            my $gate_mf = $self->_build_gate_dispatch_mf;
            push @result, $self->_emit_single_mf($gate_mf);
        }
        if ( $dce || $abi->{abi_dce} || $abi->{runtime_mode} eq 'library' ) {
            @result = Brocken::Jenny::Codegen::prune_runtime_blobs( \@result, $abi )->@*;
        }
        return \@result;
    }

    method _emit_single_mf( $mf, $fname = undef ) {
        $fname //= $mf->name;
        my $alloc   = Brocken::Jenny::RegAlloc::LinearScan->new();
        my $int_res = $alloc->allocate( $mf, $platform, 0 );
        $alloc->insert_spill_code( $mf, $int_res->{spill_slots}, $int_res->{spill_temp}, $platform->stack_reg, 0, $int_res->{spill_addr_temp} );
        my $fp_res = $alloc->allocate( $mf, $platform, 1, $int_res->{spill_slots} );
        $alloc->insert_spill_code( $mf, $fp_res->{spill_slots}, $fp_res->{spill_temp}, $platform->stack_reg, 1, $fp_res->{spill_addr_temp} );
        my %assignment = ( $int_res->{assignment}->%*, $fp_res->{assignment}->%* );
        my %skip;
        @skip{ $platform->return_register, $platform->fp_return_register } = ( 1, 1 );
        my @gp_caller   = grep { !$skip{$_} } $platform->registers('caller')->@*;
        my @fp_caller   = grep { !$skip{$_} } $platform->fp_registers('caller')->@*;
        my $caller_base = $self->_caller_save_base( $int_res->{spill_slots}, $fp_res->{spill_slots} );
        $alloc->insert_caller_save_code( $mf, \@gp_caller, $platform->stack_reg, 0, $caller_base );
        $alloc->insert_caller_save_code( $mf, \@fp_caller, $platform->stack_reg, 1, $caller_base + scalar(@gp_caller) );
        $alloc->remove_redundant_moves( $mf, \%assignment );
        $alloc->remove_redundant_caller_restores($mf);
        $alloc->fix_entry_shuffle( $mf, \%assignment, $int_res->{spill_temp}, $platform->abi->fp_entry_shuffle_temp );
        $alloc->fix_call_shuffle( $mf, \%assignment, $int_res->{spill_temp}, $platform->abi->fp_entry_shuffle_temp );
        my %callee_seen;
        @callee_seen{ $int_res->{used_callee}->@* } = ();
        @callee_seen{ $fp_res->{used_callee}->@* }  = ();
        $callee_seen{ $platform->fiber_reg }        = 1 if $self->_has_fiber_ops_mf($mf);
        my @used_callee = sort keys %callee_seen;
        my %alloca_map;
        my %source_map;
        my ( $bytes, $func_fixups, $unwind_info ) = $self->_encode( $mf, \%assignment, \@used_callee, \%alloca_map, \%source_map );
        $mf->release;
        return {
            name       => $fname,
            bytes      => $bytes,
            fixups     => $func_fixups,
            alloca_map => \%alloca_map,
            source_map => \%source_map,
            unwind     => $unwind_info
        };
    }

    method _has_fiber_ops_mf($mf) {
        my $fiber_reg = $platform->fiber_reg;
        for my $mbb ( $mf->blocks->@* ) {
            for my $inst ( $mbb->instructions->@* ) {
                return 1 if $inst->opcode eq 'ctx_swap';
                if ( $inst->opcode eq 'mov' || $inst->opcode eq 'mv' ) {
                    my $dst = $inst->operands->[0];
                    if ( $dst->kind eq 'phys_reg' && $dst->value eq $fiber_reg ) {
                        return 1;
                    }
                }
            }
        }
        return 0;
    }

    # Include the worker-lifecycle ops here: ThreadDetach/ThreadId have no isolate call of their own, but still need
    # the trampoline and its runtime imports to be emitted. Yield/sleep/is_alive emit direct calls instead.
    method _has_isolate_ops_ir($func) {
        for my $block ( $func->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                return 1
                    if $inst->isa('Brocken::Lindsay::IR::Instruction::IsolateCreate') ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::IsolateJoin')      ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadCreate')     ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadJoin')       ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadDetach')     ||
                    $inst->isa('Brocken::Lindsay::IR::Instruction::ThreadId');
            }
        }
        return 0;
    }

    method _has_gate_ops_ir($func) {
        for my $block ( $func->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                if ( $inst->isa('Brocken::Lindsay::IR::Instruction::Call') && $inst->callee ) {
                    return 1 if $inst->callee->name eq '_brocken_gate_dispatch';
                }
            }
        }
        return 0;
    }

    method _build_isolate_trampoline_mf() {
        my $i64     = Brocken::Lindsay::IR::Type::i64();
        my $ptr     = Brocken::Lindsay::IR::Type::ptr();
        my $fcl     = fcb_layout($platform);
        my $mf      = Brocken::Jenny::MIR::MachineFunction->new( name => '_isolate_trampoline' );
        my $mbb     = Brocken::Jenny::MIR::MachineBasicBlock->new( name => 'entry' );
        my $arg_ptr = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%arg', type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ $arg_ptr, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x0' ) ],
                comment  => 'arg = x0'
            )
        );
        my $fcb_ptr = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%fcb', type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'load',
                operands =>
                    [ $fcb_ptr, Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => '%arg', disp => 0 }, type => $ptr ) ],
                comment => 'fcb = arg->fcb'
            )
        );
        my $icb_ptr = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%icb', type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'load',
                operands =>
                    [ $icb_ptr, Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => '%arg', disp => 8 }, type => $ptr ) ],
                comment => 'icb = arg->icb'
            )
        );

        # FCB.os_thread = icb
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'store',
                operands => [
                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => '%fcb', disp => $fcl->{os_thread} }, type => $ptr ),
                    $icb_ptr
                ],
                comment => 'FCB.os_thread = ICB'
            )
        );

        # The worker runs on this OS thread's stack, not in the creating frame. Reseed ICB.stack_limit from the
        # thread's own stack pointer, the same `sp - STACK_BUDGET` seeding _BROCKEN_ENTRY uses. The creating frame's
        # seed points at its private bookkeeping stack / main stack; on Linux and the BSDs a pthread stack sits below
        # the main stack, so comparing against that seed trips the guard on the worker's first instruction.
        Brocken::Jenny::StackGuard::seed_entry( $mbb, $icb_ptr, $platform );

        # x28 = fcb (fiber register)
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x28' ), $fcb_ptr ],
                comment  => 'init fiber register x28'
            )
        );

        # func_addr = FCB.resume_pc
        my $func_addr = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%func', type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'load',
                operands => [
                    $func_addr,
                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => '%fcb', disp => $fcl->{resume_pc} }, type => $ptr )
                ],
                comment => 'func = FCB.resume_pc'
            )
        );

        # Load up to 6 args from arg struct (offsets 16-56) into calling-convention registers
        my @arg_regs = qw(x0 x1 x2 x3 x4 x5);
        for my $ai ( 0 .. $#arg_regs ) {
            my $a_val = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => "%a$ai", type => $i64 );
            $mbb->add_instruction(
                Brocken::Jenny::MIR::MachineInstruction->new(
                    opcode   => 'load',
                    operands => [
                        $a_val,
                        Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => '%arg', disp => 16 + 8 * $ai }, type => $i64 )
                    ],
                    comment => "load arg$ai"
                )
            );
            $mbb->add_instruction(
                Brocken::Jenny::MIR::MachineInstruction->new(
                    opcode   => 'mov',
                    operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $arg_regs[$ai] ), $a_val ],
                    comment  => "arg$ai -> $arg_regs[$ai]"
                )
            );
        }

        # result = call_indirect func_addr
        my $result = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%ret', type => $i64 );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'call_indirect',
                operands => [ $result, $func_addr ],
                comment  => 'call user function'
            )
        );

        # return result
        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'ret', operands => [], comment => 'return' ) );
        $mf->add_block($mbb);
        return $mf;
    }

    # Build the _brocken_gate_dispatch trampoline.
    # Called by gate stubs: _brocken_gate_dispatch(ICB, gate_id, a0..a5) -> i64 Loads function pointer from
    # gate_table[gate_id] at ICB+112 and calls through it.
    method _build_gate_dispatch_mf() {
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        my $mf  = Brocken::Jenny::MIR::MachineFunction->new( name => '_brocken_gate_dispatch' );
        my $mbb = Brocken::Jenny::MIR::MachineBasicBlock->new( name => 'entry' );

        # Parameters: x0=ICB, x1=gate_id, x2=a0, x3=a1, x4=a2, x5=a3, stack: a4, a5 Save ICB to stack before clobbering
        # x0 for gate table load
        my $icb = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%icb', type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ $icb, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x0' ) ],
                comment  => 'ICB = x0'
            )
        );

        # Save gate_id (x1) before we might clobber it
        my $gate_id = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%gate_id', type => $i64 );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ $gate_id, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x1' ) ],
                comment  => 'gate_id = x1'
            )
        );

        # sub sp, 16 to make room for saved ICB (16-byte aligned)
        my $sp      = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'sp' );
        my $sixteen = Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 16, type => $i64 );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'sub',
                operands => [ $sp, $sixteen ],
                comment  => 'allocate stack slot for saved ICB (16-byte aligned)'
            )
        );
        my $saved_icb_mem = Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => 'sp', disp => 0 }, type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'store', operands => [ $saved_icb_mem, $icb ], comment => 'save ICB to stack' ) );

        # Load gate_table from ICB+112 (GATE_TABLE offset)
        my $gt     = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%gt', type => $ptr );
        my $gt_off = Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => '%icb', disp => Brocken::ICB::GATE_TABLE() },
            type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'load', operands => [ $gt, $gt_off ], comment => 'gate_table = ICB->gate_table' )
        );

        # fn_ptr_addr = gate_table + gate_id * 8
        my $fn_ptr_addr = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%fn_addr', type => $ptr );
        my $eight_c     = Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm',      value => 8,          type => $i64 );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mul',
                operands => [ $fn_ptr_addr, $gate_id, $eight_c ],
                comment  => 'offset = gate_id * 8'
            )
        );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'add',
                operands => [ $fn_ptr_addr, $gt, $fn_ptr_addr ],
                comment  => 'fn_addr = gate_table + offset'
            )
        );

        # Load function pointer from gate_table[gate_id]
        my $fn_ptr = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%fn', type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'load',
                operands =>
                    [ $fn_ptr, Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => '%fn_addr', disp => 0 }, type => $ptr ) ],
                comment => 'fn = *fn_addr'
            )
        );

        # Restore ICB from stack
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'load',
                operands => [ $icb, $saved_icb_mem ],
                comment  => 'restore ICB from stack'
            )
        );

        # Add sp, 16 to deallocate stack slot
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'add', operands => [ $sp, $sixteen ], comment => 'deallocate stack slot' ) );

        # Forward the stack arguments a4, a5 into the outgoing slots.  The prologue has moved sp down by total_frame,
        # so the callee would otherwise read them from deeper inside this trampoline's own frame.  The incoming values
        # are read off the entry stack pointer and re-stored into the outgoing area, which _compute_call_arg_frame
        # reserves ahead of the call.
        my $a4 = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%a4', type => $i64 );
        my $a5 = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%a5', type => $i64 );
        for my $i ( 0, 1 ) {
            my $arg = $i == 0 ? $a4 : $a5;
            my $in  = Brocken::Jenny::MIR::MachineOperand->new(
                kind  => 'mem',
                value => { base => $platform->stack_reg, disp => $platform->abi->stack_param_offset( 6 + $i ), raw => 'entry' },
                type  => $i64
            );
            my $out = Brocken::Jenny::MIR::MachineOperand->new(
                kind  => 'mem',
                value => { base => $platform->stack_reg, disp => $platform->abi->caller_stack_param_offset( 6 + $i ), raw => 'stack' },
                type  => $i64
            );
            $mbb->add_instruction(
                Brocken::Jenny::MIR::MachineInstruction->new(
                    opcode   => 'load',
                    operands => [ $arg, $in ],
                    comment  => 'read incoming a' . ( 4 + $i ) . ' from the caller frame'
                )
            );
            $mbb->add_instruction(
                Brocken::Jenny::MIR::MachineInstruction->new(
                    opcode   => 'store',
                    operands => [ $out, $arg ],
                    comment  => 'forward a' . ( 4 + $i ) . ' into the outgoing area'
                )
            );
        }

        # Re-set x0 = ICB for the called function (AAPCS64: x0 = first arg)
        my $x0 = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x0' );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ $x0, $icb ],
                comment  => 'x0 = ICB (first arg for called function)'
            )
        );

        # x1 = gate_id for called function (second arg)
        my $x1 = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x1' );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mov', operands => [ $x1, $gate_id ], comment => 'x1 = gate_id (second arg)' ) );

        # Arguments a0-a3 are already in x2-x5 (unchanged); a4, a5 have been copied into the outgoing area above.
        # call_indirect fn_ptr -- calls fn(ICB, gate_id, a0, a1, a2, a3, a4, a5)
        my $result = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%ret', type => $i64 );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'call_indirect',
                operands => [ $result, $fn_ptr ],
                comment  => 'call gate function'
            )
        );

        # Return result
        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'ret', operands => [], comment => 'return result' ) );
        $mf->add_block($mbb);
        return $mf;
    }

    method _build_fiber_init_mf() {
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        my $fcl = fcb_layout($platform);
        my $mf  = Brocken::Jenny::MIR::MachineFunction->new( name => 'main' );
        my $mbb = Brocken::Jenny::MIR::MachineBasicBlock->new( name => 'entry' );
        my $fcb = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%init.fcb', type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'alloca',
                operands => [ $fcb, Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $fcl->{size}, type => $i64 ) ],
                comment  => 'main fiber FCB'
            )
        );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'store',
                operands => [
                    Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => '%init.fcb', disp => $fcl->{self} }, type => $i64 ),
                    $fcb
                ],
                comment => 'FCB.self = FCB addr'
            )
        );

        # Forward the ICB the entry received from _start. _real_main's own prologue calls _init on this ICB, so the
        # wrapper must not substitute a fresh stack-allocated one: it would leave the heap cursor and every other ICB
        # field uninitialized, and bump_alloc would carve objects out of the entry stack over the return address.
        my $icb = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%init.icb', type => $ptr );
        my ($arg0) = $platform->abi->argument_locations( ['int'] )->@*;
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ $icb, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $arg0 ) ],
                comment  => 'main thread ICB = incoming heap base'
            )
        );

        # Store ICB pointer in FCB.os_thread slot
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'store',
                operands => [
                    Brocken::Jenny::MIR::MachineOperand->new(
                        kind  => 'mem',
                        value => { base => '%init.fcb', disp => $fcl->{os_thread} },
                        type  => $i64
                    ),
                    $icb
                ],
                comment => 'FCB.os_thread = &ICB'
            )
        );

        # Seed the main fiber's stack limit (FCB.stack_limit and ICB.stack_limit) from the current stack pointer so the
        # first fiber switch can hand the ICB to a child without losing the main thread's runway. Also put the ICB in
        # arg0, because _real_main takes it as its hidden first parameter.
        Brocken::Jenny::StackGuard::seed_main_fiber_limit( $mbb, $platform, '%init.fcb', '%init.icb' );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'x28' ), $fcb ],
                comment  => 'init fiber register x28'
            )
        );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'call_func',
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => '_real_main' ) ],
                comment  => 'call original main'
            )
        );
        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'ret', operands => [], comment => 'return to _start' ) );
        $mf->add_block($mbb);
        $mf->compute_cfg;
        return $mf;
    }

    method _encode( $mf, $assignment, $used_callee, $alloca_map = undef, $source_map = undef, $reserved = [] ) {
        my $bytes        = '';
        my $alloca_frame = 0;
        my $total_alloca = 0;
        my $is_leaf      = 1;
        my $spill_frame  = $self->_compute_spill_frame( $mf, $platform->stack_reg );
        for my $mbb ( $mf->blocks->@* ) {
            for my $inst ( $mbb->instructions->@* ) {
                $is_leaf = 0 if $inst->opcode eq 'call_func' || $inst->opcode eq 'call_indirect';
                if ( $inst->opcode eq 'alloca' ) {
                    my ( undef, $src ) = $inst->operands->@*;
                    $total_alloca += $src->value;
                    $total_alloca = ( $total_alloca + 15 ) & ~15;
                }
            }
        }
        my @to_save = $used_callee->@*;
        push @to_save, 'x29';    # Always save frame pointer for backtrace support
        if ( !$is_leaf ) {
            push @to_save, 'x30';
        }
        my $callee_size = scalar(@to_save) * 8;

        # The outgoing argument area sits at the bottom of the frame, below the spill slots, because the callee reads
        # those arguments from the entry stack pointer and `bl` does not move it.
        my $call_arg_frame = $self->_compute_call_arg_frame( $mf, $platform->stack_reg );
        my $unified_frame  = ( $callee_size + $spill_frame + $call_arg_frame + 15 ) & ~15;
        my $extra_frame    = $unified_frame - $callee_size;
        my $aligned_alloca = ( $total_alloca + 15 ) & ~15;
        if ( $aligned_alloca > 0 && $extra_frame < 8 ) {
            $unified_frame += 16;
            $extra_frame = $unified_frame - $callee_size;
        }
        my $total_frame = $unified_frame + $aligned_alloca;
        $alloca_frame = $unified_frame;

        # An incoming argument is measured from the stack pointer as it was on entry; the prologue has since moved it
        # down by the whole frame, so the bias is added back.  A spill slot is nominally placed where the allocator
        # asked, which is inside the spill area, so it is lifted above the outgoing area that now sits below it.  An
        # outgoing argument is already where it belongs.
        my $final_disp = sub ($addr) {
            my $disp = $addr->{disp} // 0;
            return $disp unless defined $addr->{base} && !ref $addr->{base} && $addr->{base} eq $platform->stack_reg;
            return $disp + $total_frame if ( $addr->{raw} // '' ) eq 'entry';
            return $disp                if $addr->{raw};
            return $disp + $call_arg_frame;
        };
        my $reg_id = sub ($r) {
            return 31 if $r eq 'sp';
            return $1 if $r =~ /^[xw](\d+)$/;
            return $1 if $r =~ /^v(\d+)$/;
            return 0;
        };
        state $phys_re = do {
            my @regs = $platform->registers('available')->@*;
            my $pat  = join '|', map quotemeta, @regs;
            qr/^($pat)$/;
        };

        # The base of a memory operand is a virtual register for an ordinary spill slot, because the lowerer
        # materializes the address with an `add` before using it.  A raw one names the physical stack register instead,
        # and the available-register set deliberately does not contain it, so it has to be recognized here: looked up in
        # the allocation table as if it were a virtual register, sp resolved to whatever register the allocator had
        # handed out under that name, and the argument load went to the wrong place.
        my $base_kind = sub ($name) {
            return 'phys_reg' if !ref $name && $name eq $platform->stack_reg;
            return ref $name || $name !~ $phys_re ? 'virt_reg' : 'phys_reg';
        };
        my $current_opcode = '';
        my $resolve        = sub ($op) {
            return $assignment->{ $op->value } // $op->value if $op->kind eq 'virt_reg';
            return $op->value                                if $op->kind eq 'phys_reg';
            die "Unexpected operand kind: " . $op->kind . " (value=" . ( $op->value // 'undef' ) . ") in opcode=$current_opcode";
        };

        # A register the allocator took out of the pool for its own spill reloads.  Those reloads use them as the
        # destination of a spilled result, so a scratch picked for an immediate or a memory source must not be one of
        # them while the instruction that reads it runs: it would overwrite the value that instruction is about to read.
        my %reserved = map { $_ => 1 } grep {defined} @$reserved;

        # A register holding no virtual register anywhere in this function is free for the duration of a single
        # instruction.  A scratch must also avoid the registers the current instruction reads or writes, which the
        # caller passes in @forbidden.  A function that keeps enough values live assigns every caller register, so
        # the allocator's reload scratch is the fallback: it is live only for the instruction that lists it in
        # @forbidden.
        my $pick_scratch = sub (@forbidden) {
            my %forbid = map { $_ => 1 } grep {defined} @forbidden;
            my %used;
            @used{ values %$assignment } = ();
            $used{$_} = 1 for sort keys %reserved;
            for my $r ( $platform->registers('caller')->@* ) {
                return $r unless exists $used{$r} || $forbid{$r};
            }
            for my $r ( grep {defined} @$reserved ) {
                return $r unless $forbid{$r};
            }
            return undef;
        };

        # A spilled virtual register reaches the back end as a memory operand, and when both the source and the
        # destination of an arithmetic, logical or comparison instruction are spilled the source is left as a memory
        # operand rather than reloaded, because these are the opcodes the spiller will hand memory to.  None of their
        # encodings has a memory form here, so the value is pulled into a scratch register first and the register form
        # is emitted.
        my $load_mem_scratch = sub ( $mem, $what, @extra_forbidden ) {
            my $addr   = $mem->value;
            my $base_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => $base_kind->( $addr->{base} ), value => $addr->{base} ) );
            my $bid    = $reg_id->($base_r);
            my @forbid = ( $base_r, @extra_forbidden );
            push @forbid, $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) )
                if defined $addr->{index};
            my $tmp_r = $pick_scratch->(@forbid);
            die "no temp register for the memory source of $what" unless $tmp_r;
            my $tid = $reg_id->($tmp_r);

            if ( defined $addr->{index} ) {
                my $index_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                my $iid     = $reg_id->($index_r);
                $bytes .= pack( 'V', LDR_64_REG | ( $iid << 16 ) | ( $bid << 5 ) | $tid );
            }
            else {
                my $disp = $final_disp->($addr);

                # Spill slots and frame sizes are multiples of 8, which is the scale LDR_64 wants.
                $bytes .= pack( 'V', LDR_64 | ( ( $disp >> 3 ) << 10 ) | ( $bid << 5 ) | $tid );
            }
            return $tid;
        };
        if ( $total_frame > 0 ) {

            # Windows ARM64 requires stack probing for frames > 4KB to
            # ensure the guard page is expanded one page at a time.
            if ( $platform->is_windows && $total_frame > 4096 ) {
                my $pages     = int( $total_frame / 4096 );
                my $remainder = $total_frame % 4096;
                if ( $pages > 0 ) {
                    my $emitted = 0;
                    for my $hw ( 0 .. 3 ) {
                        my $chunk = ( $pages >> ( $hw * 16 ) ) & 0xFFFF;
                        if ( $chunk || !$emitted ) {
                            my $base = $emitted ? MOVK_64 : MOVZ_64;
                            $bytes .= pack( 'V', SF | $base | ( $chunk << 5 ) | ( $hw << 21 ) | 16 );
                            $emitted = 1;
                        }
                    }
                    my $loop_start = length $bytes;
                    $bytes .= pack( 'V', SUB_SP | ( 1 << 10 ) | ( 1 << 22 ) );
                    $bytes .= pack( 'V', LDR_64 | ( 31 << 5 ) | 31 );
                    $bytes .= pack( 'V', ( SUB_IMM | SF ) | ( 1 << 10 ) | ( 16 << 5 ) | 16 );
                    my $imm19 = ( ( $loop_start - length($bytes) ) >> 2 ) & 0x7FFFF;
                    $bytes .= pack( 'V', CBNZ | ( $imm19 << 5 ) | 16 );
                }
                if ( $remainder > 0 ) {
                    $bytes .= pack( 'V', SUB_SP | ( $remainder << 10 ) );
                }
            }
            else {
                my $frame = $total_frame;
                if ( $frame <= 0xFFF ) {
                    $bytes .= pack( 'V', SUB_SP | ( $frame << 10 ) );
                }
                else {
                    my $hi = $frame >> 12;
                    my $lo = $frame & 0xFFF;
                    $bytes .= pack( 'V', SUB_SP | ( $hi << 10 ) | ( 1 << 22 ) );
                    $bytes .= pack( 'V', SUB_SP | ( $lo << 10 ) ) if $lo;
                }
            }
            for my $i ( 0 .. $#to_save ) {
                my $reg   = $to_save[$i];
                my $rid   = $reg_id->($reg);
                my $base  = $reg =~ /^v/ ? FSTR_64 : STR_64;
                my $imm12 = ( $extra_frame + $i * 8 ) >> 3;
                $bytes .= pack( 'V', $base | ( $imm12 << 10 ) | ( 31 << 5 ) | $rid );
            }

            # Set x29 to point to saved x29 (frame pointer for backtrace)
            my $fp_idx = 0;
            for my $i ( 0 .. $#to_save ) {
                $fp_idx = $i if $to_save[$i] eq 'x29';
            }
            my $fp_off = $extra_frame + $fp_idx * 8;
            if ( $fp_off <= 0xFFF ) {
                $bytes .= pack( 'V', ADD_IMM_64 | ( 31 << 5 ) | 29 | ( $fp_off << 10 ) );
            }
            else {
                my $hi = $fp_off >> 12;
                my $lo = $fp_off & 0xFFF;
                $bytes .= pack( 'V', ADD_IMM_64 | ( 31 << 5 ) | 29 | ( $hi << 10 ) | ( 1 << 22 ) );
                $bytes .= pack( 'V', ADD_IMM_64 | ( 29 << 5 ) | 29 | ( $lo << 10 ) ) if $lo;
            }
        }
        my %labels;
        my @fixups;
        my @func_fixups;
        my $current_offset = sub { return length $bytes };
        for my $mbb ( $mf->blocks->@* ) {
            for my $inst ( $mbb->instructions->@* ) {
                if ( $source_map && $inst->ir_inst_idx >= 0 && !exists $source_map->{ $inst->ir_inst_idx } ) {
                    $source_map->{ $inst->ir_inst_idx } = length($bytes);
                }
                my $opcode = $inst->opcode;
                $current_opcode = $opcode;
                my ( $dst, $src ) = $inst->operands->@*;
                if ( $opcode eq 'label' ) {
                    $labels{ $dst->value } = $current_offset->();
                }
                elsif ( $opcode eq 'jmp' ) {
                    push @fixups, { offset => $current_offset->(), type => 'b', target => $dst->value };
                    $bytes .= pack( 'V', B );
                }
                elsif ( $opcode eq 'beq' || $opcode eq 'bne' ) {
                    my $cond_r = $resolve->($dst);
                    my $cid    = $reg_id->($cond_r);
                    my $base   = ( $opcode eq 'bne' ? CBNZ : CBZ );
                    push @fixups, { offset => $current_offset->(), type => 'cbz', target => $src->value, rid => $cid, base => $base };
                    $bytes .= pack( 'V', $base | $cid );
                }
                elsif ( $opcode eq 'mov' || $opcode eq 'mv' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    if ( $src->kind eq 'imm' ) {
                        my $bits    = $dst->type      ? $dst->type->bits : 64;
                        my $sf      = ( $bits >= 64 ) ? SF               : 0x00000000;
                        my $value   = $src->value;
                        my $max_hw  = int( ( $bits + 15 ) / 16 ) - 1;
                        my $emitted = 0;
                        for my $hw ( 0 .. $max_hw ) {
                            my $chunk = ( $value >> ( $hw * 16 ) ) & 0xFFFF;
                            if ( $chunk || !$emitted ) {
                                my $base = $emitted ? MOVK_32 : MOVZ_32;
                                $bytes .= pack( 'V', $sf | $base | ( $chunk << 5 ) | ( $hw << 21 ) | $did );
                                $emitted = 1;
                            }
                        }
                    }
                    else {
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $bits  = $dst->type ? $dst->type->bits : 64;
                        if ( $sid == 31 || $did == 31 ) {

                            # Register 31 is both XZR (zero) and SP, picked by encoding: the ORR alias MOV
                            # uses the XZR reading, so `mov dst, sp` silently becomes `mov dst, xzr` and
                            # zeroes the stack pointer.  The stack guards move sp into a virtual register
                            # at every function entry, so that reading turned every guarded call into a
                            # spurious overflow that returned 0.  ADD #0 is the standard SP-aware move:
                            # in ADD immediate both Rd and Rn read 31 as SP.
                            my $op = ( $bits >= 64 ) ? ADD_IMM_64 : ADD_IMM;
                            $bytes .= pack( 'V', $op | ( $sid << 5 ) | $did );
                        }
                        else {
                            my $op = ( $bits >= 64 ) ? MOV_X : MOV_W;
                            $bytes .= pack( 'V', $op | ( $sid << 16 ) | $did );
                        }
                    }
                }
                elsif ( $opcode eq 'movzx' ) {
                    my $src_bits = $src->type ? $src->type->bits : 64;
                    my $dst_r    = $resolve->($dst);
                    my $did      = $reg_id->($dst_r);
                    my $src_r    = $resolve->($src);
                    my $sid      = $reg_id->($src_r);
                    if ( $src_bits >= 32 ) {

                        # 32-bit zext: MOV Wd, Wn (zeros upper 32)
                        $bytes .= pack( 'V', 0x2A0003E0 | ( $sid << 16 ) | $did );
                    }
                    elsif ( $src_bits >= 16 ) {

                        # UXTH Wd, Wn (UBFM Wd, Wn, #0, #15; Rn at bits 9:5)
                        $bytes .= pack( 'V', 0x53003C00 | ( $sid << 5 ) | $did );
                    }
                    else {
                        # UXTB Wd, Wn (UBFM Wd, Wn, #0, #7; Rn at bits 9:5)
                        $bytes .= pack( 'V', 0x53001C00 | ( $sid << 5 ) | $did );
                    }
                }
                elsif ( $opcode eq 'movsx' ) {
                    my $src_bits = $src->type ? $src->type->bits : 64;
                    my $dst_bits = $dst->type ? $dst->type->bits : 64;
                    my $dst_r    = $resolve->($dst);
                    my $did      = $reg_id->($dst_r);
                    my $src_r    = $resolve->($src);
                    my $sid      = $reg_id->($src_r);
                    if ( $src_bits >= 32 ) {

                        # SXTW Xd, Wn (SBFM Xd, Xn, #0, #31; Rn at bits 9:5)
                        $bytes .= pack( 'V', 0x93407C00 | ( $sid << 5 ) | $did );
                    }
                    elsif ( $src_bits >= 16 ) {

                        # SXTH Xd/Wd, Wn - use Xd (sf=1, N=1) when dst is 64-bit
                        if ( $dst_bits >= 64 ) {
                            $bytes .= pack( 'V', 0x93403C00 | ( $sid << 5 ) | $did );
                        }
                        else {
                            $bytes .= pack( 'V', 0x13003C00 | ( $sid << 5 ) | $did );
                        }
                    }
                    else {
                        # SXTB Xd/Wd, Wn - use Xd (sf=1, N=1) when dst is 64-bit
                        if ( $dst_bits >= 64 ) {
                            $bytes .= pack( 'V', 0x93401C00 | ( $sid << 5 ) | $did );
                        }
                        else {
                            $bytes .= pack( 'V', 0x13001C00 | ( $sid << 5 ) | $did );
                        }
                    }
                }
                elsif ( $opcode eq 'add' ||
                    $opcode eq 'sub'   ||
                    $opcode eq 'and'   ||
                    $opcode eq 'or'    ||
                    $opcode eq 'xor'   ||
                    $opcode eq 'mul'   ||
                    $opcode eq 'umulh' ||
                    $opcode eq 'udiv'  ||
                    $opcode eq 'sdiv'  ||
                    $opcode eq 'adc'   ||
                    $opcode eq 'sbb' ) {
                    my $dst_r  = $resolve->($dst);
                    my $did    = $reg_id->($dst_r);
                    my $bits   = $dst->type ? $dst->type->bits : 64;    # width-aware
                    my %reg_op = (
                        add   => ( $bits >= 64 ? ADD_X : ADD_W ),
                        sub   => ( $bits >= 64 ? SUB_X : SUB_W ),
                        and   => ( $bits >= 64 ? AND_X : AND_W ),
                        or    => ( $bits >= 64 ? ORR_X : ORR_W ),
                        xor   => ( $bits >= 64 ? EOR_X : EOR_W ),
                        mul   => ( $bits >= 64 ? MUL_X : MUL_W ),
                        umulh => UMULH_X,
                        udiv  => ( $bits >= 64 ? UDIV_X : UDIV_W ),
                        sdiv  => ( $bits >= 64 ? SDIV_X : SDIV_W ),
                        adc   => ADCS_X,
                        sbb   => SBCS_X
                    );
                    if ( $src->kind eq 'imm' && ( $opcode eq 'add' || $opcode eq 'sub' ) ) {
                        my $v = $src->value;
                        if ( ( $v >= 0 && $v <= 4095 ) || ( $v % 4096 == 0 && ( $v >> 12 ) <= 4095 ) ) {
                            my $sf    = ( $bits >= 64 ) ? SF : 0x00000000;
                            my $op    = $sf | ( $opcode eq 'add' ? ADD_IMM : SUB_IMM );
                            my $imm12 = $v;
                            my $shift = 0;
                            if ( $imm12 > 4095 ) {
                                $shift = 1 << 22;
                                $imm12 >>= 12;
                            }
                            $imm12 &= 0xFFF;
                            $bytes .= pack( 'V', $op | $shift | ( $imm12 << 10 ) | ( $did << 5 ) | $did );
                        }
                        else {
                            # Load large immediate into a temp register, then use register form
                            my $tmp_r = $pick_scratch->($dst_r);
                            die 'no temp register for imm operand' unless $tmp_r;
                            my $sid = $reg_id->($tmp_r);
                            if ( $v >= 0 && $v <= 65535 ) {
                                $bytes .= pack( 'V', MOVZ_64 | ( ( $v & 0xFFFF ) << 5 ) | $sid );
                            }
                            else {
                                $bytes .= pack( 'V', MOVZ_64 | ( ( $v & 0xFFFF ) << 5 ) | $sid );
                                $v = unpack( 'Q', pack( 'q', $v ) );
                                $v >>= 16;
                                my $hw = 1;
                                while ($v) {
                                    $bytes .= pack( 'V', MOVK_64 | ( ( $v & 0xFFFF ) << 5 ) | ( $hw << 21 ) | $sid );
                                    $v >>= 16;
                                    $hw++;
                                }
                            }
                            my $op = $reg_op{$opcode};
                            $bytes .= pack( 'V', $op | ( $sid << 16 ) | ( $did << 5 ) | $did );
                        }
                    }
                    elsif ( $src->kind eq 'imm' ) {

                        # Non-add/sub opcode with imm: load into temp register
                        my $tmp_r = $pick_scratch->($dst_r);
                        die 'no temp register for imm operand' unless $tmp_r;
                        my $sid = $reg_id->($tmp_r);
                        my $v   = $src->value;
                        if ( $v >= 0 && $v <= 65535 ) {
                            $bytes .= pack( 'V', MOVZ_64 | ( ( $v & 0xFFFF ) << 5 ) | $sid );
                        }
                        else {
                            $bytes .= pack( 'V', MOVZ_64 | ( ( $v & 0xFFFF ) << 5 ) | $sid );
                            $v = unpack( 'Q', pack( 'q', $v ) );
                            $v >>= 16;
                            my $hw = 1;
                            while ($v) {
                                $bytes .= pack( 'V', MOVK_64 | ( ( $v & 0xFFFF ) << 5 ) | ( $hw << 21 ) | $sid );
                                $v >>= 16;
                                $hw++;
                            }
                        }
                        my $op = $reg_op{$opcode};
                        $bytes .= pack( 'V', $op | ( $sid << 16 ) | ( $did << 5 ) | $did );
                    }
                    else {
                        my $sid = $src->kind eq 'mem' ? $load_mem_scratch->( $src, $opcode, $dst_r ) : $reg_id->( $resolve->($src) );
                        my $op  = $reg_op{$opcode};
                        $bytes .= pack( 'V', $op | ( $sid << 16 ) | ( $did << 5 ) | $did );
                    }
                }
                elsif ( $opcode eq 'shl' || $opcode eq 'lshr' || $opcode eq 'ashr' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $bits  = $dst->type ? $dst->type->bits : 64;
                    my $is_w  = $bits < 64;
                    my $mask  = $is_w ? 0x1F : 0x3F;
                    my $msb   = $is_w ? 31   : 63;
                    if ( $src->kind eq 'imm' ) {
                        my $imm = $src->value;
                        if ( $opcode eq 'shl' ) {
                            my $immr = ( ( $is_w ? 32 : 64 ) - $imm ) & $mask;
                            my $imms = ( $msb - $imm ) & $mask;
                            my $base = $is_w ? UBFM_W : UBFM;
                            $bytes .= pack( 'V', $base | ( $immr << 16 ) | ( $imms << 10 ) | ( $did << 5 ) | $did );
                        }
                        elsif ( $opcode eq 'lshr' ) {
                            my $base = $is_w ? UBFM_W : UBFM;
                            $bytes .= pack( 'V', $base | ( $imm << 16 ) | ( $msb << 10 ) | ( $did << 5 ) | $did );
                        }
                        else {
                            my $base = $is_w ? SBFM_W : SBFM;
                            $bytes .= pack( 'V', $base | ( $imm << 16 ) | ( $msb << 10 ) | ( $did << 5 ) | $did );
                        }
                    }
                    else {
                        my $src_r  = $resolve->($src);
                        my $sid    = $reg_id->($src_r);
                        my %base_w = ( shl => 0x1AC02000, lshr => 0x1AC02400, ashr => 0x1AC02800 );
                        my %base_x = ( shl => 0x9AC02000, lshr => 0x9AC02400, ashr => 0x9AC02800 );
                        my %base   = $is_w ? %base_w : %base_x;
                        if ( $sid == $did ) {
                            my %used;
                            @used{ values %$assignment } = ();
                            my $tmp_r;
                            for my $r ( $platform->registers('caller')->@* ) { $tmp_r = $r, last unless exists $used{$r} }
                            die 'no temp register for shift operand' unless $tmp_r;
                            my $tid = $reg_id->($tmp_r);
                            $bytes .= pack( 'V', 0xAA000000 | ( $sid << 16 ) | ( 0x1F << 5 ) | $tid );
                            $sid = $tid;
                        }
                        $bytes .= pack( 'V', $base{$opcode} | ( $sid << 16 ) | ( $did << 5 ) | $did );
                    }
                }
                elsif ( $opcode eq 'alloca' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $size  = $src->value;
                    my $off   = $alloca_frame;
                    $alloca_map->{ $dst->value } = $off if $alloca_map;

                    # The static alloca lives at a fixed offset from the entry stack pointer, which is where the
                    # prologue left sp.
                    my $rn = 31;
                    if ( $off >= 0 && $off <= 0xFFF ) {
                        $bytes .= pack( 'V', ADD_IMM_64 | ( $rn << 5 ) | $did | ( $off << 10 ) );
                    }
                    else {
                        my $value   = $off;
                        my $emitted = 0;
                        for my $hw ( 0 .. 3 ) {
                            my $chunk = ( $value >> ( $hw * 16 ) ) & 0xFFFF;
                            if ( $chunk || !$emitted ) {
                                my $base = $emitted ? MOVK_64 : MOVZ_64;
                                $bytes .= pack( 'V', SF | $base | ( $chunk << 5 ) | ( $hw << 21 ) | $did );
                                $emitted = 1;
                            }
                        }
                        $bytes .= pack( 'V', ADD_X_EXT | ( $did << 16 ) | ( UXTX_OPT << 13 ) | ( $rn << 5 ) | $did );
                    }
                    $alloca_frame += $size;
                    $alloca_frame = ( $alloca_frame + 15 ) & ~15;
                }
                elsif ( $opcode eq 'load' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $addr  = $src->value;
                    my $base_r
                        = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => $base_kind->( $addr->{base} ), value => $addr->{base} ) );
                    my $bid    = $reg_id->($base_r);
                    my $bits   = ( $src->type && $src->type->kind eq 'int' ) ? $src->type->bits   : 64;
                    my $signed = $src->type && $src->type->kind eq 'int'     ? $src->type->signed : 1;
                    if ( defined $addr->{index} ) {
                        my $index_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                        my $iid     = $reg_id->($index_r);
                        my $reg_op  = $bits >= 64 ? LDR_64_REG :
                            ( $bits >= 32 ? LDR_32_REG : ( $bits >= 16 ? ( $signed ? LDRSH_REG : LDRH_REG ) : ( $signed ? LDRSB_REG : LDRB_REG ) ) );
                        $bytes .= pack( 'V', $reg_op | ( $iid << 16 ) | ( $bid << 5 ) | $did );
                    }
                    else {
                        my $disp  = $final_disp->($addr);
                        my $scale = $bits >= 64 ? 3 : ( $bits >= 32 ? 2 : ( $bits >= 16 ? 1 : 0 ) );
                        my $imm12 = $disp >> $scale;
                        my $base  = $bits >= 64 ? LDR_64 :
                            ( $bits >= 32 ? LDR_32 : ( $bits >= 16 ? ( $signed ? LDRSH : LDRH ) : ( $signed ? LDRSB : LDRB ) ) );
                        $bytes .= pack( 'V', $base | ( $imm12 << 10 ) | ( $bid << 5 ) | $did );
                    }
                }
                elsif ( $opcode eq 'store' ) {
                    my $src_r = $resolve->($src);
                    my $sid   = $reg_id->($src_r);
                    my $addr  = $dst->value;
                    my $base_r
                        = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => $base_kind->( $addr->{base} ), value => $addr->{base} ) );
                    my $bid  = $reg_id->($base_r);
                    my $bits = ( $dst->type && $dst->type->kind eq 'int' ) ? $dst->type->bits : 64;
                    if ( defined $addr->{index} ) {
                        my $index_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                        my $iid     = $reg_id->($index_r);
                        my $reg_op  = $bits >= 64 ? STR_64_REG : ( $bits >= 32 ? STR_32_REG : ( $bits >= 16 ? STRH_REG : STRB_REG ) );
                        $bytes .= pack( 'V', $reg_op | ( $iid << 16 ) | ( $bid << 5 ) | $sid );
                    }
                    else {
                        my $disp  = $final_disp->($addr);
                        my $scale = $bits >= 64 ? 3 : ( $bits >= 32 ? 2 : ( $bits >= 16 ? 1 : 0 ) );
                        my $imm12 = $disp >> $scale;
                        my $base  = $bits >= 64 ? STR_64 : ( $bits >= 32 ? STR_32 : ( $bits >= 16 ? STRH : STRB ) );
                        $bytes .= pack( 'V', $base | ( $imm12 << 10 ) | ( $bid << 5 ) | $sid );
                    }
                }
                elsif ( $opcode eq 'store_imm' ) {
                    my ( $mem, $imm ) = $inst->operands->@*;
                    my $addr = $mem->value;
                    my $base_r
                        = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => $base_kind->( $addr->{base} ), value => $addr->{base} ) );
                    my $bid  = $reg_id->($base_r);
                    my $bits = ( $mem->type && $mem->type->kind eq 'int' ) ? $mem->type->bits : 64;

                    # find a temporary register not in use
                    my %used;
                    @used{ values %$assignment } = ();
                    my $tmp_r;
                    for my $r ( $platform->registers('caller')->@* ) { $tmp_r = $r, last unless exists $used{$r} }
                    die 'no temp register for store_imm' unless $tmp_r;
                    my $tid     = $reg_id->($tmp_r);
                    my $imm_val = $imm->value;
                    my $max_hw  = int( ( $bits + 15 ) / 16 ) - 1;

                    for my $hw ( 0 .. $max_hw ) {
                        my $chunk = ( $imm_val >> ( $hw * 16 ) ) & 0xFFFF;
                        if ( $chunk || $hw == 0 ) {
                            my $base = $hw == 0 ? ( $bits >= 64 ? MOVZ_64 : MOVZ_32 ) : ( $bits >= 64 ? MOVK_64 : MOVK_32 );
                            $bytes .= pack( 'V', $base | ( $chunk << 5 ) | ( $hw << 21 ) | $tid );
                        }
                    }
                    if ( defined $addr->{index} ) {
                        my $index_r  = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                        my $iid      = $reg_id->($index_r);
                        my $str_base = $bits >= 64 ? STR_64_REG : ( $bits >= 32 ? STR_32_REG : ( $bits >= 16 ? STRH_REG : STRB_REG ) );
                        $bytes .= pack( 'V', $str_base | ( $iid << 16 ) | ( $bid << 5 ) | $tid );
                    }
                    else {
                        my $disp     = $final_disp->($addr);
                        my $scale    = $bits >= 64 ? 3 : ( $bits >= 32 ? 2 : ( $bits >= 16 ? 1 : 0 ) );
                        my $imm12    = $disp >> $scale;
                        my $str_base = $bits >= 64 ? STR_64 : ( $bits >= 32 ? STR_32 : ( $bits >= 16 ? STRH : STRB ) );
                        $bytes .= pack( 'V', $str_base | ( $imm12 << 10 ) | ( $bid << 5 ) | $tid );
                    }
                }
                elsif ( $opcode eq 'cmp' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $bits  = $dst->type      ? $dst->type->bits : 64;
                    my $sf    = ( $bits >= 64 ) ? SF               : 0x00000000;
                    if ( $src->kind eq 'imm' ) {
                        my $v = $src->value;
                        if ( ( $v >= 0 && $v <= 4095 ) || ( $v % 4096 == 0 && ( $v >> 12 ) <= 4095 ) ) {
                            my $imm12 = $v;
                            my $shift = 0;
                            if ( $imm12 > 4095 ) {
                                $shift = 1 << 22;
                                $imm12 >>= 12;
                            }
                            $imm12 &= 0xFFF;
                            $bytes .= pack( 'V', $sf | CMP_IMM | $shift | ( $imm12 << 10 ) | ( $did << 5 ) );
                        }
                        else {
                            # Load large immediate into temp register, then use register form
                            my %used;
                            @used{ values %$assignment } = ();
                            my $tmp_r;
                            for my $r ( $platform->registers('caller')->@* ) { $tmp_r = $r, last unless exists $used{$r} }
                            die 'no temp register for imm operand' unless $tmp_r;
                            my $sid = $reg_id->($tmp_r);
                            if ( $v >= 0 && $v <= 65535 ) {
                                $bytes .= pack( 'V', MOVZ_64 | ( ( $v & 0xFFFF ) << 5 ) | $sid );
                            }
                            else {
                                $bytes .= pack( 'V', MOVZ_64 | ( ( $v & 0xFFFF ) << 5 ) | $sid );
                                $v = unpack( 'Q', pack( 'q', $v ) );
                                $v >>= 16;
                                my $hw = 1;
                                while ($v) {
                                    $bytes .= pack( 'V', MOVK_64 | ( ( $v & 0xFFFF ) << 5 ) | ( $hw << 21 ) | $sid );
                                    $v >>= 16;
                                    $hw++;
                                }
                            }
                            $bytes .= pack( 'V', $sf | CMP_REG | ( $sid << 16 ) | ( $did << 5 ) );
                        }
                    }
                    else {
                        my $sid = $src->kind eq 'mem' ? $load_mem_scratch->( $src, $opcode, $dst_r ) : $reg_id->( $resolve->($src) );
                        $bytes .= pack( 'V', $sf | CMP_REG | ( $sid << 16 ) | ( $did << 5 ) );
                    }
                }
                elsif ( $opcode eq 'cset_eq' ||
                    $opcode eq 'cset_ne' ||
                    $opcode eq 'cset_lt' ||
                    $opcode eq 'cset_gt' ||
                    $opcode eq 'cset_le' ||
                    $opcode eq 'cset_ge' ||
                    $opcode eq 'cset_cc' ||
                    $opcode eq 'cset_cs' ||
                    $opcode eq 'cset_hi' ||
                    $opcode eq 'cset_ls' ||
                    $opcode eq 'cset_vc' ||
                    $opcode eq 'cset_vs' ) {
                    my %arm_cond = (
                        cset_eq => 1,
                        cset_ne => 0,
                        cset_lt => 0xA,
                        cset_gt => 0xD,
                        cset_le => 0xC,
                        cset_ge => 0xB,
                        cset_cc => 2,
                        cset_cs => 3,
                        cset_hi => 9,
                        cset_ls => 8,
                        cset_vc => 6,
                        cset_vs => 7
                    );
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $cond  = $arm_cond{$opcode};
                    $bytes .= pack( 'V', CSINC | ( 31 << 16 ) | ( $cond << 12 ) | ( 31 << 5 ) | $did );
                }
                elsif ( $opcode eq 'sltu' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $src_r = $resolve->($src);
                    my $sid   = $reg_id->($src_r);
                    $bytes .= pack( 'V', SF | CMP_REG | ( $sid << 16 ) | ( $did << 5 ) );
                    $bytes .= pack( 'V', CSINC | ( 31 << 16 ) | ( 2 << 12 ) | ( 31 << 5 ) | $did );
                }
                elsif ( $opcode eq 'fload' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $addr  = $src->value;
                    my $base_r
                        = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => $base_kind->( $addr->{base} ), value => $addr->{base} ) );
                    my $bid  = $reg_id->($base_r);
                    my $bits = $dst->type ? $dst->type->bits : 64;
                    if ( defined $addr->{index} ) {
                        my $index_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                        my $iid     = $reg_id->($index_r);
                        my $reg_op  = $bits == 32 ? FLDR_32_REG : FLDR_64_REG;
                        $bytes .= pack( 'V', $reg_op | ( $iid << 16 ) | ( $bid << 5 ) | $did );
                    }
                    else {
                        my $disp  = $final_disp->($addr);
                        my $scale = $bits == 32 ? 2 : 3;
                        my $imm12 = $disp >> $scale;
                        my $base  = $bits == 32 ? FLDR_32 : FLDR_64;
                        $bytes .= pack( 'V', $base | ( $imm12 << 10 ) | ( $bid << 5 ) | $did );
                    }
                }
                elsif ( $opcode eq 'fstore' ) {
                    my $mem   = $dst;
                    my $src_r = $resolve->($src);
                    my $sid   = $reg_id->($src_r);
                    my $addr  = $mem->value;
                    my $base_r
                        = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => $base_kind->( $addr->{base} ), value => $addr->{base} ) );
                    my $bid  = $reg_id->($base_r);
                    my $bits = $src->type ? $src->type->bits : 64;
                    if ( defined $addr->{index} ) {
                        my $index_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                        my $iid     = $reg_id->($index_r);
                        my $reg_op  = $bits == 32 ? FSTR_32_REG : FSTR_64_REG;
                        $bytes .= pack( 'V', $reg_op | ( $iid << 16 ) | ( $bid << 5 ) | $sid );
                    }
                    else {
                        my $disp  = $final_disp->($addr);
                        my $scale = $bits == 32 ? 2 : 3;
                        my $imm12 = $disp >> $scale;
                        my $base  = $bits == 32 ? FSTR_32 : FSTR_64;
                        $bytes .= pack( 'V', $base | ( $imm12 << 10 ) | ( $bid << 5 ) | $sid );
                    }
                }
                elsif ( $opcode eq 'fmov' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $src_r = $resolve->($src);
                    my $sid   = $reg_id->($src_r);
                    my $bits  = $dst->type  ? $dst->type->bits : 64;
                    my $base  = $bits == 32 ? FMOV_32          : ( FMOV_32 | FP_SZ );
                    $bytes .= pack( 'V', $base | ( $sid << 5 ) | $did );
                }
                elsif ( $opcode eq 'fmov_gp2f' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $src_r = $resolve->($src);
                    my $sid   = $reg_id->($src_r);
                    my $bits  = $dst->type  ? $dst->type->bits : 64;
                    my $base  = $bits == 32 ? FMOV_GP2F_32     : FMOV_GP2F_64;
                    $bytes .= pack( 'V', $base | ( $sid << 5 ) | $did );
                }
                elsif ( $opcode eq 'fmov_f2gp' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $src_r = $resolve->($src);
                    my $sid   = $reg_id->($src_r);
                    my $bits  = $src->type  ? $src->type->bits : 64;
                    my $base  = $bits == 32 ? FMOV_F2GP_32     : FMOV_F2GP_64;
                    $bytes .= pack( 'V', $base | ( $sid << 5 ) | $did );
                }
                elsif ( $opcode eq 'fadd' || $opcode eq 'fsub' || $opcode eq 'fmul' || $opcode eq 'fdiv' || $opcode eq 'fmin' || $opcode eq 'fmax' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $src_r = $resolve->($src);
                    my $sid   = $reg_id->($src_r);
                    my $bits  = $dst->type ? $dst->type->bits : 64;
                    my %fop   = ( fadd => FADD, fsub => FSUB, fmul => FMUL, fdiv => FDIV, fmin => FMIN, fmax => FMAX );
                    my $base  = $fop{$opcode};
                    $base = $bits == 32 ? $base : ( $base | FP_SZ );
                    $bytes .= pack( 'V', $base | ( $sid << 16 ) | ( $did << 5 ) | $did );
                }
                elsif ( $opcode eq 'fsqrt' || $opcode eq 'fabs' || $opcode eq 'fneg' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $src_r = $resolve->($src);
                    my $sid   = $reg_id->($src_r);
                    my $bits  = $dst->type ? $dst->type->bits : 64;
                    my %fop   = ( fsqrt => FSQRT_32, fabs => FABS_32, fneg => FNEG_32 );
                    my $base  = $fop{$opcode};
                    $base = $bits == 32 ? $base : ( $base | FP_SZ );
                    $bytes .= pack( 'V', $base | ( $sid << 5 ) | $did );
                }
                elsif ( $opcode eq 'scvtf' ) {
                    my $dst_r = $resolve->($dst);
                    my $src_r = $resolve->($src);
                    my $did   = $reg_id->($dst_r);
                    my $sid   = $reg_id->($src_r);
                    my $fbits = $dst->type ? $dst->type->bits : 64;
                    my $ibits = $src->type ? $src->type->bits : 64;
                    my $base  = 0x1E220000;
                    $base |= 0x400000   if $fbits == 64;
                    $base |= 0x80000000 if $ibits == 64;
                    $bytes .= pack( 'V', $base | ( $sid << 5 ) | $did );
                }
                elsif ( $opcode eq 'fcvtzs' ) {
                    my $dst_r = $resolve->($dst);
                    my $src_r = $resolve->($src);
                    my $did   = $reg_id->($dst_r);
                    my $sid   = $reg_id->($src_r);
                    my $fbits = $src->type ? $src->type->bits : 64;
                    my $ibits = $dst->type ? $dst->type->bits : 64;
                    my $base  = 0x1E380000;
                    $base |= 0x400000   if $fbits == 64;
                    $base |= 0x80000000 if $ibits == 64;
                    $bytes .= pack( 'V', $base | ( $sid << 5 ) | $did );
                }
                elsif ( $opcode eq 'fcmp' ) {
                    my $lhs_r = $resolve->($dst);
                    my $lid   = $reg_id->($lhs_r);
                    my $rhs_r = $resolve->($src);
                    my $rid   = $reg_id->($rhs_r);
                    my $bits  = $dst->type  ? $dst->type->bits : 64;
                    my $base  = $bits == 32 ? FCMP_32          : FCMP_64;
                    $bytes .= pack( 'V', $base | ( $rid << 16 ) | ( $lid << 5 ) );
                }
                elsif ( $opcode eq 'ctx_swap' ) {
                    my $ctx_r    = $resolve->($dst);        # fiber register (x28)
                    my $cid      = $reg_id->($ctx_r);
                    my $target_r = $resolve->($src);        # target FCB pointer
                    my $tid      = $reg_id->($target_r);
                    my $fcl      = fcb_layout($platform);
                    my @callee   = $fcl->{saved}->@*;

                    # 1. MOV X17, SP -- save current SP
                    $bytes .= pack( 'V', MOV_SP | 17 );

                    # 2. Save callee regs to current FCB
                    for my $off_idx ( 0 .. $#callee ) {
                        my $reg = $callee[$off_idx];
                        my $rid = $reg_id->($reg);
                        $rid = 17 if $reg eq 'sp';    # use x17 (SP value) not XZR
                        my $imm12 = ( $off_idx * 8 ) >> 3;
                        $bytes .= pack( 'V', STR_64 | ( $imm12 << 10 ) | ( $cid << 5 ) | $rid );
                    }

                    # 3. ADR x16, #0 placeholder, patched after BR x16 (step 10)
                    my $adr_off = $current_offset->();
                    $bytes .= pack( 'V', ADR | 16 );

                    # 4. Store resume_pc at FCB[FCB_RESUME_OFF]
                    my $res_imm12 = FCB_RESUME_OFF >> 3;
                    $bytes .= pack( 'V', STR_64 | ( $res_imm12 << 10 ) | ( $cid << 5 ) | 16 );

                    # 5. Switch fiber register to target FCB
                    $bytes .= pack( 'V', ADD_IMM_64 | ( $tid << 5 ) | 28 );

                    # 6. Load target resume_pc from target FCB[FCB_RESUME_OFF] (using X28 as base)
                    $bytes .= pack( 'V', LDR_64 | ( $res_imm12 << 10 ) | ( 28 << 5 ) | 16 );

                    # 7. Restore callee regs from target FCB (using X28 as base)
                    #    Skip x28 (idx 9) - will restore separately at the end since
                    #    loading it would clobber the base pointer
                    for my $off_idx ( 0 .. $#callee ) {
                        next if $callee[$off_idx] eq $platform->fiber_reg;
                        my $reg = $callee[$off_idx];
                        my $rid = $reg_id->($reg);
                        $rid = 17 if $reg eq 'sp';    # load into x17, not XZR
                        my $imm12 = ( $off_idx * 8 ) >> 3;
                        $bytes .= pack( 'V', LDR_64 | ( $imm12 << 10 ) | ( 28 << 5 ) | $rid );
                    }

                    # 7b. Restore the fiber register last (its slot is FCB.self) - clobbers base, safe now
                    $bytes .= pack( 'V', LDR_64 | ( ( $fcl->{self} >> 3 ) << 10 ) | ( 28 << 5 ) | 28 );

                    # 8. MOV SP, X17 -- restore SP from target
                    $bytes .= pack( 'V', ADD_IMM_64 | ( 17 << 5 ) | 31 );

                    # 9. BR x16 -- jump to target resume_pc
                    $bytes .= pack( 'V', BR | ( 16 << 5 ) );

                    # 10. Patch ADR to point after BR x16
                    my $after   = $current_offset->();
                    my $rel     = $after - $adr_off;
                    my $adr_enc = ADR | 16 | ( ( ( $rel >> 2 ) & 0x7FFFF ) << 5 ) | ( ( $rel & 3 ) << 29 );
                    substr $bytes, $adr_off, 4, pack( 'V', $adr_enc );
                }
                elsif ( $opcode eq 'syscall' ) {

                    # svc #0
                    $bytes .= pack( 'V', 0xD4000001 );
                }
                elsif ( $opcode eq 'lea_func' ) {
                    my $dst_r     = $resolve->($dst);
                    my $did       = $reg_id->($dst_r);
                    my $func_name = $src->value;
                    push @func_fixups, { offset => $current_offset->(), type => 'adr', target => $func_name, rd => $did };
                    $bytes .= pack( 'V', ADR | $did );
                }
                elsif ( $opcode eq 'lea_rodata' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $label = $src->value;
                    push @func_fixups, { offset => $current_offset->(), type => 'lea_rodata_adr', target => $label, rd => $did };
                    $bytes .= pack( 'V', ADR | $did );
                }
                elsif ( $opcode eq 'call_func' ) {
                    my $func_name = $dst->value;
                    my $num_extra = scalar( $inst->operands->@* ) - 1;
                    if ( $num_extra >= 2 && $platform->is_macos ) {
                        my $num_named   = $inst->operands->[1]->value;
                        my $num_unnamed = $inst->operands->[2]->value;
                        my $raw_size    = $num_unnamed * 8;
                        my $save_size   = ( $raw_size + 15 ) & ~15;
                        $bytes .= pack( 'V', SUB_SP | ( $save_size << 10 ) );
                        for my $j ( 0 .. $num_unnamed - 1 ) {
                            my $reg_num = $num_named + $j;
                            $bytes .= pack( 'V', STR_64 | ( $j << 10 ) | ( 31 << 5 ) | $reg_num );
                        }
                        push @func_fixups, { offset => $current_offset->(), type => 'call_bl', target => $func_name, library => $inst->ffi_library };
                        $bytes .= pack( 'V', BL );
                        $bytes .= pack( 'V', ADD_SP | ( $save_size << 10 ) );
                    }
                    else {
                        # No push.  The 64 bytes this used to subtract are x86-64's shadow space; AAPCS64 has none, and
                        # `bl` leaves the return address in x30, so sp is already pointing at the first outgoing
                        # argument.  Subtracting anything put the arguments 64 bytes above where the callee reads them
                        # from, which is only visible once there is a ninth argument to read.
                        push @func_fixups, { offset => $current_offset->(), type => 'call_bl', target => $func_name, library => $inst->ffi_library };
                        $bytes .= pack( 'V', BL );
                    }
                }
                elsif ( $opcode eq 'call_indirect' ) {
                    my $src_r = $resolve->($src);
                    my $sid   = $reg_id->($src_r);
                    $bytes .= pack( 'V', BLR | ( $sid << 5 ) );
                }
                elsif ( $opcode eq 'nop' ) {
                    $bytes .= pack( 'V', 0xD503201F );
                }
                elsif ( $opcode eq 'ret' ) {
                    if ( $callee_size > 0 ) {
                        for my $i ( reverse 0 .. $#to_save ) {
                            my $reg   = $to_save[$i];
                            my $rid   = $reg_id->($reg);
                            my $base  = $reg =~ /^v/ ? FLDR_64 : LDR_64;
                            my $imm12 = ( $extra_frame + $i * 8 ) >> 3;
                            $bytes .= pack( 'V', $base | ( $imm12 << 10 ) | ( 31 << 5 ) | $rid );
                        }
                    }
                    if ( $total_frame > 0 ) {
                        my $frame = $total_frame;
                        if ( $frame <= 0xFFF ) {
                            $bytes .= pack( 'V', ADD_SP | ( $frame << 10 ) );
                        }
                        else {
                            my $lo = $frame & 0xFFF;
                            my $hi = $frame >> 12;
                            $bytes .= pack( 'V', ADD_SP | ( $lo << 10 ) ) if $lo;
                            $bytes .= pack( 'V', ADD_SP | ( $hi << 10 ) | ( 1 << 22 ) );
                        }
                    }
                    $bytes .= pack( 'V', RET );
                }
            }
        }
        for my $fixup (@fixups) {
            my $target_pos = $labels{ $fixup->{target} };
            die "undefined label: $fixup->{target}" unless defined $target_pos;
            my $rel = $target_pos - $fixup->{offset};
            if ( $fixup->{type} eq 'b' ) {
                substr $bytes, $fixup->{offset}, 4, pack( 'V', B | ( ( $rel / 4 ) & 0x3FFFFFF ) );
            }
            elsif ( $fixup->{type} eq 'cbz' ) {
                my $inst = unpack( 'V', substr $bytes, $fixup->{offset}, 4 );
                $inst = ( $inst & 0xFF00001F ) | ( ( ( $rel / 4 ) & 0x7FFFF ) << 5 );
                substr $bytes, $fixup->{offset}, 4, pack( 'V', $inst );
            }
        }
        my %unwind_info = ( frame_size => $total_frame, num_saved_int => scalar( grep { !/^x(29|30)$/ } @to_save ), saves_lr => !$is_leaf );
        return ( $bytes, \@func_fixups, \%unwind_info );
    }

    method _compute_spill_frame( $mf, $stack_reg ) {
        my $max_disp = 0;
        my $found    = 0;
        for my $mbb ( $mf->blocks->@* ) {
            for my $inst ( $mbb->instructions->@* ) {
                for my $op ( $inst->operands->@* ) {
                    next unless $op->kind eq 'mem';
                    my $addr = $op->value;
                    next unless defined $addr->{base} && !ref $addr->{base} && $addr->{base} eq $stack_reg;

                    # A raw displacement is positioned by the calling
                    # convention rather than by the allocator: an incoming argument sits above the frame and an outgoing
                    # one at the bottom.  Neither is a spill slot, and counting it here would both size the spill area
                    # wrong and overlap the outgoing argument area.  _compute_call_arg_frame sizes the latter.
                    next if $addr->{raw};
                    $max_disp = List::Util::max( $max_disp, $addr->{disp} // 0 );
                    $found    = 1;
                }
            }
        }
        return $found ? ( ( $max_disp + 8 + 15 ) & ~15 ) : 0;
    }

    # Size of the outgoing argument area at the bottom of the frame, holding the arguments the register set could not
    # carry.  Callers write those at fixed stack pointer offsets, so the area has to be reserved before the
    # call rather than pushed at the call site: that keeps the register allocator's stack-relative spill slots valid
    # across the call and leaves sp 16-byte aligned at a public interface.
    method _compute_call_arg_frame( $mf, $stack_reg ) {
        my $max_disp = -1;
        for my $mbb ( $mf->blocks->@* ) {
            for my $inst ( $mbb->instructions->@* ) {
                for my $op ( $inst->operands->@* ) {
                    next unless $op->kind eq 'mem';
                    my $addr = $op->value;

                    # Only the caller's outgoing arguments occupy this area; an entry-relative load reads an incoming
                    # argument, which belongs to whoever called here and is measured from the entry stack pointer
                    # anyway.
                    next unless $addr->{raw} && $addr->{raw} ne 'entry';
                    next unless defined $addr->{base} && !ref $addr->{base} && $addr->{base} eq $stack_reg;
                    $max_disp = List::Util::max( $max_disp, $addr->{disp} // 0 );
                }
            }
        }
        return 0 if $max_disp < 0;
        return ( $max_disp + 8 + 15 ) & ~15;
    }

    method _caller_save_base( $gp_spill, $fp_spill ) {
        my $max_off = -1;
        for my $off ( values $gp_spill->%* ) { $max_off = $off if $off > $max_off; }
        for my $off ( values $fp_spill->%* ) { $max_off = $off if $off > $max_off; }
        return $max_off >= 0 ? int( $max_off / 8 ) + 1 : 0;
    }

    method build_debug_data( $ir_funcs, $func_blobs, $source_file = 'source.brocken', $text_base = 0, $class_info = {}, $debug_level = 0 ) {
        require Brocken::Jenny::Linker::DWARF;
        my @func_ranges;
        my @source_locs;
        my $text_offset = 0;
        for my $i ( 0 .. $#$ir_funcs ) {
            my $ir_fn      = $ir_funcs->[$i];
            my $blob       = $func_blobs->[$i];
            my $fname      = $blob->{name};
            my $fstart     = $text_offset;
            my $fend       = $text_offset + length( $blob->{bytes} );
            my $alloca_map = $blob->{alloca_map} // {};
            my @params;
            for my $p ( $ir_fn->params->@* ) {
                next if $p->name && $p->name eq '%__heap_base';
                my $vreg = '%' . $p->name . '.addr';
                my $slot = $alloca_map->{$vreg};
                push @params,
                    { name => ( $p->name =~ s/^%//r ), type => 'Int', slot => defined $slot ? $slot : 0, line => 0, col => 0, artificial => 0 };
            }
            my @locals;
            for my $block ( $ir_fn->blocks->@* ) {
                for my $inst ( $block->instructions->@* ) {
                    next unless $inst->isa('Brocken::Lindsay::IR::Instruction::Alloca') && $inst->debug_name;
                    my $slot = $alloca_map->{ $inst->name };
                    push @locals,
                        {
                        name       => $inst->debug_name,
                        type       => $inst->debug_type_name // 'Int',
                        slot       => defined $slot ? $slot : 0,
                        line       => $inst->line // 0,
                        col        => $inst->col  // 0,
                        artificial => 0
                        };
                }
            }
            my $func_source_file = $fname =~ /^Brocken::Runtime::/ ? '<runtime>' : $source_file;
            push @func_ranges,
                { name => $fname, start => $fstart, end => $fend, params => \@params, locals => \@locals, source_file => $func_source_file };
            my $source_map = $blob->{source_map} // {};
            my $inst_idx   = 0;
            for my $block ( $ir_fn->blocks->@* ) {
                for my $inst ( $block->instructions->@* ) {
                    if ( $inst->line ) {
                        my $offset = defined( $source_map->{$inst_idx} ) ? $fstart + $source_map->{$inst_idx} : $fstart;
                        push @source_locs, { offset => $offset, line => $inst->line, col => $inst->col, file => $func_source_file };
                    }
                    $inst_idx++;
                }
            }
            $text_offset = $fend;
        }
        my %seen;
        my @uniq_files = grep { !$seen{$_}++ } map { $_->{source_file} // $source_file } @func_ranges;
        my $dwarf      = Brocken::Jenny::Linker::DWARF->new(
            source_locs  => \@source_locs,
            text_base    => $text_base,
            source_file  => $source_file,
            source_files => \@uniq_files,
            func_ranges  => \@func_ranges,
            class_info   => $class_info,
            arch         => 'arm64',
            platform     => $platform,
            debug        => $debug_level
        );
        return $dwarf->build_all;
    }

    sub _is_core_runtime_func($func) {
        my $name = ref($func) ? $func->name : $func;
        return 0 unless $name =~ /^Brocken::Runtime::/;
        return 0 if $name     =~ /^Brocken::Runtime::gc_(?:scan|restore|destroy)_class$/;
        return 1;
    }

    sub _clone_arm64_blob($blob) {
        return {
            name   => $blob->{name},
            bytes  => $blob->{bytes},
            fixups => [
                map {
                    {%$_}
                } ( $blob->{fixups} // [] )->@*
            ],
            alloca_map => $blob->{alloca_map} ? { $blob->{alloca_map}->%* } : {},
            source_map => $blob->{source_map} ? { $blob->{source_map}->%* } : {},
            line_locs  => [
                map {
                    {%$_}
                } ( $blob->{line_locs} // [] )->@*
            ],
            unwind => $blob->{unwind} ? { $blob->{unwind}->%* } : undef
        };
    }
};
#
1;
