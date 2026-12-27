use v5.42;
use feature qw[class];
no warnings qw[experimental::class portable];
class Brocken::Jenny::Codegen::RISCV64 v0.0.1 {
    use List::Util ();
    use Brocken::Katsuro::Platform;
    use Brocken::Jenny::Codegen ();
    use Brocken::Jenny::Lowerer::RISCV64;
    use Brocken::Jenny::RegAlloc;
    use Brocken::Jenny::MIR;
    use Brocken::ICB;
    use Brocken::Jenny::StackGuard;
    use Brocken::Jenny::FCB                         qw[fcb_layout];
    use Brocken::Jenny::Codegen::RISCV64::Encodings qw[:all];
    field $platform : param;
    field $output : param = {};
    field $core_cache_token : param = '';

    method set_core_cache_token ($token = '') { $core_cache_token = defined $token ? $token : ''; }

    method emit_function($ir_func) {
        my $lowerer = Brocken::Jenny::Lowerer::RISCV64->new( platform => $platform );
        my $mf      = $lowerer->lower($ir_func);
        my $alloc   = Brocken::Jenny::RegAlloc::LinearScan->new();
        my $int_res = $alloc->allocate( $mf, $platform, 0 );
        $alloc->insert_spill_code( $mf, $int_res->{spill_slots}, $int_res->{spill_temp}, $platform->stack_reg, 0, $int_res->{spill_addr_temp} );
        my $fp_res = $alloc->allocate( $mf, $platform, 1, $int_res->{spill_slots} );
        $alloc->insert_spill_code( $mf, $fp_res->{spill_slots}, $fp_res->{spill_temp}, $platform->stack_reg, 1, $fp_res->{spill_addr_temp} );
        my %assignment = ( $int_res->{assignment}->%*, $fp_res->{assignment}->%* );
        my %skip;
        @skip{ $platform->return_register, $platform->fp_return_register } = ( 1, 1 );
        my @gp_caller = grep { !$skip{$_} } $platform->registers('caller')->@*;
        my @fp_caller = grep { !$skip{$_} } $platform->fp_registers('caller')->@*;
        $alloc->insert_caller_save_code( $mf, \@gp_caller, $platform->stack_reg, 0 );
        $alloc->insert_caller_save_code( $mf, \@fp_caller, $platform->stack_reg, 1, scalar(@gp_caller) );
        $alloc->remove_redundant_moves( $mf, \%assignment );
        $alloc->remove_redundant_caller_restores($mf);
        $alloc->fix_entry_shuffle( $mf, \%assignment, $int_res->{spill_temp}, $fp_res->{spill_temp} );
        $alloc->fix_call_shuffle( $mf, \%assignment, $int_res->{spill_temp}, $fp_res->{spill_temp} );
        my %callee_seen;
        @callee_seen{ $int_res->{used_callee}->@* } = ();
        @callee_seen{ $fp_res->{used_callee}->@* }  = ();

        if ( $self->_has_fiber_ops_mf($mf) ) {
            $callee_seen{ $platform->fiber_reg } = 1;
        }
        my @used_callee = sort keys %callee_seen;
        my ($bytes) = $self->_encode( $mf, \%assignment, \@used_callee, undef, undef, [ $int_res->{spill_temp}, $int_res->{spill_addr_temp} ] );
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
            next unless $func->blocks->@*;    # skip external declarations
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
                    my $lowerer = Brocken::Jenny::Lowerer::RISCV64->new( platform => $platform );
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
            my $lowerer = Brocken::Jenny::Lowerer::RISCV64->new( platform => $platform );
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

            #~ $blob->{line_locs} = Brocken::Jenny::Codegen::_collect_line_locs( $ir_fn, $blob );
            push @user_blobs, $blob;
        }
        my @result;
        if ($cached_core) {
            push @result, map { _clone_riscv_blob($_) } @$cached_core;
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

    method _emit_single_mf( $mf, $fname //= $mf->name ) {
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
        $alloc->fix_entry_shuffle( $mf, \%assignment, $int_res->{spill_temp}, $fp_res->{spill_temp} );
        $alloc->fix_call_shuffle( $mf, \%assignment, $int_res->{spill_temp}, $fp_res->{spill_temp} );
        my %callee_seen;
        @callee_seen{ $int_res->{used_callee}->@* } = ();
        @callee_seen{ $fp_res->{used_callee}->@* }  = ();

        if ( $self->_has_fiber_ops_mf($mf) ) {
            $callee_seen{ $platform->fiber_reg } = 1;
        }
        my @used_callee = sort keys %callee_seen;
        my ( %alloca_map, %source_map );
        my ( $bytes,      $func_fixups )
            = $self->_encode( $mf, \%assignment, \@used_callee, \%alloca_map, \%source_map, [ $int_res->{spill_temp}, $int_res->{spill_addr_temp} ] );
        $mf->release;
        return { name => $fname, bytes => $bytes, fixups => $func_fixups, alloca_map => \%alloca_map, source_map => \%source_map };
    }

    method _has_fiber_ops_mf($mf) {
        for my $mbb ( $mf->blocks->@* ) {
            for my $inst ( $mbb->instructions->@* ) {
                return 1 if $inst->opcode eq 'ctx_swap';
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
                operands => [ $arg_ptr, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'a0' ) ],
                comment  => 'arg = a0'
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

        # s11 = fcb (fiber register)
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 's11' ), $fcb_ptr ],
                comment  => 'init fiber register s11'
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
        my @arg_regs = qw(a0 a1 a2 a3 a4 a5);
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
                    opcode   => 'mv',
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
        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'ret' ) );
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

        # Parameters: a0=ICB, a1=gate_id, a2=a0, a3=a1, a4=a2, a5=a3, stack: a4, a5 Save ICB to stack before clobbering
        # a0 for gate table load
        my $icb = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%icb', type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mv',
                operands => [ $icb, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'a0' ) ],
                comment  => 'ICB = a0'
            )
        );

        # Use t0 (x5) as scratch for function pointer, t1 (x6) as second scratch
        # Save gate_id from a1 to t1 before it gets overwritten
        my $gate_id = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%gate_id', type => $i64 );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mv',
                operands => [ $gate_id, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'a1' ) ],
                comment  => 'gate_id = a1'
            )
        );

        # Load gate_table from ICB+112 (GATE_TABLE offset) into t0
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

        # Load function pointer from gate_table[gate_id] into t0
        my $fn_ptr = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%fn', type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'load',
                operands =>
                    [ $fn_ptr, Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => '%fn_addr', disp => 0 }, type => $ptr ) ],
                comment => 'fn = *fn_addr'
            )
        );

        # Restore a0 = ICB for the called function
        my $a0 = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'a0' );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mv',
                operands => [ $a0, $icb ],
                comment  => 'a0 = ICB (first arg for called function)'
            )
        );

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

        # a1 = gate_id for called function (second arg)
        my $a1 = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'a1' );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mv', operands => [ $a1, $gate_id ], comment => 'a1 = gate_id (second arg)' ) );

        # Arguments a2-a5 still hold a0-a3 (unchanged); a4, a5 have been copied into the outgoing area above.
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
        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'ret' ) );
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
                opcode   => 'mv',
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 's11' ), $fcb ],
                comment  => 'init fiber register s11'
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
        push @to_save, 's0';    # Always save frame pointer for backtrace support
        if ( !$is_leaf ) {
            push @to_save, 'ra';
        }
        my $callee_size = scalar(@to_save) * 8;

        # The outgoing argument area sits at the bottom of the frame, below the spill slots, because the callee reads
        # those arguments from the entry stack pointer and neither `jal ra` nor `jalr ra` moves it.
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

        # Register name -> encoding number.  Built once; the closure runs several times per encoded instruction, and
        # rebuilding the table on every call was measurable on a function the size of a spilled 128-bit divide.
        my %reg_number = (
            zero => 0,
            ra   => 1,
            sp   => 2,
            gp   => 3,
            tp   => 4,
            t0   => 5,
            t1   => 6,
            t2   => 7,
            s0   => 8,
            fp   => 8,
            s1   => 9,
            a0   => 10,
            a1   => 11,
            a2   => 12,
            a3   => 13,
            a4   => 14,
            a5   => 15,
            a6   => 16,
            a7   => 17,
            s2   => 18,
            s3   => 19,
            s4   => 20,
            s5   => 21,
            s6   => 22,
            s7   => 23,
            s8   => 24,
            s9   => 25,
            s10  => 26,
            s11  => 27,
            t3   => 28,
            t4   => 29,
            t5   => 30,
            t6   => 31
        );
        my $reg_id = sub ($r) {
            return 0 unless defined $r;
            return $reg_number{$r} if exists $reg_number{$r};
            return $1              if $r =~ /^x(\d+)$/;
            return $1              if $r =~ /^f(\d+)$/ && $1 <= 31;
            return 0;
        };

        # The inverse of $reg_id for the integer registers, so an address scratch can be named back from the operand
        # id a caller already computed.  Only the integer pools are needed: an address is always an integer register.
        my %id_to_name;
        for my $r ( $platform->registers('caller')->@*, $platform->registers('callee')->@* ) {
            my $i = $reg_id->($r);
            $id_to_name{$i} = $r unless exists $id_to_name{$i};
        }
        my $resolve = sub ($op) {
            die "resolve: operand value is undef" unless defined $op->value;
            return $assignment->{ $op->value } // $op->value if $op->kind eq 'virt_reg';
            return $op->value                                if $op->kind eq 'phys_reg';
            die "Unexpected operand kind: " . $op->kind;
        };

        # The base of a memory operand is a virtual register for an ordinary spill slot, because the lowerer
        # materializes the address with an `add` before using it.  A raw one names the physical stack register instead,
        # and the allocation table is not where that name belongs: resolved as a virtual register it only came out right
        # because nothing else happened to be called sp.
        my $base_kind = sub ($name) {
            return 'phys_reg' if !ref $name && $name eq $platform->stack_reg;
            return 'virt_reg';
        };

        # A spill reload lands in the register the allocator reserved for it, so a scratch chosen for a memory source
        # must not be one of those: it would overwrite the reloaded value the instruction is about to use.
        my %reserved = map { $_ => 1 } grep {defined} @$reserved;

        # Set while encoding a `caller-save`/`caller-restore` instruction (see the encoding loop below).
        my $caller_io = 0;

        # The ABI return registers (a0/a1 on RISC-V: the low and high halves of a value) hold the result across the
        # return sequence, where they are not virtual registers and so never appear in %assignment.  A large-
        # displacement scratch drawn from them would clobber the value the return is about to hand back, so the pair
        # stays out of every scratch pool.
        my %ret_regs = map { $_ => 1 } grep {defined} $platform->abi->return_pair_registers;

        # The allocation table also carries a `spill(N)` marker for every spilled virtual register.  Only the physical
        # registers it names can collide with a scratch, and a spilled 128-bit divide produces well over a thousand of
        # those markers.  Collect the register names once; rebuilding the whole set inside the per-instruction scratch
        # search walked thousands of spill markers for every memory access and dominated encoding a large function.
        my %assigned_reg;
        for my $r ( values %$assignment ) {
            next if !defined $r || $r =~ /^spill\(/;
            $assigned_reg{$r} = 1;
        }

        # A scratch must not name any register the current instruction reads or writes, so the caller passes those in
        # @forbidden.  An assigned register is never free, but a function that keeps enough values live assigns every
        # caller register, so the allocator's own reload scratch is the fallback: it holds a reloaded value only for
        # the single instruction that reads it, which is exactly the one that lists it in @forbidden.
        my $pick_scratch = sub (@forbidden) {
            my %forbid = map { $_ => 1 } grep {defined} @forbidden;
            my %used   = %assigned_reg;
            $used{$_} = 1 for sort keys %reserved;
            $used{$_} = 1 for sort keys %ret_regs;
            for my $r ( $platform->registers('caller')->@* ) {
                return $r unless exists $used{$r} || $forbid{$r};
            }
            for my $r ( grep {defined} @$reserved ) {
                return $r unless $forbid{$r};
            }
            return undef;
        };

        # RISC-V LD/SD carry a 12-bit signed displacement.  A spill slot far enough down a large frame exceeds that
        # range, and masking the displacement would wrap it onto an unrelated slot (silently corrupting both).  When
        # the displacement does not fit, materialise the effective address into a scratch register and use a zero
        # displacement instead.  Indexed addresses are folded into the same scratch as well.
        my $fits_disp       = sub ($d) { $d >= -2048 && $d <= 2047 };
        my $emit_mem_access = sub {
            my ( $funct3, $data_id, $base_id, $disp, $store, $index_id, $float, @extra_forbidden ) = @_;
            my $op   = $float ? ( $store ? FSTORE : FLOAD ) : ( $store ? STORE : LOAD );
            my $pick = sub ( $allow_data, @excl ) {
                my %forbidden = ( $base_id => 1, map { $_ => 1 } grep {defined} @excl );
                $forbidden{$_}        = 1 for grep {defined} @extra_forbidden;
                $forbidden{$index_id} = 1 if defined $index_id;
                $forbidden{$data_id}  = 1 unless $allow_data;
                my %used = %assigned_reg;
                $used{$_} = 1 for sort keys %reserved;

                # The return registers carry the function result across the return sequence, where they are not
                # virtual registers; never hand one out as an address scratch.
                $used{$_} = 1 for sort keys %ret_regs;

                # Around a call the parameter registers carry fixed, live values that are not virtual registers: the
                # outgoing arguments sit in a0-a7 up to the call, and the callee's result sits in a0/a1 right after it.
                # They therefore never turn up in %assignment, and a scratch drawn from them would silently destroy the
                # value.  Reserve them while the caller-save stores and caller-restore loads are encoded; the scratch
                # then comes from t0-t6, which those sequences spill first (before any wide displacement needs a
                # scratch) and reload last (after it), so clobbering one costs nothing.
                if ($caller_io) {
                    $used{$_} = 1 for $platform->abi->param_registers->@*;
                }
                for my $r ( $platform->registers('caller')->@* ) {
                    my $rid = $reg_id->($r);
                    return $r unless exists $used{$r} || $forbidden{$rid};
                }

                # A load overwrites its destination, so the destination register can materialise the address and be
                # loaded through: it is the fallback before the allocator's reload scratch, whose sibling may be
                # holding another reload for this very instruction.  The destination is never the base or the index,
                # and the address is consumed by the load that writes the register, so reusing it is exact.  A store
                # cannot: the destination is the value being stored and must survive until the store reads it.
                if ( $allow_data && !$forbidden{$data_id} && defined( my $dn = $id_to_name{$data_id} ) ) {
                    return $dn;
                }

                # Every caller register can be assigned in a function with enough live values, so fall back to the
                # allocator's reload scratch.  It holds a reloaded value only for the instruction that reads it,
                # which lists that register in %forbidden, so a scratch drawn from it here is dead.
                for my $r ( grep {defined} @$reserved ) {
                    my $rid = $reg_id->($r);
                    return $r unless $forbidden{$rid};
                }
                return undef;
            };
            my $bid        = $base_id;
            my $off        = $disp;
            my $load_reuse = ( !$store && !$float ) ? 1 : 0;
            my $scratch_id;
            if ( defined $index_id ) {
                my $tmp_r = $pick->($load_reuse);
                die 'no temp register for indexed memory address' unless defined $tmp_r;
                my $tid = $reg_id->($tmp_r);
                $scratch_id = $tid;
                $bytes .= pack( 'V', ( $index_id << 20 ) | ( $base_id << 15 ) | ( 0 << 12 ) | ( $tid << 7 ) | OP );
                $bid = $tid;
            }
            if ( !$fits_disp->($off) ) {
                my $tmp_r = $pick->( $load_reuse, ( defined $scratch_id ? $scratch_id : () ) );
                die 'no temp register for large memory displacement' unless defined $tmp_r;
                my $tid = $reg_id->($tmp_r);
                my $hi  = ( $off + 0x800 ) >> 12;
                my $lo  = $off & 0xFFF;
                $bytes .= pack( 'V', ( ( $hi & 0xFFFFF ) << 12 ) | ( $tid << 7 ) | LUI );
                $bytes .= pack( 'V', ( ( $lo & 0xFFF ) << 20 ) | ( $tid << 15 ) | ( 0 << 12 ) | ( $tid << 7 ) | OP_IMM ) if $lo;
                $bytes .= pack( 'V', ( 0 << 25 ) | ( $bid << 20 ) | ( $tid << 15 ) | ( 0 << 12 ) | ( $tid << 7 ) | OP );
                $bid = $tid;
                $off = 0;
            }
            if ($store) {
                my $imm_lo = $off & 0x1F;
                my $imm_hi = ( $off >> 5 ) & 0x7F;
                $bytes .= pack( 'V', ( $imm_hi << 25 ) | ( $data_id << 20 ) | ( $bid << 15 ) | ( $funct3 << 12 ) | ( $imm_lo << 7 ) | $op );
            }
            else {
                $bytes .= pack( 'V', ( ( $off & 0xFFF ) << 20 ) | ( $bid << 15 ) | ( $funct3 << 12 ) | ( $data_id << 7 ) | $op );
            }
        };

        # Frame-pointer setup and the callee-save slots live at the top of the frame, where a large spill area pushes
        # their displacement past the 12-bit SD/LD range.  These are emitted before the body (prologue) and after it
        # (epilogue), so the scratch has to be a register that is dead on both sides rather than one drawn from the live
        # allocation: in the prologue the incoming arguments still sit in a0-a7, and in the epilogue the return value
        # sits in a0/a1.  t0 is caller-saved and neither, so it is safe in both places.
        my $emit_frame_mem = sub ( $funct3, $data_id, $off, $store, $float ) {
            my $op = $float ? ( $store ? FSTORE : FLOAD ) : ( $store ? STORE : LOAD );
            if ( $fits_disp->($off) ) {
                my $bid = 2;    # sp
                if ($store) {
                    my $imm_lo = $off & 0x1F;
                    my $imm_hi = ( $off >> 5 ) & 0x7F;
                    $bytes .= pack( 'V', ( $imm_hi << 25 ) | ( $data_id << 20 ) | ( $bid << 15 ) | ( $funct3 << 12 ) | ( $imm_lo << 7 ) | $op );
                }
                else {
                    $bytes .= pack( 'V', ( ( $off & 0xFFF ) << 20 ) | ( $bid << 15 ) | ( $funct3 << 12 ) | ( $data_id << 7 ) | $op );
                }
                return;
            }
            my $tid = 5;                                                                                                       # t0
            my $hi  = ( $off + 0x800 ) >> 12;
            my $lo  = $off & 0xFFF;
            $bytes .= pack( 'V', ( ( $hi & 0xFFFFF ) << 12 ) | ( $tid << 7 ) | LUI );
            $bytes .= pack( 'V', ( ( $lo & 0xFFF ) << 20 ) | ( $tid << 15 ) | ( 0 << 12 ) | ( $tid << 7 ) | OP_IMM ) if $lo;
            $bytes .= pack( 'V', ( 0 << 25 ) | ( 2 << 20 ) | ( $tid << 15 ) | ( 0 << 12 ) | ( $tid << 7 ) | OP );              # t0 = t0 + sp
            if ($store) {
                $bytes .= pack( 'V', ( 0 << 25 ) | ( $data_id << 20 ) | ( $tid << 15 ) | ( $funct3 << 12 ) | ( 0 << 7 ) | $op );
            }
            else {
                $bytes .= pack( 'V', ( 0 << 20 ) | ( $tid << 15 ) | ( $funct3 << 12 ) | ( $data_id << 7 ) | $op );
            }
        };

        # A spilled virtual register reaches this back end as a memory operand, and when both the source and the
        # destination of an arithmetic or logical instruction are spilled the source is left as a memory operand
        # rather than reloaded, because these are the opcodes the spiller will hand memory to.  No RISC-V encoding
        # here takes a memory source, so the value is pulled into a scratch register first and the register form is
        # emitted.
        my $load_mem_scratch = sub ( $mem, $what, @extra_forbidden ) {
            my $addr   = $mem->value;
            my $base_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => $base_kind->( $addr->{base} ), value => $addr->{base} ) );
            my $bid    = $reg_id->($base_r);
            my @forbid = ( $base_r, @extra_forbidden );
            push @forbid, $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) )
                if defined $addr->{index};
            my $tmp_r = $pick_scratch->(@forbid);
            die "no temp register for the memory source of $what" unless $tmp_r;
            my $tid    = $reg_id->($tmp_r);
            my $bits   = ( $mem->type && $mem->type->kind eq 'int' ) ? $mem->type->bits   : 64;
            my $signed = $mem->type && $mem->type->kind eq 'int'     ? $mem->type->signed : 1;
            my $funct3 = $bits > 32 ? 3 : ( $bits > 16 ? ( $signed ? 2 : 6 ) : ( $bits > 8 ? ( $signed ? 1 : 5 ) : ( $signed ? 0 : 4 ) ) );
            my $disp   = $final_disp->($addr);
            my $iid;

            if ( defined $addr->{index} ) {
                my $index_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                $iid = $reg_id->($index_r);
            }
            $emit_mem_access->( $funct3, $tid, $bid, $disp, 0, $iid );
            return $tid;
        };
        if ( $total_frame > 0 ) {
            my $tf = $total_frame;
            if ( $tf <= 2047 ) {
                my $neg = ( -$tf ) & 0xFFF;
                $bytes .= pack( 'V', ( $neg << 20 ) | ( 2 << 15 ) | ( 0 << 12 ) | ( 2 << 7 ) | OP_IMM );
            }
            else {
                my $hi = ( $tf + 0x800 ) >> 12;
                my $lo = $tf & 0xFFF;
                $bytes .= pack( 'V', ( ( $hi & 0xFFFFF ) << 12 ) | ( 5 << 7 ) | LUI );
                $bytes .= pack( 'V', ( ( $lo & 0xFFF ) << 20 ) | ( 5 << 15 ) | ( 0 << 12 ) | ( 5 << 7 ) | OP_IMM ) if $lo;
                $bytes .= pack( 'V', ( 0x20 << 25 ) | ( 5 << 20 ) | ( 2 << 15 ) | ( 0 << 12 ) | ( 2 << 7 ) | OP );
            }
            for my $i ( 0 .. $#to_save ) {
                my $reg      = $to_save[$i];
                my $rid      = $reg_id->($reg);
                my $off      = $extra_frame + $i * 8;
                my $is_float = ( $reg =~ /^f/ ) ? 1 : 0;
                $emit_frame_mem->( 3, $rid, $off, 1, $is_float );
            }

            # Set s0 to point to saved s0 (frame pointer for backtrace)
            my $fp_idx = 0;
            for my $i ( 0 .. $#to_save ) {
                $fp_idx = $i if $to_save[$i] eq 's0';
            }
            my $fp_off = $extra_frame + $fp_idx * 8;
            if ( $fits_disp->($fp_off) ) {
                $bytes .= pack( 'V', ( ( $fp_off & 0xFFF ) << 20 ) | ( 2 << 15 ) | ( 0 << 12 ) | ( 8 << 7 ) | OP_IMM );
            }
            else {
                my $hi = ( $fp_off + 0x800 ) >> 12;
                my $lo = $fp_off & 0xFFF;
                $bytes .= pack( 'V', ( ( $hi & 0xFFFFF ) << 12 ) | ( 5 << 7 ) | LUI );
                $bytes .= pack( 'V', ( ( $lo & 0xFFF ) << 20 ) | ( 5 << 15 ) | ( 0 << 12 ) | ( 5 << 7 ) | OP_IMM ) if $lo;
                $bytes .= pack( 'V', ( 0 << 25 ) | ( 2 << 20 ) | ( 5 << 15 ) | ( 0 << 12 ) | ( 8 << 7 ) | OP );
            }
        }
        my $prologue = $bytes;
        my %labels;
        my @fixups;
        my @func_fixups;

        # A conditional branch only reaches +/-4KiB, but a large function -- the runtime allocator expands each call
        # with a full caller-save/restore -- places branch targets further away.  Relaxing such a branch to an
        # inverted short branch over an unconditional `jal` (which reaches the whole function) changes the layout,
        # which can push other branches out of range, so the encoding is repeated until no conditional branch
        # overflows.
        my %long_branch;
        my $current_offset = sub { return length $bytes };
        my $redo           = 1;
        my $changed;
        while ($redo) {
            $bytes          = $prologue;
            $alloca_frame   = $unified_frame;
            %labels         = ();
            @fixups         = ();
            @func_fixups    = ();
            $changed        = 0;
            $source_map->%* = () if $source_map;
            $alloca_map->%* = () if $alloca_map;

            for my $mbb ( $mf->blocks->@* ) {
                for my $inst ( $mbb->instructions->@* ) {
                    if ( $source_map && $inst->ir_inst_idx >= 0 && !exists $source_map->{ $inst->ir_inst_idx } ) {
                        $source_map->{ $inst->ir_inst_idx } = length($bytes);
                    }
                    my $opcode = $inst->opcode;
                    $caller_io = ( ( $inst->comment // '' ) =~ /^caller-(?:save|restore) / ) ? 1 : 0;
                    my @ops = $inst->operands->@*;
                    my ( $dst, $src ) = @ops;
                    if ( $opcode eq 'label' ) {
                        $labels{ $dst->value } = $current_offset->();
                    }
                    elsif ( $opcode eq 'jmp' ) {
                        push @fixups, { offset => $current_offset->(), type => 'jal', target => $dst->value };
                        $bytes .= pack( 'V', JAL );
                    }
                    elsif ( $opcode eq 'beq' || $opcode eq 'bne' ) {
                        my $cond_r = $resolve->($dst);
                        my $cid    = $reg_id->($cond_r);
                        my $funct3 = ( $opcode eq 'bne' ? 1 : 0 );
                        if ( $long_branch{ 0 + $inst } ) {

                            # Invert the condition so it skips the `jal` that follows when the branch is not taken.  The
                            # unconditional jump then carries the far target, which the 13-bit branch field cannot.
                            my $inv   = 1 - $funct3;
                            my $imm13 = ( 8 >> 1 ) & 0x1FFF;
                            my $enc   = ( ( $imm13 >> 11 ) & 1 ) << 31 | ( ( $imm13 >> 4 ) & 0x3F ) << 25 | ( $cid << 15 ) | ( $inv << 12 )
                                | ( ( $imm13 & 0x0F ) << 8 ) | ( ( $imm13 >> 10 ) & 1 ) << 7 | BCC;
                            $bytes .= pack( 'V', $enc );
                            push @fixups, { offset => $current_offset->(), type => 'jal', target => $src->value };
                            $bytes .= pack( 'V', JAL );
                        }
                        else {
                            # BEQ/BNE rs1=cond, rs2=x0, offset placeholder
                            push @fixups,
                                {
                                offset   => $current_offset->(),
                                type     => 'bcc',
                                target   => $src->value,
                                rs1      => $cid,
                                funct3   => $funct3,
                                inst_key => ( 0 + $inst )
                                };
                            $bytes .= pack( 'V', ( $cid << 15 ) | ( $funct3 << 12 ) | BCC );
                        }
                    }
                    elsif ( $opcode eq 'mov' || $opcode eq 'mv' ) {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        if ( $src->kind eq 'imm' ) {
                            my $val = $src->value;
                            if ( $val >= -2048 && $val <= 2047 ) {

                                # li rd, imm (addi rd, zero, imm)
                                my $imm = $val & 0xFFF;
                                $bytes .= pack( 'V', ( $imm << 20 ) | ( 0 << 15 ) | ( 0 << 12 ) | ( $did << 7 ) | OP_IMM );
                            }
                            else {
                                # Full 64-bit immediate: decompose into 11-bit chunks using ADDI+SLLI sequence to avoid LUI
                                # sign-extension issues
                                my $tmp = $val & 0xFFFFFFFFFFFFFFFF;
                                my @chunks;
                                while ( $tmp != 0 ) {
                                    push @chunks, $tmp & 0x7FF;
                                    $tmp >>= 11;
                                }
                                my $first = pop @chunks;
                                $bytes .= pack( 'V', ( ( $first & 0xFFF ) << 20 ) | ( 0 << 15 ) | ( 0 << 12 ) | ( $did << 7 ) | OP_IMM );
                                for my $chunk ( reverse @chunks ) {
                                    $bytes .= pack( 'V', ( 11 << 20 ) | ( $did << 15 ) | ( 1 << 12 ) | ( $did << 7 ) | OP_IMM );
                                    $bytes .= pack( 'V', ( ( $chunk & 0xFFF ) << 20 ) | ( $did << 15 ) | ( 0 << 12 ) | ( $did << 7 ) | OP_IMM );
                                }
                            }
                        }
                        else {
                            my $src_r = $resolve->($src);
                            my $sid   = $reg_id->($src_r);

                            # mv rd, rs (addi rd, rs, 0)
                            $bytes .= pack( 'V', ( 0 << 20 ) | ( $sid << 15 ) | ( 0 << 12 ) | ( $did << 7 ) | OP_IMM );
                        }
                    }
                    elsif ( $opcode eq 'movzx' ) {
                        my $src_bits = $src->type ? $src->type->bits : 64;
                        my $dst_r    = $resolve->($dst);
                        my $did      = $reg_id->($dst_r);
                        my $src_r    = $resolve->($src);
                        my $sid      = $reg_id->($src_r);
                        if ( $src_bits <= 8 ) {

                            # andi rd, rs, 255
                            $bytes .= pack( 'V', ( 255 << 20 ) | ( $sid << 15 ) | ( 7 << 12 ) | ( $did << 7 ) | OP_IMM );
                        }
                        elsif ( $src_bits <= 16 ) {

                            # slli rd, rs, 48; srli rd, rd, 48
                            $bytes .= pack( 'V', ( 48 << 20 ) | ( $sid << 15 ) | ( 1 << 12 ) | ( $did << 7 ) | OP_IMM );
                            $bytes .= pack( 'V', ( 48 << 20 ) | ( $did << 15 ) | ( 5 << 12 ) | ( $did << 7 ) | OP_IMM );
                        }
                        elsif ( $src_bits <= 32 ) {
                            # slli rd, rs, 32; srli rd, rd, 32
                            $bytes .= pack( 'V', ( 32 << 20 ) | ( $sid << 15 ) | ( 1 << 12 ) | ( $did << 7 ) | OP_IMM );
                            $bytes .= pack( 'V', ( 32 << 20 ) | ( $did << 15 ) | ( 5 << 12 ) | ( $did << 7 ) | OP_IMM );
                        }
                        else {
                            # 64-bit source is already full width; a 32-bit zero-extend would discard the high half.
                            $bytes .= pack( 'V', ( 0 << 20 ) | ( $sid << 15 ) | ( 0 << 12 ) | ( $did << 7 ) | OP_IMM ) if $did != $sid;
                        }
                    }
                    elsif ( $opcode eq 'movsx' ) {
                        my $src_bits = $src->type ? $src->type->bits : 64;
                        my $dst_r    = $resolve->($dst);
                        my $did      = $reg_id->($dst_r);
                        my $src_r;
                        my $sid;
                        if ( $src->kind eq 'imm' ) {
                            my %used = %assigned_reg;
                            my $tmp_r;
                            for my $r ( $platform->registers('caller')->@* ) { $tmp_r = $r, last unless exists $used{$r} }
                            die 'no temp register for imm operand' unless $tmp_r;
                            $sid = $reg_id->($tmp_r);
                            my $val = $src->value;
                            if ( $val >= -2048 && $val <= 2047 ) {
                                my $imm = $val & 0xFFF;
                                $bytes .= pack( 'V', ( $imm << 20 ) | ( 0 << 15 ) | ( 0 << 12 ) | ( $sid << 7 ) | OP_IMM );
                            }
                            else {
                                my $tmp = $val & 0xFFFFFFFFFFFFFFFF;
                                my @chunks;
                                while ( $tmp != 0 ) {
                                    push @chunks, $tmp & 0x7FF;
                                    $tmp >>= 11;
                                }
                                my $first = pop @chunks;
                                $bytes .= pack( 'V', ( ( $first & 0xFFF ) << 20 ) | ( 0 << 15 ) | ( 0 << 12 ) | ( $sid << 7 ) | OP_IMM );
                                for my $chunk ( reverse @chunks ) {
                                    $bytes .= pack( 'V', ( 11 << 20 ) | ( $sid << 15 ) | ( 1 << 12 ) | ( $sid << 7 ) | OP_IMM );
                                    $bytes .= pack( 'V', ( ( $chunk & 0xFFF ) << 20 ) | ( $sid << 15 ) | ( 0 << 12 ) | ( $sid << 7 ) | OP_IMM );
                                }
                            }
                            $src_r = $tmp_r;
                        }
                        else {
                            $src_r = $resolve->($src);
                            $sid   = $reg_id->($src_r);
                        }
                        if ( $src_bits <= 8 ) {

                            # slli rd, rs, 56; srai rd, rd, 56
                            $bytes .= pack( 'V', ( 56 << 20 ) | ( $sid << 15 ) | ( 1 << 12 ) | ( $did << 7 ) | OP_IMM );
                            $bytes .= pack( 'V', SRAI_B | ( 56 << 20 ) | ( $did << 15 ) | ( 5 << 12 ) | ( $did << 7 ) | OP_IMM );
                        }
                        elsif ( $src_bits <= 16 ) {

                            # slli rd, rs, 48; srai rd, rd, 48
                            $bytes .= pack( 'V', ( 48 << 20 ) | ( $sid << 15 ) | ( 1 << 12 ) | ( $did << 7 ) | OP_IMM );
                            $bytes .= pack( 'V', SRAI_B | ( 48 << 20 ) | ( $did << 15 ) | ( 5 << 12 ) | ( $did << 7 ) | OP_IMM );
                        }
                        elsif ( $src_bits <= 32 ) {
                            # addiw rd, rs, 0 (sign-extends 32-bit to 64-bit)
                            $bytes .= pack( 'V', ( 0 << 20 ) | ( $sid << 15 ) | ( 0 << 12 ) | ( $did << 7 ) | 0x1B );
                        }
                        else {
                            # 64-bit source is already full width; addiw would truncate to the low 32 bits.
                            $bytes .= pack( 'V', ( 0 << 20 ) | ( $sid << 15 ) | ( 0 << 12 ) | ( $did << 7 ) | OP_IMM ) if $did != $sid;
                        }
                    }
                    elsif ( $opcode eq 'add' ||
                        $opcode eq 'sub'   ||
                        $opcode eq 'and'   ||
                        $opcode eq 'or'    ||
                        $opcode eq 'xor'   ||
                        $opcode eq 'mul'   ||
                        $opcode eq 'mulhu' ||
                        $opcode eq 'div'   ||
                        $opcode eq 'divu'  ||
                        $opcode eq 'slt'   ||
                        $opcode eq 'sltu'  ||
                        $opcode eq 'sltiu' ) {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);

                        # 3-operand sltu/slt (R-type: rd, rs1, rs2) - used by i128 carry/borrow detection
                        if ( scalar @ops == 3 && ( $opcode eq 'sltu' || $opcode eq 'slt' ) ) {
                            my ( undef, $rs1_op, $rs2_op ) = @ops;
                            my $s1id = $reg_id->( $resolve->($rs1_op) );
                            my $s2id = $reg_id->( $resolve->($rs2_op) );
                            my $f3   = $opcode eq 'sltu' ? 3 : 2;
                            $bytes .= pack( 'V', ( 0x00 << 25 ) | ( $s2id << 20 ) | ( $s1id << 15 ) | ( $f3 << 12 ) | ( $did << 7 ) | OP );
                            next;
                        }
                        my %imm_f3 = ( add => 0, sub => 0, and => 7, or => 6, xor => 4, slt => 2, sltu => 3, sltiu => 3 );
                        my %reg_f7 = (
                            add   => 0x00,
                            sub   => 0x20,
                            mul   => 0x01,
                            mulhu => 0x01,
                            div   => 0x01,
                            divu  => 0x01,
                            and   => 0x00,
                            or    => 0x00,
                            xor   => 0x00,
                            slt   => 0x00,
                            sltu  => 0x00
                        );
                        my %reg_f3 = (
                            add   => 0,
                            sub   => 0,
                            mul   => 0,
                            mulhu => 3,
                            div   => 4,
                            divu  => 5,
                            and   => 7,
                            or    => 6,
                            xor   => 4,
                            slt   => 2,
                            sltu  => 3,
                            sltiu => 3
                        );
                        if (
                            $src->kind eq 'imm' &&
                            exists $imm_f3{$opcode} &&
                            do { my $x = $src->value; $x = -$x if $opcode eq 'sub'; $x >= -2048 && $x <= 2047 }
                        ) {
                            # I-type: opcode 0x13, funct3 from %imm_f3
                            my $imm = $src->value;
                            $imm = -$imm if $opcode eq 'sub';
                            $imm &= 0xFFF;
                            $bytes .= pack( 'V', ( $imm << 20 ) | ( $did << 15 ) | ( $imm_f3{$opcode} << 12 ) | ( $did << 7 ) | OP_IMM );
                        }
                        else {
                            my $src_r;
                            my $sid;
                            if ( $src->kind eq 'imm' ) {
                                my %used = %assigned_reg;
                                my $tmp_r;
                                for my $r ( $platform->registers('caller')->@* ) { $tmp_r = $r, last unless exists $used{$r} }
                                die 'no temp register for imm operand' unless $tmp_r;
                                $sid = $reg_id->($tmp_r);
                                my $val = $src->value;
                                if ( $val >= -2048 && $val <= 2047 ) {
                                    my $imm = $val & 0xFFF;
                                    $bytes .= pack( 'V', ( $imm << 20 ) | ( 0 << 15 ) | ( 0 << 12 ) | ( $sid << 7 ) | OP_IMM );
                                }
                                else {
                                    my $tmp = $val & 0xFFFFFFFFFFFFFFFF;
                                    my @chunks;
                                    while ( $tmp != 0 ) {
                                        push @chunks, $tmp & 0x7FF;
                                        $tmp >>= 11;
                                    }
                                    my $first = pop @chunks;
                                    $bytes .= pack( 'V', ( ( $first & 0xFFF ) << 20 ) | ( 0 << 15 ) | ( 0 << 12 ) | ( $sid << 7 ) | OP_IMM );
                                    for my $chunk ( reverse @chunks ) {
                                        $bytes .= pack( 'V', ( 11 << 20 ) | ( $sid << 15 ) | ( 1 << 12 ) | ( $sid << 7 ) | OP_IMM );
                                        $bytes .= pack( 'V', ( ( $chunk & 0xFFF ) << 20 ) | ( $sid << 15 ) | ( 0 << 12 ) | ( $sid << 7 ) | OP_IMM );
                                    }
                                }
                                $src_r = $tmp_r;
                            }
                            else {
                                $sid = $src->kind eq 'mem' ? $load_mem_scratch->( $src, $opcode, $dst_r ) : $reg_id->( $resolve->($src) );
                            }
                            my $r_op = OP;
                            $r_op = 0x3B if ( ( $opcode eq 'div' || $opcode eq 'mul' ) && $dst->type && $dst->type->bits < 64 );
                            $bytes .= pack( 'V',
                                ( $reg_f7{$opcode} << 25 ) | ( $sid << 20 ) | ( $did << 15 ) | ( $reg_f3{$opcode} << 12 ) | ( $did << 7 ) | $r_op );
                        }
                    }
                    elsif ( $opcode eq 'shl' || $opcode eq 'lshr' || $opcode eq 'ashr' ) {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        if ( $src->kind eq 'imm' ) {

                            # I-type shift: SLLI/SRLI/SRAI, funct3=1/5/5, opcode=0x13
                            my $shamt = $src->value;
                            my %f3    = ( shl => 1, lshr => 5, ashr => 5 );
                            my $extra = ( $opcode eq 'ashr' ? SRAI_B : 0x00000000 );
                            $bytes .= pack( 'V', $extra | ( $shamt << 20 ) | ( $did << 15 ) | ( $f3{$opcode} << 12 ) | ( $did << 7 ) | OP_IMM );
                        }
                        else {
                            # R-type shift: SLL/SRL/SRA, funct7=0x00/0x00/0x20, funct3=1/5/5
                            my $src_r = $resolve->($src);
                            my $sid   = $reg_id->($src_r);
                            my %f3    = ( shl => 1,    lshr => 5,    ashr => 5 );
                            my %f7    = ( shl => 0x00, lshr => 0x00, ashr => 0x20 );
                            $bytes .= pack( 'V',
                                ( $f7{$opcode} << 25 ) | ( $sid << 20 ) | ( $did << 15 ) | ( $f3{$opcode} << 12 ) | ( $did << 7 ) | OP );
                        }
                    }
                    elsif ( $opcode eq 'alloca' ) {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        my $off   = $alloca_frame;
                        $alloca_map->{ $dst->value } = $off if $alloca_map;

                        # The static alloca lives at a fixed offset from the entry stack pointer, which is where the
                        # prologue left sp.
                        if ( $off >= -2048 && $off <= 2047 ) {
                            my $imm = $off & 0xFFF;
                            $bytes .= pack( 'V', ( $imm << 20 ) | ( 2 << 15 ) | ( 0 << 12 ) | ( $did << 7 ) | OP_IMM );
                        }
                        else {
                            my $hi = ( $off + 0x800 ) >> 12;
                            my $lo = $off & 0xFFF;
                            $bytes .= pack( 'V', ( ( $hi & 0xFFFFF ) << 12 ) | ( $did << 7 ) | LUI );
                            $bytes .= pack( 'V', ( ( $lo & 0xFFF ) << 20 ) | ( $did << 15 ) | ( 0 << 12 ) | ( $did << 7 ) | OP_IMM ) if $lo;
                            $bytes .= pack( 'V', ( 0x00 << 25 ) | ( $did << 20 ) | ( 2 << 15 ) | ( 0 << 12 ) | ( $did << 7 ) | OP );
                        }

                        # alloca_frame tracks where the next alloca starts (grows forward from stack top)
                        $alloca_frame += $src->value;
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
                        my $funct3
                            = $bits > 32 ? 3 : ( $bits > 16 ? ( $signed ? 2 : 6 ) : ( $bits > 8 ? ( $signed ? 1 : 5 ) : ( $signed ? 0 : 4 ) ) );
                        my $disp = $final_disp->($addr);

                        if ( defined $addr->{index} ) {
                            my $index_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                            my $iid     = $reg_id->($index_r);
                            $emit_mem_access->( $funct3, $did, $bid, $disp, 0, $iid );
                        }
                        else {
                            $emit_mem_access->( $funct3, $did, $bid, $disp, 0 );
                        }
                    }
                    elsif ( $opcode eq 'store' ) {
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $addr  = $dst->value;
                        my $base_r
                            = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => $base_kind->( $addr->{base} ), value => $addr->{base} ) );
                        my $bid    = $reg_id->($base_r);
                        my $bits   = ( $dst->type && $dst->type->kind eq 'int' ) ? $dst->type->bits : 64;
                        my $funct3 = $bits > 32                                  ? 3                : ( $bits > 16 ? 2 : ( $bits > 8 ? 1 : 0 ) );
                        my $disp   = $final_disp->($addr);

                        if ( defined $addr->{index} ) {
                            my $index_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                            my $iid     = $reg_id->($index_r);
                            $emit_mem_access->( $funct3, $sid, $bid, $disp, 1, $iid );
                        }
                        else {
                            $emit_mem_access->( $funct3, $sid, $bid, $disp, 1 );
                        }
                    }
                    elsif ( $opcode eq 'store_imm' ) {
                        my ( $mem, $imm ) = $inst->operands->@*;
                        my $addr = $mem->value;
                        my $base_r
                            = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => $base_kind->( $addr->{base} ), value => $addr->{base} ) );
                        my $bid    = $reg_id->($base_r);
                        my $bits   = ( $mem->type && $mem->type->kind eq 'int' ) ? $mem->type->bits : 64;
                        my $funct3 = $bits > 32                                  ? 3                : ( $bits > 16 ? 2 : ( $bits > 8 ? 1 : 0 ) );

                        # find a temporary register not in use
                        my %used = %assigned_reg;
                        my $tmp_r;
                        for my $r ( $platform->registers('caller')->@* ) { $tmp_r = $r, last unless exists $used{$r} }
                        die 'no temp register for store_imm' unless $tmp_r;
                        my $tid = $reg_id->($tmp_r);

                        # li xtmp, imm (full 64-bit immediate via SLLI+ADDI sequence)
                        my $val = $imm->value;
                        if ( $val >= -2048 && $val <= 2047 ) {
                            my $im = $val & 0xFFF;
                            $bytes .= pack( 'V', ( $im << 20 ) | ( 0 << 15 ) | ( 0 << 12 ) | ( $tid << 7 ) | OP_IMM );
                        }
                        else {
                            my $tmp = $val & 0xFFFFFFFFFFFFFFFF;
                            my @chunks;
                            while ( $tmp != 0 ) {
                                push @chunks, $tmp & 0x7FF;
                                $tmp >>= 11;
                            }
                            my $first = pop @chunks;
                            $bytes .= pack( 'V', ( ( $first & 0xFFF ) << 20 ) | ( 0 << 15 ) | ( 0 << 12 ) | ( $tid << 7 ) | OP_IMM );
                            for my $chunk ( reverse @chunks ) {
                                $bytes .= pack( 'V', ( 11 << 20 ) | ( $tid << 15 ) | ( 1 << 12 ) | ( $tid << 7 ) | OP_IMM );
                                $bytes .= pack( 'V', ( ( $chunk & 0xFFF ) << 20 ) | ( $tid << 15 ) | ( 0 << 12 ) | ( $tid << 7 ) | OP_IMM );
                            }
                        }
                        my $disp = $final_disp->($addr);
                        my $iid;
                        if ( defined $addr->{index} ) {
                            my $index_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                            $iid = $reg_id->($index_r);
                        }
                        $emit_mem_access->( $funct3, $tid, $bid, $disp, 1, $iid );
                    }
                    elsif ( $opcode eq 'fload' ) {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        my $addr  = $src->value;
                        my $base_r
                            = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => $base_kind->( $addr->{base} ), value => $addr->{base} ) );
                        my $bid    = $reg_id->($base_r);
                        my $funct3 = ( $dst->type && $dst->type->bits <= 32 ) ? 2 : 3;
                        my $disp   = $final_disp->($addr);
                        my $iid;

                        if ( defined $addr->{index} ) {
                            my $index_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                            $iid = $reg_id->($index_r);
                        }
                        $emit_mem_access->( $funct3, $did, $bid, $disp, 0, $iid, 1 );
                    }
                    elsif ( $opcode eq 'fstore' ) {
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $addr  = $dst->value;
                        my $base_r
                            = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => $base_kind->( $addr->{base} ), value => $addr->{base} ) );
                        my $bid    = $reg_id->($base_r);
                        my $funct3 = ( $src->type && $src->type->bits <= 32 ) ? 2 : 3;
                        my $disp   = $final_disp->($addr);
                        my $iid;

                        if ( defined $addr->{index} ) {
                            my $index_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                            $iid = $reg_id->($index_r);
                        }
                        $emit_mem_access->( $funct3, $sid, $bid, $disp, 1, $iid, 1 );
                    }
                    elsif ( $opcode eq 'fmov' ) {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $bits  = $dst->type ? $dst->type->bits : 64;
                        if ( $bits <= 32 ) {
                            $bytes .= pack( 'V', FSGNJ | ( $sid << 20 ) | ( $sid << 15 ) | ( $did << 7 ) | FP_OP );
                        }
                        else {
                            $bytes .= pack( 'V', FSGNJ | FP_FMT | ( $sid << 20 ) | ( $sid << 15 ) | ( $did << 7 ) | FP_OP );
                        }
                    }
                    elsif ( $opcode eq 'fmov_gp2f' ) {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $bits  = $dst->type ? $dst->type->bits : 64;
                        if ( $bits <= 32 ) {
                            $bytes .= pack( 'V', FMV_W_X | ( $sid << 15 ) | ( $did << 7 ) | FP_OP );
                        }
                        else {
                            $bytes .= pack( 'V', FMV_D_X | ( $sid << 15 ) | ( $did << 7 ) | FP_OP );
                        }
                    }
                    elsif ( $opcode eq 'fcmp' ) {
                        my ( $result, $lhs, $rhs ) = $inst->operands->@*;
                        my $rd   = $reg_id->( $resolve->($result) );
                        my $rs1  = $reg_id->( $resolve->($lhs) );
                        my $rs2  = $reg_id->( $resolve->($rhs) );
                        my $bits = $lhs->type ? $lhs->type->bits : 64;
                        my $pred = ( $inst->comment =~ /fcmp (\w+)/ ? $1 : 'eq' );
                        my $fmt  = $bits > 32 ? 1 : 0;
                        if ( $pred eq 'gt' || $pred eq 'ge' ) { ( $rs1, $rs2 ) = ( $rs2, $rs1 ) }
                        my $funct5 = 0x14;
                        my $funct3 = $pred eq 'eq' || $pred eq 'ne' ? 2 : ( $pred eq 'lt' || $pred eq 'gt' ? 1 : 0 );
                        my $enc    = ( $funct5 << 27 ) | ( $fmt << 25 ) | ( $rs2 << 20 ) | ( $rs1 << 15 ) | ( $funct3 << 12 ) | ( $rd << 7 ) | FP_OP;
                        $bytes .= pack( 'V', $enc );
                        if ( $pred eq 'ne' ) { $bytes .= pack( 'V', ( 1 << 20 ) | ( $rd << 15 ) | ( 4 << 12 ) | ( $rd << 7 ) | OP_IMM ) }
                    }
                    elsif ( $opcode eq 'fadd' || $opcode eq 'fsub' || $opcode eq 'fmul' || $opcode eq 'fdiv' ) {
                        my $dst_r  = $resolve->($dst);
                        my $did    = $reg_id->($dst_r);
                        my $src_r  = $resolve->($src);
                        my $sid    = $reg_id->($src_r);
                        my $bits   = $dst->type ? $dst->type->bits : 64;
                        my %fop5   = ( fadd => 0x00, fsub => 0x01, fmul => 0x02, fdiv => 0x03 );
                        my $funct5 = $fop5{$opcode};
                        my $enc    = ( $funct5 << 27 ) | ( $sid << 20 ) | ( $did << 15 ) | ( $did << 7 ) | FP_OP;
                        $enc |= FP_FMT if $bits > 32;
                        $bytes .= pack( 'V', $enc );
                    }
                    elsif ( $opcode eq 'fneg' || $opcode eq 'fabs' ) {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $bits  = $dst->type        ? $dst->type->bits : 64;
                        my $rm    = $opcode eq 'fneg' ? 1                : 2;
                        my $enc   = FSGNJ | ( $sid << 20 ) | ( $sid << 15 ) | ( $rm << 12 ) | ( $did << 7 ) | FP_OP;
                        $enc |= FP_FMT if $bits > 32;
                        $bytes .= pack( 'V', $enc );
                    }
                    elsif ( $opcode eq 'fmin' || $opcode eq 'fmax' ) {

                        # fmin/fmax take two source registers (rs1, rs2), unlike the other unary float ops that read only
                        # rs1.  The shared ( $dst, $src ) unpack above drops the third operand, so it is read back from @ops
                        # here rather than encoding rs1 as the destination (which made the result depend on whatever stale
                        # value the destination register happened to hold).
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        my $lhs_r = $resolve->($src);
                        my $lhs   = $reg_id->($lhs_r);
                        my $rhs_r = $resolve->( $ops[2] );
                        my $rhs   = $reg_id->($rhs_r);
                        my $bits  = $dst->type        ? $dst->type->bits : 64;
                        my $rm    = $opcode eq 'fmin' ? 0                : 1;
                        my $enc   = FMINMAX | ( $rhs << 20 ) | ( $lhs << 15 ) | ( $rm << 12 ) | ( $did << 7 ) | FP_OP;
                        $enc |= FP_FMT if $bits > 32;
                        $bytes .= pack( 'V', $enc );
                    }
                    elsif ( $opcode eq 'fsqrt' ) {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $bits  = $dst->type ? $dst->type->bits : 64;
                        my $enc   = FSQRT | ( $sid << 15 ) | ( $did << 7 ) | FP_OP;
                        $enc |= FP_FMT if $bits > 32;
                        $bytes .= pack( 'V', $enc );
                    }
                    elsif ( $opcode eq 'scvtf' ) {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $fbits = $dst->type  ? $dst->type->bits                      : 64;
                        my $ibits = $src->type  ? $src->type->bits                      : 64;
                        my $base  = $fbits > 32 ? ( $ibits > 32 ? FCVT_D_L : FCVT_D_W ) : ( $ibits > 32 ? FCVT_S_L : FCVT_S_W );
                        $bytes .= pack( 'V', $base | ( $sid << 15 ) | ( $did << 7 ) | FP_OP );
                    }
                    elsif ( $opcode eq 'fcvtzs' ) {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $fbits = $src->type  ? $src->type->bits                      : 64;
                        my $ibits = $dst->type  ? $dst->type->bits                      : 64;
                        my $base  = $fbits > 32 ? ( $ibits > 32 ? FCVT_L_D : FCVT_W_D ) : ( $ibits > 32 ? FCVT_L_S : FCVT_W_S );
                        $bytes .= pack( 'V', $base | ( $sid << 15 ) | ( $did << 7 ) | FP_OP );
                    }
                    elsif ( $opcode eq 'ctx_swap' ) {
                        my $ctx_r    = $resolve->($dst);        # fiber register (s11)
                        my $cid      = $reg_id->($ctx_r);
                        my $target_r = $resolve->($src);        # target FCB pointer
                        my $tid      = $reg_id->($target_r);
                        my $adj_tmp  = 28;                      # t3
                        my $fcl      = fcb_layout($platform);
                        my @callee   = $fcl->{saved}->@*;

                        # 1. mv t3, sp -- save current SP
                        $bytes .= pack( 'V', OP_IMM | ( $adj_tmp << 7 ) | ( 0 << 12 ) | ( 2 << 15 ) );

                        # 2. Save callee regs to current FCB (sp saved via t3)
                        for my $off_idx ( 0 .. $#callee ) {
                            my $reg    = $callee[$off_idx];
                            my $rid    = $reg_id->($reg);
                            my $off    = $off_idx * 8;
                            my $srid   = ( $reg eq 'sp' ) ? $adj_tmp : $rid;
                            my $imm_lo = $off & 0x1F;
                            my $imm_hi = ( $off >> 5 ) & 0x7F;
                            $bytes .= pack( 'V', ( $imm_hi << 25 ) | ( $srid << 20 ) | ( $cid << 15 ) | ( 3 << 12 ) | ( $imm_lo << 7 ) | STORE );
                        }

                        # 3. AUIPC t3, 0 + ADDI t3, t3, 0 placeholder, patched after JALR
                        my $auipc_off = $current_offset->();
                        $bytes .= pack( 'V', ( $adj_tmp << 7 ) | 0x17 );
                        $bytes .= pack( 'V', OP_IMM | ( $adj_tmp << 7 ) | ( 0 << 12 ) | ( $adj_tmp << 15 ) );

                        # 4. Store resume_pc at FCB[FCB_RESUME_OFF]
                        my $res_off = FCB_RESUME_OFF;
                        my $res_lo  = $res_off & 0x1F;
                        my $res_hi  = ( $res_off >> 5 ) & 0x7F;
                        $bytes .= pack( 'V', ( $res_hi << 25 ) | ( $adj_tmp << 20 ) | ( $cid << 15 ) | ( 3 << 12 ) | ( $res_lo << 7 ) | STORE );

                        # 5. Switch fiber register to target FCB
                        $bytes .= pack( 'V', OP_IMM | ( $cid << 7 ) | ( 0 << 12 ) | ( $tid << 15 ) );

                        # 6. Load target resume_pc before restoring s11
                        $bytes .= pack( 'V', LOAD | ( $adj_tmp << 7 ) | ( 3 << 12 ) | ( $cid << 15 ) | ( $res_off << 20 ) );

                        # 7. Restore callee regs from target FCB (includes sp)
                        for my $off_idx ( 0 .. $#callee ) {
                            my $reg = $callee[$off_idx];
                            my $rid = $reg_id->($reg);
                            my $off = $off_idx * 8;
                            $bytes .= pack( 'V', ( ( $off & 0xFFF ) << 20 ) | ( $cid << 15 ) | ( 3 << 12 ) | ( $rid << 7 ) | LOAD );
                        }

                        # 8. JALR zero, t3, 0 -- jump to target resume_pc
                        $bytes .= pack( 'V', 0x67 | ( $adj_tmp << 15 ) );

                        # 9. Patch AUIPC+ADDI to point after JALR
                        my $end   = $current_offset->();
                        my $rel   = $end - $auipc_off;
                        my $upper = $rel >> 12;
                        my $lower = $rel & 0xFFF;
                        if ( $lower >= 0x800 ) {
                            $upper = ( $upper + 1 ) & 0xFFFFF;
                        }
                        substr $bytes, $auipc_off,     4, pack( 'V', ( $upper << 12 ) | ( $adj_tmp << 7 ) | 0x17 );
                        substr $bytes, $auipc_off + 4, 4, pack( 'V', ( ( $lower & 0xFFF ) << 20 ) | ( $adj_tmp << 15 ) | ( $adj_tmp << 7 ) | OP_IMM );
                    }
                    elsif ( $opcode eq 'syscall' ) {

                        # ecall
                        $bytes .= pack( 'V', 0x00000073 );
                    }
                    elsif ( $opcode eq 'lea_func' ) {
                        my $dst_r     = $resolve->($dst);
                        my $did       = $reg_id->($dst_r);
                        my $func_name = $src->value;
                        push @func_fixups, { offset => $current_offset->(), type => 'auipc_pcrel', target => $func_name, rd => $did };
                        $bytes .= pack( 'V', ( $did << 7 ) | 0x17 );
                        $bytes .= pack( 'V', ( $did << 15 ) | ( 0 << 12 ) | ( $did << 7 ) | OP_IMM );
                    }
                    elsif ( $opcode eq 'lea_rodata' ) {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        my $label = $src->value;
                        push @func_fixups, { offset => $current_offset->(), type => 'lea_rodata_adr', target => $label, rd => $did };
                        $bytes .= pack( 'V', ( $did << 7 ) | 0x17 );
                        $bytes .= pack( 'V', ( $did << 15 ) | ( 0 << 12 ) | ( $did << 7 ) | OP_IMM );
                    }
                    elsif ( $opcode eq 'call_func' ) {
                        my $func_name = $dst->value;
                        push @func_fixups, { offset => $current_offset->(), type => 'call_jal', target => $func_name, library => $inst->ffi_library };
                        $bytes .= pack( 'V', JAL | ( 1 << 7 ) | 0x6F );
                    }
                    elsif ( $opcode eq 'call_indirect' ) {
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        $bytes .= pack( 'V', 0x67 | ( 1 << 7 ) | ( $sid << 15 ) );
                    }
                    elsif ( $opcode eq 'ret' ) {
                        if ( $callee_size > 0 ) {
                            for my $i ( reverse 0 .. $#to_save ) {
                                my $reg      = $to_save[$i];
                                my $rid      = $reg_id->($reg);
                                my $off      = $extra_frame + $i * 8;
                                my $is_float = ( $reg =~ /^f/ ) ? 1 : 0;
                                $emit_frame_mem->( 3, $rid, $off, 0, $is_float );
                            }
                        }
                        if ( $total_frame > 0 ) {
                            my $tf = $total_frame;
                            if ( $tf <= 2047 ) {
                                $bytes .= pack( 'V', ( ( $tf & 0xFFF ) << 20 ) | ( 2 << 15 ) | ( 0 << 12 ) | ( 2 << 7 ) | OP_IMM );
                            }
                            else {
                                my $hi = ( $tf + 0x800 ) >> 12;
                                my $lo = $tf & 0xFFF;
                                $bytes .= pack( 'V', ( ( $hi & 0xFFFFF ) << 12 ) | ( 5 << 7 ) | LUI );
                                $bytes .= pack( 'V', ( ( $lo & 0xFFF ) << 20 ) | ( 5 << 15 ) | ( 0 << 12 ) | ( 5 << 7 ) | OP_IMM ) if $lo;
                                $bytes .= pack( 'V', ( 0x00 << 25 ) | ( 5 << 20 ) | ( 2 << 15 ) | ( 0 << 12 ) | ( 2 << 7 ) | OP );
                            }
                        }
                        $bytes .= pack( 'V', JALR );
                    }
                }
            }
            for my $fixup (@fixups) {
                my $target_pos = $labels{ $fixup->{target} };
                die "undefined label: $fixup->{target}" unless defined $target_pos;
                my $rel = $target_pos - $fixup->{offset};
                if ( $fixup->{type} eq 'jal' ) {
                    my $imm20 = ( $rel >> 1 ) & 0xFFFFF;
                    my $enc   = ( ( $imm20 >> 19 ) & 1 ) << 31 | ( ( $imm20 & 0x3FF ) << 21 ) | ( ( $imm20 >> 10 ) & 1 ) << 20
                        | ( ( $imm20 >> 11 ) & 0xFF ) << 12 | JAL;
                    substr $bytes, $fixup->{offset}, 4, pack( 'V', $enc );
                }
                elsif ( $fixup->{type} eq 'bcc' ) {
                    if ( abs($rel) > 4094 ) {
                        $long_branch{ $fixup->{inst_key} } = 1;
                        $changed = 1;
                    }
                    else {
                        my $imm13 = ( $rel >> 1 ) & 0x1FFF;
                        my $enc   = ( ( $imm13 >> 11 ) & 1 ) << 31 | ( ( $imm13 >> 4 ) & 0x3F ) << 25 | ( $fixup->{rs1} << 15 )
                            | ( $fixup->{funct3} << 12 ) | ( ( $imm13 & 0x0F ) << 8 ) | ( ( $imm13 >> 10 ) & 1 ) << 7 | BCC;
                        substr $bytes, $fixup->{offset}, 4, pack( 'V', $enc );
                    }
                }
            }
            $redo = $changed;
        }
        return ( $bytes, \@func_fixups );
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
            arch         => 'riscv64',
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

    sub _clone_riscv_blob($blob) {
        return {
            name   => $blob->{name},
            bytes  => $blob->{bytes},
            fixups => [
                map {
                    {%$_}
                } $blob->{fixups}->@*
            ],
            alloca_map => { $blob->{alloca_map}->%* },
            source_map => { $blob->{source_map}->%* },
            line_locs  => [
                map {
                    {%$_}
                } ( $blob->{line_locs} // [] )->@*
            ]
        };
    }
};
#
1;
