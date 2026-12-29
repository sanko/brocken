use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
#
class Brocken::Jenny::Codegen::X86_64 v0.0.1 {
    use List::Util ();
    use Brocken::Katsuro::Platform;
    use Brocken::Jenny::Lowerer::X86_64;
    use Brocken::Jenny::Codegen ();
    use Brocken::Jenny::RegAlloc;
    use Brocken::Jenny::MIR;
    use Brocken::Jenny::StackGuard;
    use Brocken::Jenny::FCB qw[fcb_layout];
    use Brocken::ICB;
    use Brocken::Jenny::Codegen::X86_64::Encodings qw[:all];
    field $platform : param;
    field $output : param = {};
    field $core_cache_token : param = '';

    method set_core_cache_token ($token = '') { $core_cache_token = defined $token ? $token : ''; }

    sub _is_core_runtime_func($func) {
        my $name = ref($func) ? $func->name : $func;
        return 0 unless $name =~ /^Brocken::Runtime::/;
        return 0 if $name     =~ /^Brocken::Runtime::gc_(?:scan|restore|destroy)_class$/;
        return 1;
    }

    # ELF uses libgcc's personality; PE uses Windows SEH. Other x86-64 targets keep the SJLJ dispatcher, so their core
    # runtime must not emit either family of native helpers.
    method _native_eh_kind () {
        return Brocken::Jenny::Codegen::_native_eh_kind($platform);
    }

    method _native_eh_active () {
        return $self->_native_eh_kind ? 1 : 0;
    }

    method _is_native_eh_helper ($func) {
        return Brocken::Jenny::Codegen::_is_native_eh_helper( $func, $platform );
    }

    sub _clone_x86_blob($blob) {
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
            label_map  => { ( $blob->{label_map} // {} )->%* },
            unwind     => {
                %{ $blob->{unwind} // {} },
                frame => {
                    %{ ( $blob->{unwind}{frame} // {} ) },
                    cfa_rows => [
                        map {
                            {%$_}
                        } ( $blob->{unwind}{frame}{cfa_rows} // [] )->@*
                    ],
                    saved_regs => [
                        map {
                            {%$_}
                        } ( $blob->{unwind}{frame}{saved_regs} // [] )->@*
                    ]
                },
                regions => [
                    map {
                        {
                            %$_, ranges => [
                                map {
                                    {%$_}
                                } $_->{ranges}->@*
                            ]
                        }
                    } ( $blob->{unwind}{regions} // [] )->@*
                ]
            },
            line_locs => [
                map {
                    {%$_}
                } ( $blob->{line_locs} // [] )->@*
            ]
        };
    }

    # Win64's language handler must restore caller-saved registers itself: UNWIND_INFO cannot describe them, yet a
    # landing block can still hold one in a physical register across the throwing call. The same spill layout that ELF
    # publishes as CFA saves is encoded into each PE scope site so the SEH helper can reload it.
    # rax is the return register and is never spilled, so the allocator's saved list starts at rcx. The mask indices
    # must match that list exactly or every restored register comes from its neighbour's slot.
    my %X64_CALLER_REG_BIT = ( rcx => 1, rdx => 2, r8 => 4, r9 => 8, r10 => 16, r11 => 32 );

    # Resolve Katsuro's block-name EH facts to machine-code offsets once encoding is complete. Keeping this separate
    # from lowering matters because nested bodies can append blocks after the landing pad was allocated.
    method _attach_unwind_regions( $blob, $ir_func ) {
        my $regions = $ir_func->unwind_regions // [];
        return unless @$regions;
        my $labels   = $blob->{label_map}                         // {};
        my $cs       = $blob->{unwind}{caller_save}               // {};
        my $cs_base  = $cs->{base}                                // 0;
        my $cs_shift = $blob->{unwind}{frame}{caller_stack_shift} // 0;
        my $cs_mask  = 0;
        for my $reg ( ( $cs->{regs} // [] )->@* ) {
            $cs_mask |= $X64_CALLER_REG_BIT{$reg} // 0;
        }
        my @offsets = sort { $a <=> $b } values $labels->%*;
        my @resolved;
        for my $region (@$regions) {
            my @ranges;
            for my $name ( $region->{body_blocks}->@* ) {
                next unless exists $labels->{$name};
                my $start = $labels->{$name};
                my ($end) = grep { $_ > $start } @offsets;
                $end //= length( $blob->{bytes} );
                push @ranges, { start => $start, end => $end } if $end > $start;
            }
            next unless @ranges;
            push @resolved,
                {
                ranges      => \@ranges,
                landing     => $labels->{ $region->{landing} },
                merge       => $labels->{ $region->{merge} },
                has_catch   => $region->{has_catch},
                has_finally => $region->{has_finally},
                frame_size  => $blob->{unwind}{frame}{frame_size} // 0,
                cs_base     => $cs_base,
                cs_shift    => $cs_shift,
                cs_mask     => $cs_mask,
                line        => $region->{line},
                col         => $region->{col}
                };
        }
        $blob->{unwind}{regions} = \@resolved if @resolved;
    }

    # Lower Lindsay IR to MIR, allocate registers, then encode to x86_64 machine code
    method emit_function($ir_func) {
        my $lowerer = Brocken::Jenny::Lowerer::X86_64->new( platform => $platform, output => $output );
        my $mf      = $lowerer->lower($ir_func);
        my $alloc   = Brocken::Jenny::RegAlloc::LinearScan->new();
        my $int_res = $alloc->allocate( $mf, $platform, 0 );
        $alloc->insert_spill_code( $mf, $int_res->{spill_slots}, $int_res->{spill_temp}, $platform->stack_reg, 0, $int_res->{spill_addr_temp} );
        my $fp_res = $alloc->allocate( $mf, $platform, 1, $int_res->{spill_slots} );
        $alloc->insert_spill_code( $mf, $fp_res->{spill_slots}, $fp_res->{spill_temp}, $platform->stack_reg, 1, $fp_res->{spill_addr_temp} );
        my %assignment = ( $int_res->{assignment}->%*, $fp_res->{assignment}->%* );

        # Caller-save: save/restore caller regs around call_func (exclude return registers)
        my %skip;
        @skip{ $platform->return_register, $platform->fp_return_register } = ( 1, 1 );

        # i128 return uses rax:rdx -- rdx must also be excluded from caller-save or the post-call restore overwrites the
        # hi return value before the Lowerer reads it.  Detect call_func whose next instr reads from rdx.
        for my $bb ( $mf->blocks->@* ) {
            for my $i ( 0 .. $#{ $bb->instructions } ) {
                my $inst = $bb->instructions->[$i];
                next unless $inst->opcode eq 'call_func';
                my $next = $bb->instructions->[ $i + 1 ];
                if ( $next && $next->opcode eq 'mov' && $next->operands->[1]->kind eq 'phys_reg' && $next->operands->[1]->value eq 'rdx' ) {
                    $skip{rdx} = 1;
                    last;
                }
            }
            last if $skip{rdx};
        }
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
        my ($bytes) = $self->_encode( $mf, \%assignment, \@used_callee );
        $mf->release;
        return $bytes;
    }

    # Emit multiple functions with cross-function call fixups
    method emit_functions($ir_funcs) {
        state %CORE_CACHE;
        my $strip     = Brocken::Jenny::Codegen::output_option( $output, 'strip_runtime_lines' );
        my $dce       = Brocken::Jenny::Codegen::output_option( $output, 'dce' );
        my $abi       = Brocken::Jenny::Codegen::runtime_abi_options( $output, $platform );
        my $cache_key = Brocken::Jenny::Codegen::core_cache_key( $platform, $output, $core_cache_token );
        my @core_ir;
        my @user_ir;
        my $entry_index = -1;
        my $has_fiber   = 0;
        my $has_isolate = 0;
        my $has_gate    = 0;

        for my $i ( 0 .. $#$ir_funcs ) {
            my $func = $ir_funcs->[$i];
            next unless $func->blocks->@*;
            next if $self->_is_native_eh_helper($func);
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

        # Obtain core runtime functions (cached per platform in memory and on disk)
        my $cached_core = $CORE_CACHE{$cache_key};
        if ( !$cached_core && @core_ir ) {
            $cached_core = Brocken::Jenny::Codegen::load_core_blobs_disk($cache_key) if length $core_cache_token;
            if ( !$cached_core ) {
                my @built_core;
                for my $func (@core_ir) {
                    my $lowerer = Brocken::Jenny::Lowerer::X86_64->new( platform => $platform, output => $output );
                    my $mf      = $lowerer->lower($func);
                    my $blob    = $self->_emit_single_mf( $mf, $func->name );
                    $blob->{line_locs} = Brocken::Jenny::Codegen::_collect_line_locs( $func, $blob, $strip );
                    $self->_attach_unwind_regions( $blob, $func );
                    push @built_core, $blob;
                }
                $cached_core = \@built_core;
                Brocken::Jenny::Codegen::store_core_blobs_disk( $cache_key, $cached_core ) if length $core_cache_token;
            }
            $CORE_CACHE{$cache_key} = $cached_core;
        }

        # Lower and emit user functions (and dynamic dispatchers)
        my @user_blobs;
        my @user_mfs;
        for my $pair (@user_ir) {
            my ( $fn_i, $func ) = @$pair;
            my $lowerer = Brocken::Jenny::Lowerer::X86_64->new( platform => $platform, output => $output );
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
            my @landing_blocks = map { $_->{landing} } ( $ir_fn->unwind_regions // [] )->@*;
            my $blob           = $self->_emit_single_mf( $mf, $fname, \@landing_blocks );
            $blob->{line_locs} = Brocken::Jenny::Codegen::_collect_line_locs( $ir_fn, $blob, $strip );
            $self->_attach_unwind_regions( $blob, $ir_fn );
            push @user_blobs, $blob;
        }
        my @result;
        if ($cached_core) {
            push @result, map { _clone_x86_blob($_) } @$cached_core;
        }
        push @result, @user_blobs;

        # Prepend the init wrapper if needed
        if ($emit_init) {
            my $init_mf = $self->_build_fiber_init_mf;
            unshift @result, $self->_emit_single_mf($init_mf);
        }

        # Emit isolate trampoline so pthread_create can reference it
        if ($has_isolate) {
            my $tramp_mf = $self->_build_isolate_trampoline_mf;
            push @result, $self->_emit_single_mf($tramp_mf);
        }

        # Emit gate dispatch trampoline for bind gate support
        if ($has_gate) {
            my $gate_mf = $self->_build_gate_dispatch_mf;
            push @result, $self->_emit_single_mf($gate_mf);
        }

        # On Windows x86_64, emit _create_thread thunk wrapping CreateThread
        if ( $has_isolate && $platform->is_windows ) {
            push @result, $self->_build_create_thread_fn;
        }
        if ( $dce || $abi->{abi_dce} || $abi->{runtime_mode} eq 'library' ) {
            @result = Brocken::Jenny::Codegen::prune_runtime_blobs( \@result, $abi )->@*;
        }
        return \@result;
    }

    # Encode a single MachineFunction through allocation and encoding
    method _emit_single_mf( $mf, $fname = undef, $landing_blocks = [] ) {
        $fname //= $mf->name;
        my $alloc   = Brocken::Jenny::RegAlloc::LinearScan->new();
        my $int_res = $alloc->allocate( $mf, $platform, 0 );
        $alloc->insert_spill_code( $mf, $int_res->{spill_slots}, $int_res->{spill_temp}, $platform->stack_reg, 0, $int_res->{spill_addr_temp} );
        my $fp_res = $alloc->allocate( $mf, $platform, 1, $int_res->{spill_slots} );
        $alloc->insert_spill_code( $mf, $fp_res->{spill_slots}, $fp_res->{spill_temp}, $platform->stack_reg, 1, $fp_res->{spill_addr_temp} );
        my %assignment = ( $int_res->{assignment}->%*, $fp_res->{assignment}->%* );
        my %skip;
        @skip{ $platform->return_register, $platform->fp_return_register } = ( 1, 1 );

        # i128 return: exclude rdx from caller-save (same as emit_one_function)
        for my $bb ( $mf->blocks->@* ) {
            for my $i ( 0 .. $#{ $bb->instructions } ) {
                my $inst = $bb->instructions->[$i];
                next unless $inst->opcode eq 'call_func';
                my $next = $bb->instructions->[ $i + 1 ];
                if ( $next && $next->opcode eq 'mov' && $next->operands->[1]->kind eq 'phys_reg' && $next->operands->[1]->value eq 'rdx' ) {
                    $skip{rdx} = 1;
                    last;
                }
            }
            last if $skip{rdx};
        }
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
        my %alloca_map;
        my %source_map;
        my %label_map;
        my %unwind_meta = (
            caller_save    => { base => $caller_base, regs => \@gp_caller, fp_base => $caller_base + scalar(@gp_caller), fp_regs => \@fp_caller },
            landing_blocks => $landing_blocks
        );
        my ( $bytes, $func_fixups ) = $self->_encode( $mf, \%assignment, \@used_callee, \%alloca_map, \%source_map, \%label_map, \%unwind_meta );
        $mf->release;
        return {
            name       => $fname,
            bytes      => $bytes,
            fixups     => $func_fixups,
            alloca_map => \%alloca_map,
            source_map => \%source_map,
            label_map  => \%label_map,
            unwind     => \%unwind_meta
        };
    }

    # Check if a MachineFunction contains ctx_save or ctx_restore instructions
    method _has_fiber_ops_mf($mf) {
        for my $mbb ( $mf->blocks->@* ) {
            for my $inst ( $mbb->instructions->@* ) {
                return 1 if $inst->opcode eq 'ctx_swap';
            }
        }
        return 0;
    }

    # Check if an IR function contains isolate or shared-memory thread operations. ThreadCreate/ThreadJoin subclass the
    # isolate ops, and ThreadDetach/ThreadId stand alone; those four must trigger the trampoline/thunk path so their
    # runtime imports survive. The newer yield/sleep/is_alive ops emit direct calls and need no trampoline.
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

    # Check if an IR function contains gate dispatch calls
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

    # Build the isolate trampoline MIR function.
    # Called by pthread_create (Unix, rdi=arg) or CreateThread (Windows, rcx=arg) on a new OS thread. Receives a void*
    # arg pointing to { FCB* fcb, ICB* icb, i64 args[6] }.
    # Sets r12 = FCB, stores ICB in FCB.os_thread, loads up to 6 args into the platform calling-convention registers,
    # then calls FCB.resume_pc via call_indirect. The callee's return value (rax) is passed through.
    method _build_isolate_trampoline_mf() {
        my $i64     = Brocken::Lindsay::IR::Type::i64();
        my $ptr     = Brocken::Lindsay::IR::Type::ptr();
        my $fcl     = fcb_layout($platform);
        my $mf      = Brocken::Jenny::MIR::MachineFunction->new( name => '_isolate_trampoline' );
        my $mbb     = Brocken::Jenny::MIR::MachineBasicBlock->new( name => 'entry' );
        my $arg_reg = $platform->is_windows ? 'rcx' : 'rdi';
        my $arg_ptr = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%arg', type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ $arg_ptr, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $arg_reg ) ],
                comment  => "arg = $arg_reg"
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

        # r12 = fcb
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'r12' ), $fcb_ptr ],
                comment  => 'init fiber register r12'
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
        my @arg_regs = $platform->is_windows ? qw(rcx rdx r8 r9) : qw(rdi rsi rdx rcx r8 r9);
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
        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'ret', operands => [], comment => 'return to pthread' ) );
        $mf->add_block($mbb);
        $mf->compute_cfg;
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

        # Parameters: rdi=ICB, rsi=gate_id, rdx=a0, rcx=a1, r8=a2, r9=a3, stack: a4, a5 Save ICB to stack before
        # clobbering rdi for gate table load
        my $icb = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%icb', type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ $icb, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'rdi' ) ],
                comment  => 'ICB = rdi'
            )
        );

        # sub rsp, 8 to make room for saved ICB
        my $rsp   = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'rsp' );
        my $eight = Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => 8, type => $i64 );

        # Capture rbp so the incoming stack arguments can be read off the entry frame pointer after the prologue has
        # moved rsp down by total_frame.
        my $fb = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%__frame_base', type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ $fb, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'rbp' ) ],
                comment  => 'capture rbp for incoming stack param access'
            )
        );

        # Forward the stack arguments a4, a5 into the outgoing slots.  The caller placed them above the return address
        # in its own frame; the callee of the dispatch call expects them in the outgoing area at the current rsp.
        my $stack_param_base = 16 + ( $platform->is_windows ? 32 : 0 );
        my $a4               = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%a4', type => $i64 );
        my $a5               = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%a5', type => $i64 );
        for my $i ( 0, 1 ) {
            my $arg = $i == 0 ? $a4 : $a5;
            my $in  = Brocken::Jenny::MIR::MachineOperand->new(
                kind  => 'mem',
                value => { base => '%__frame_base', disp => $stack_param_base + $i * 8, raw => 'entry' },
                type  => $i64
            );
            $mbb->add_instruction(
                Brocken::Jenny::MIR::MachineInstruction->new(
                    opcode   => 'load',
                    operands => [ $arg, $in ],
                    comment  => 'read incoming a' . ( 4 + $i ) . ' from the caller frame'
                )
            );
        }
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'sub',
                operands => [ $rsp, $eight ],
                comment  => 'allocate stack slot for saved ICB'
            )
        );
        my $saved_icb_mem = Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => 'rsp', disp => 0 }, type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'store', operands => [ $saved_icb_mem, $icb ], comment => 'save ICB to stack' ) );

        # Load gate_table from ICB+112 (GATE_TABLE offset)
        my $gt     = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%gt', type => $ptr );
        my $gt_off = Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => '%icb', disp => Brocken::ICB::GATE_TABLE() },
            type => $ptr );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'load', operands => [ $gt, $gt_off ], comment => 'gate_table = ICB->gate_table' )
        );

        # gate_id was in rsi; use it to compute &gate_table[gate_id]
        my $gate_id = Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => '%gate_id', type => $i64 );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ $gate_id, Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'rsi' ) ],
                comment  => 'gate_id = rsi'
            )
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

        # Add rsp, 8 to deallocate stack slot
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'add', operands => [ $rsp, $eight ], comment => 'deallocate stack slot' ) );

        # Store a4, a5 where the dispatched function's own entry will read them: in the outgoing argument area, measured
        # from the current rsp.  The presence of the raw 'stack' operands makes the call frame reserve that area.
        my $stack_param_base_calls = $platform->is_windows ? 32 : 0;
        for my $i ( 0, 1 ) {
            my $arg = $i == 0 ? $a4 : $a5;
            my $out = Brocken::Jenny::MIR::MachineOperand->new(
                kind  => 'mem',
                value => { base => 'rsp', disp => $stack_param_base_calls + $i * 8, raw => 'stack' },
                type  => $i64
            );
            $mbb->add_instruction(
                Brocken::Jenny::MIR::MachineInstruction->new(
                    opcode   => 'store',
                    operands => [ $out, $arg ],
                    comment  => 'forward a' . ( 4 + $i ) . ' into the outgoing area'
                )
            );
        }

        # Re-set rdi = ICB for the called function (SysV ABI: rdi = first arg)
        my $rdi = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'rdi' );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ $rdi, $icb ],
                comment  => 'rdi = ICB (first arg for called function)'
            )
        );

        # rsi = gate_id for called function (second arg)
        my $rsi = Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'rsi' );
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'mov', operands => [ $rsi, $gate_id ], comment => 'rsi = gate_id (second arg)' )
        );

        # Arguments a0-a3 are already in rdx, rcx, r8, r9 (unchanged); a4, a5 have been copied into the outgoing area above.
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
        $mf->compute_cfg;
        return $mf;
    }

    # Build the _create_thread thunk: wraps CreateThread with Win64 ABI.
    # Receives args in Win64 convention: rcx=&handle, rdx=0(ignored), r8=start, r9=arg.
    # Allocates shadow space + stack args, calls CreateThread, stores handle to *rcx.
    # Returns raw bytes with fixups.
    method _build_create_thread_fn() {
        my $bytes = pack( 'C', 0x53 );                                       # push rbx
        $bytes .= pack( 'C3', 0x48, 0x89, 0xCB );                            # mov rbx, rcx
        $bytes .= pack( 'C2', 0x41, 0x50 );                                  # push r8 (start_routine)
        $bytes .= pack( 'C2', 0x41, 0x51 );                                  # push r9 (arg)
        $bytes .= pack( 'C4', 0x48, 0x83, 0xEC, 0x30 );                      # sub rsp, 48 (shadow + 2 stack args)
        $bytes .= pack( 'C2', 0x31, 0xC9 );                                  # xor ecx, ecx
        $bytes .= pack( 'C2', 0x31, 0xD2 );                                  # xor edx, edx
        $bytes .= pack( 'C5', 0x4C, 0x8B, 0x44, 0x24, 0x38 );                # mov r8, [rsp+56] (saved r8)
        $bytes .= pack( 'C5', 0x4C, 0x8B, 0x4C, 0x24, 0x30 );                # mov r9, [rsp+48] (saved r9)
        $bytes .= pack( 'C9', 0x48, 0xC7, 0x44, 0x24, 0x20, 0, 0, 0, 0 );    # mov [rsp+32], 0 (flags)
        $bytes .= pack( 'C9', 0x48, 0xC7, 0x44, 0x24, 0x28, 0, 0, 0, 0 );    # mov [rsp+40], 0 (threadId)
        my $call_off = length($bytes);
        $bytes .= pack( 'C',  0xE8 ) . pack( 'V', 0 );                       # call CreateThread (fixup placeholder)
        $bytes .= pack( 'C3', 0x48, 0x89, 0x03 );                            # mov [rbx], rax
        $bytes .= pack( 'C4', 0x48, 0x83, 0xC4, 0x40 );                      # add rsp, 64 (48+8+8 = skip reserved + r8/r9)
        $bytes .= pack( 'C',  0x5B );                                        # pop rbx
        $bytes .= pack( 'C',  0xC3 );                                        # ret
        my @fixups = ( { offset => $call_off, type => 'call_rel32', target => 'CreateThread' } );
        return { name => '_create_thread', bytes => $bytes, fixups => \@fixups };
    }

    # Build the fiber init wrapper MIR function that sets up the main fiber's FCB.
    # Calls _real_main normally; the standard epilogue (mov rsp,rbp; pop rbp; ret) correctly unwinds the frame.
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

        # Store self-pointer in the fiber register's FCB slot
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

        # mov r12, fcb
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'mov',
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => 'r12' ), $fcb ],
                comment  => 'init fiber register r12'
            )
        );

        # call _real_main
        $mbb->add_instruction(
            Brocken::Jenny::MIR::MachineInstruction->new(
                opcode   => 'call_func',
                operands => [ Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => '_real_main' ) ],
                comment  => 'call original main'
            )
        );

        # ret - standard epilogue does mov rsp,rbp; pop rbp; ret
        $mbb->add_instruction( Brocken::Jenny::MIR::MachineInstruction->new( opcode => 'ret', operands => [], comment => 'return to _start' ) );
        $mf->add_block($mbb);
        $mf->compute_cfg;
        return $mf;
    }

    # Encode MIR to x86_64 machine code bytes (registers pre-allocated)
    # Optional $alloca_map hashref is populated with {vreg_name => stack_offset} for debug info
    # Optional $source_map hashref is populated with {ir_inst_idx => byte_offset} for source location tracking. The
    # $label_map and $unwind_meta hashrefs collect the facts the linker needs for table-driven unwinding.
    method _encode( $mf, $assignment, $used_callee, $alloca_map = undef, $source_map = undef, $label_map = undef, $unwind_meta = undef ) {
        $unwind_meta //= {};
        my $bytes        = '';
        my $alloca_frame = 0;
        my %reg_id_map   = ( rax => 0, rcx => 1, rdx => 2, rbx => 3, rsp => 4, rbp => 5, rsi => 6, rdi => 7 );
        for my $i ( 0 .. 15 ) { $reg_id_map{"xmm$i"} = $i }
        my $reg_id       = sub ($r) { return 0 unless defined $r; return $reg_id_map{$r} // ( $r =~ /^r(\d+)$/ ? $1 : 0 ) };
        my $spill_frame  = $self->_compute_spill_frame( $mf, 'rsp' );
        my $callee_size  = scalar(@$used_callee) * 8;
        my $is_leaf      = 1;
        my $uses_fp      = 0;
        my $total_alloca = 0;

        for my $mbb ( $mf->blocks->@* ) {
            for my $inst ( $mbb->instructions->@* ) {
                $is_leaf = 0 if $inst->opcode eq 'call_func' || $inst->opcode eq 'call_indirect';
                if ( $inst->opcode eq 'mov' &&
                    $inst->operands->[1] &&
                    $inst->operands->[1]->kind eq 'phys_reg' &&
                    $inst->operands->[1]->value eq 'rbp' ) {
                    $uses_fp = 1;
                }
                if ( $inst->opcode eq 'alloca' ) {
                    my ( undef, $src ) = $inst->operands->@*;
                    $total_alloca += $src->value;
                    $total_alloca = ( $total_alloca + 15 ) & ~15;
                }
            }
        }
        my $shadow_space = ( $platform->is_windows && !$is_leaf ) ? 32 : 0;
        my $max_call_arg = $self->_compute_call_arg_frame( $mf, $platform->stack_reg );

        # The outgoing argument area sits at the bottom of the frame, below the alloca and spill areas, because a
        # callee reads the arguments the register set could not carry at fixed offsets off the caller's stack
        # pointer and `call` does not move it.  It is reserved in the prologue rather than pushed at the call site
        # so that rsp-relative spill slots stay valid across the call and rsp is 16-byte aligned at every call.
        my $call_arg_frame = $shadow_space;
        $call_arg_frame = $max_call_arg if $call_arg_frame < $max_call_arg;

        # Ensure the spill area (which includes caller-saved register slots) does not overlap with the callee-saved
        # register save area at the top of the frame.
        # On Win64, rsp-relative displacements are shifted by (total_alloca + call_arg_frame) during encoding (see
        # mem_modrm).  Without this extra padding the caller-save slots can land at the same rsp-relative offset as the
        # callee saves.
        $spill_frame += $call_arg_frame;
        my $total_frame = ( $callee_size + $spill_frame + $call_arg_frame + $total_alloca + 15 ) & ~15;
        my $needs_frame = $total_frame > 0 || $used_callee->@* > 0 || $total_alloca > 0 || $uses_fp;
        $unwind_meta->{frame} = {
            frame_size         => $total_frame,
            caller_stack_shift => $total_alloca + $call_arg_frame,
            prolog_end         => 0,
            alloc_end          => undef,
            cfa_rows           => [ { offset => 0, reg => $platform->stack_reg, cfa_offset => 8 } ],
            saved_regs         => []
        };
        if ( $is_leaf && !$needs_frame ) {

            # Leaf function with no frame: skip all prologue bytes
        }
        else {
            # X86_64 Standard Frame Pointer Prologue
            $bytes .= pack( 'C', PUSH_BASE + 5 );         # push rbp
            push $unwind_meta->{frame}{cfa_rows}->@*, { offset => length($bytes), reg => $platform->stack_reg, cfa_offset => 16 };
            push $unwind_meta->{frame}{saved_regs}->@*, { reg => 'rbp', cfa_offset => -16, at => length($bytes) };
            $bytes .= pack( 'CCC', 0x48, 0x89, 0xE5 );    # mov rbp, rsp
            push $unwind_meta->{frame}{cfa_rows}->@*, { offset => length($bytes), reg => $platform->frame_reg, cfa_offset => 16 };
            if ( $total_frame > 0 ) {

                # Windows x64 requires stack probing for frames > 4KB to
                # ensure the guard page is expanded one page at a time.
                if ( $platform->is_windows && $total_frame > 4096 ) {
                    my $pages = int( $total_frame / 4096 );
                    my $rem   = $total_frame % 4096;
                    if ( $pages > 0 ) {

                        # The counter must not be an argument register: the lowered body saves
                        # rcx/rdx/r8/r9 (params) only after this prologue, so clobbering them
                        # here would destroy param 0 (heap base) before it is read.  eax is
                        # excluded from allocation and carries no argument.
                        $bytes .= pack( 'CV', 0xB8, $pages );                # mov eax, pages
                        my $loop_start = length $bytes;
                        $bytes .= pack( 'CCCV', 0x48, 0x81, 0xEC, 4096 );    # sub rsp, 4096
                        $bytes .= pack( 'CCC',  0x85, 0x04, 0x24 );          # test [rsp], eax  (probe)
                        $bytes .= pack( 'CCC',  0x83, 0xE8, 0x01 );          # sub eax, 1
                        my $disp = $loop_start - length($bytes) - 2;
                        $bytes .= pack( 'Cc', 0x75, $disp );                 # jne loop
                    }
                    if ( $rem > 0 ) {
                        $bytes .= pack( 'CCCV', 0x48, 0x81, 0xEC, $rem );    # sub rsp, rem
                    }
                }
                else {
                    $bytes .= pack( 'CCCV', 0x48, 0x81, 0xEC, $total_frame );    # sub rsp, total_frame
                }
                $unwind_meta->{frame}{alloc_end} = length($bytes);
            }
            for my $i ( 0 .. $#$used_callee ) {
                my $reg = $used_callee->[$i];
                my $rid = $reg_id->($reg);
                my $off = $total_frame - $call_arg_frame - ( $i * 8 ) - 8;
                my $rex = 0x48 | ( $rid >= 8 ? 4 : 0 );
                $bytes .= pack( 'C', $rex ) . pack( 'CCCV', 0x89, ( 2 << 6 ) | ( ( $rid & 7 ) << 3 ) | 4, 0x24, $off );
                push $unwind_meta->{frame}{saved_regs}->@*,
                    { reg => $reg, cfa_offset => -( $call_arg_frame + ( $i * 8 ) + 24 ), stack_offset => $off, at => length($bytes) };
            }
            $unwind_meta->{frame}{prolog_end} = length($bytes);
        }

        # The native unwinder restores only registers described by its frame format. Caller-saved values live in fixed
        # frame slots around every call, so expose those slots as CFA-relative saves on x86-64 ELF. This is what lets an
        # unwind landing block recover the frame base register instead of reading a clobbered r10. Win64 unwind codes
        # describe only nonvolatile registers, so PE keeps its original frame shape here.
        if ( $platform->format eq 'elf' && $platform->is_x64 && $total_frame > 0 && $unwind_meta->{caller_save} ) {
            my $cs          = $unwind_meta->{caller_save};
            my $base        = $cs->{base} // 0;
            my $stack_shift = $total_alloca + $call_arg_frame;
            my $idx         = 0;
            for my $reg ( $cs->{regs}->@* ) {

                # MIR spill displacements are logical; mem_modrm adds the alloca/call-argument area before encoding them.
                # The CFA is rbp+16 after the standard prologue, so subtract both the frame size and that 16-byte delta.
                my $disp = ( $base + $idx ) * 8 + $stack_shift;
                push $unwind_meta->{frame}{saved_regs}->@*,
                    { reg => $reg, cfa_offset => $disp - $total_frame - 16, at => $unwind_meta->{frame}{prolog_end} // 0 };
                $idx++;
            }
        }
        my $resolve = sub ($op) {
            return $assignment->{ $op->value } // $op->value if $op->kind eq 'virt_reg';
            return $op->value                                if $op->kind eq 'phys_reg';
            die "Unexpected operand kind: " . $op->kind . " (op_value=" . ( $op->value // 'undef' ) . ")";
        };
        my %labels;
        my @fixups;
        my @func_fixups;
        my $current_offset = sub { return length $bytes };
        my $mem_modrm      = sub ( $mem_op, $reg_idx ) {
            my $addr = $mem_op->value;
            state $phys_re = do {
                my @regs = $platform->registers('available')->@*;
                my $pat  = join '|', map quotemeta, @regs;
                qr/^($pat)$/;
            };

            # The base of an ordinary memory operand is a virtual register for a spill slot, because the allocator
            # assigned a register to it.  A raw one names the physical stack register instead, and the
            # available-register set deliberately does not contain it, so it has
            # to be recognized here: looked up in the allocation table as if it were a virtual register, rsp resolved to
            # whatever register the allocator had handed out under that name and the access went to the wrong place.
            my $base_kind
                = !ref $addr->{base} && $addr->{base} eq $platform->stack_reg ? 'phys_reg' : ( $addr->{base} =~ $phys_re ? 'phys_reg' : 'virt_reg' );
            my $base_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => $base_kind, value => $addr->{base} ) );
            my $bid    = $reg_id->($base_r);
            my $disp   = $addr->{disp} // 0;

            # A raw displacement is positioned by the calling convention: an outgoing argument already sits where the
            # callee will look for it, so the outgoing area is not added again.  Every other rsp-relative operand is a
            # spill slot placed where the allocator asked, which is inside the spill area above the outgoing arguments.
            if ( $base_r eq 'rsp' && !$addr->{raw} ) {
                $disp += $total_alloca + $call_arg_frame;
            }
            if ( defined $addr->{index} ) {
                my $index_r = $resolve->( Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $addr->{index} ) );
                my $iid     = $reg_id->($index_r);
                my $scale   = $addr->{scale} // 1;
                my $sibits  = ( $scale == 1 ) ? 0 : ( $scale == 2 ) ? 1 : ( $scale == 4 ) ? 2 : 3;
                my $sib_idx = $iid & 7;
                $sib_idx = 4 if $sib_idx == 4;
                my $sib_base = $bid & 7;
                my $sib      = ( $sibits << 6 ) | ( $sib_idx << 3 ) | $sib_base;
                my $mod;
                if    ( $disp == 0 && $sib_base != 5 )  { $mod = 0 }
                elsif ( $disp >= -128 && $disp <= 127 ) { $mod = 1 }
                else                                    { $mod = 2 }
                my $modrm = ( $mod << 6 ) | ( ( $reg_idx & 7 ) << 3 ) | 4;
                my @extra = ( pack( 'C', $sib ) );
                if    ( $mod == 1 ) { push @extra, pack( 'c', $disp ) }
                elsif ( $mod == 2 ) { push @extra, pack( 'V', $disp ) }
                my $rex_x = ( $iid >= 8 ) ? 2 : 0;
                my $rex_b = ( $bid >= 8 ) ? 1 : 0;
                return ( $modrm, \@extra, $rex_x, $rex_b );
            }
            my $rm = $bid & 7;
            my ( $mod, @extra );
            if ( $rm == 4 ) {
                if    ( $disp == 0 )                    { $mod = 0; @extra = ("\x24") }
                elsif ( $disp >= -128 && $disp <= 127 ) { $mod = 1; @extra = ( "\x24", pack( 'c', $disp ) ) }
                else                                    { $mod = 2; @extra = ( "\x24", pack( 'V', $disp ) ) }
            }
            elsif ( $disp == 0 && $rm != 5 ) {
                $mod = 0;
            }
            else {
                if   ( $disp >= -128 && $disp <= 127 ) { $mod = 1; @extra = ( pack( 'c', $disp ) ) }
                else                                   { $mod = 2; @extra = ( pack( 'V', $disp ) ) }
            }
            my $modrm = ( $mod << 6 ) | ( ( $reg_idx & 7 ) << 3 ) | $rm;
            my $rex_b = ( $bid >= 8 ) ? 1 : 0;
            return ( $modrm, \@extra, 0, $rex_b );
        };

        # Hardware atomics are emitted as locked RMW instructions. The register operand names the source (and, after
        # the instruction, the old memory value); CMPXCHG additionally uses RAX implicitly for expected/result. The
        # memory operand keeps its IR element type so the same encoding covers byte, word, dword, and qword cells.
        my $atomic_mem_bits = sub ($mem_op) {
            my $type = $mem_op->type;
            return 64 unless $type;
            return 64 if $type->kind eq 'ptr';
            return $type->bits if $type->kind eq 'int' && grep { $_ == $type->bits } 8, 16, 32, 64;
            return 64;
        };
        my $emit_locked_rmw = sub ( $mem_op, $reg_op, $opcode_bytes, $byte_opcode_bytes = undef ) {
            my $bits    = $atomic_mem_bits->($mem_op);
            my $opcodes = $bits == 8 && defined $byte_opcode_bytes ? $byte_opcode_bytes : $opcode_bytes;
            my $rid     = $reg_id->( $resolve->($reg_op) );
            my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $mem_op, $rid );
            my $rex = 0x40 | ( $bits == 64 ? 0x08 : 0 ) | $rex_x | $rex_b | ( $rid >= 8 ? 0x04 : 0 );
            $bytes .= pack( 'C', 0xF0 );                                    # LOCK
            $bytes .= pack( 'C', 0x66 ) if $bits == 16;                     # operand-size prefix
            $bytes .= pack( 'C', $rex ) . $opcodes . pack( 'C', $modrm );
            $bytes .= join '', $extra->@*;
        };
        my $alloca_top = $call_arg_frame;

        # _Unwind restores only non-volatile registers when it transfers control to a landing pad. Every caller-saved
        # register is therefore garbage at landing entry, including the ones the landing block spills on its way to the
        # handler: those spills would otherwise save libgcc's scratch values and the handler would read addresses from
        # them. Reload each caller-saved GPR from the same CFI-described slot the unwinder used, anchored on rbp, before
        # any generated landing instruction runs.
        if ( $self->_native_eh_active && $unwind_meta->{landing_blocks} && $unwind_meta->{landing_blocks}->@* ) {
            my %landing       = map { $_ => 1 } $unwind_meta->{landing_blocks}->@*;
            my $i64_ty        = Brocken::Lindsay::IR::Type::i64();
            my $make_restores = sub () {
                my @restore;
                my %restored;
                if ( $platform->format eq 'elf' && $total_frame > 0 && $unwind_meta->{caller_save} ) {
                    my $cs          = $unwind_meta->{caller_save};
                    my $base        = $cs->{base} // 0;
                    my $stack_shift = $total_alloca + $call_arg_frame;
                    my $idx         = 0;
                    for my $reg ( $cs->{regs}->@* ) {
                        my $disp = ( $base + $idx ) * 8 + $stack_shift - $total_frame;
                        push @restore,
                            Brocken::Jenny::MIR::MachineInstruction->new(
                            opcode   => 'load',
                            operands => [
                                Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $reg, type => $i64_ty ),
                                Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { base => 'rbp', disp => $disp, raw => 'entry' },
                                    type  => $i64_ty
                                )
                            ],
                            comment => 'EH landing caller-save restore'
                            );
                        $restored{$reg} = 1;
                        $idx++;
                    }
                }

                # The first alloca vreg is the frame-base register the body uses for stack slots. If that register is
                # not one of the restored caller-saved GPRs, rebuild it from rbp as before.
                my $frame_base_vreg;
            BLOCK:
                for my $bb ( $mf->blocks->@* ) {
                    for my $inst ( $bb->instructions->@* ) {
                        if ( $inst->opcode eq 'alloca' ) {
                            $frame_base_vreg = $inst->operands->[0]->value;
                            last BLOCK;
                        }
                    }
                }
                my $frame_base_reg = $frame_base_vreg ? $assignment->{$frame_base_vreg} : undef;
                if ( $frame_base_reg && !$restored{$frame_base_reg} ) {

                    # The first alloca is placed just above the outgoing-argument/shadow area, so its address is
                    # RSP + call_arg_frame. RSP at the throw site is rbp - frame_size; rsp-relative spill slots are
                    # shifted past the whole alloca area, but the frame-base alloca itself is not. ELF has no shadow
                    # space and its first alloca starts at RSP.
                    my $landing_base_disp = -$total_frame + ( $platform->format eq 'pe' ? $call_arg_frame : 0 );
                    push @restore,
                        Brocken::Jenny::MIR::MachineInstruction->new(
                        opcode   => 'lea',
                        operands => [
                            Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $frame_base_reg, type => $i64_ty ),
                            Brocken::Jenny::MIR::MachineOperand->new(
                                kind  => 'mem',
                                value => { base => 'rbp', disp => $landing_base_disp, raw => 'entry' },
                                type  => $i64_ty
                            )
                        ],
                        comment => 'EH landing frame base'
                        );
                }
                return @restore;
            };
            for my $mbb ( $mf->blocks->@* ) {
                next unless $landing{ $mbb->name };
                my $instrs = $mbb->instructions;
                my $pos    = 0;
                $pos++ while $pos < @$instrs && $instrs->[$pos]->opcode ne 'label';
                $pos++ if $pos < @$instrs && $instrs->[$pos]->opcode eq 'label';
                splice @$instrs, $pos, 0, $make_restores->();
            }
        }
        for my $mbb ( $mf->blocks->@* ) {
            for my $inst ( $mbb->instructions->@* ) {
                if ( $source_map && $inst->ir_inst_idx >= 0 && !exists $source_map->{ $inst->ir_inst_idx } ) {
                    $source_map->{ $inst->ir_inst_idx } = length($bytes);
                }
                my $opcode = $inst->opcode;
                my ( $dst, $src ) = $inst->operands->@*;
                if ( $opcode eq 'mov' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $bits  = $dst->type ? $dst->type->bits : 64;
                    if ( $src->kind eq 'imm' ) {
                        my $rex_w = ( $bits >= 64 ) ? REX_W : 0;
                        my $rex_b = $did >= 8       ? REX_B : 0;
                        if ( $rex_w && ( abs( $src->value ) > 0x7FFFFFFF ) ) {
                            $bytes .= pack( 'C', 0x48 | $rex_b ) . pack( 'C', MOV_EAX_IMM + ( $did & 7 ) ) . pack( 'Q', $src->value );
                        }
                        elsif ($rex_w) {
                            $bytes .= pack( 'CCC', 0x48 | $rex_b, MOV_IMM_RM, 0xC0 | ( $did & 7 ) );
                            $bytes .= pack( 'V', $src->value );
                        }
                        elsif ($rex_b) {
                            $bytes .= pack( 'CCV', 0x41, MOV_EAX_IMM + ( $did & 7 ), $src->value );
                        }
                        else {
                            $bytes .= pack( 'CV', MOV_EAX_IMM + $did, $src->value );
                        }
                    }
                    else {
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $rex_w = ( $bits >= 64 ) ? REX_W : 0;
                        my $rex   = 0x40 | $rex_w | ( $did >= 8 ? 4 : 0 ) | ( $sid >= 8 ? 1 : 0 );
                        my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $sid & 7 );
                        $bytes .= pack( 'CCC', $rex, MOV_R_RM, $modrm );
                    }
                }
                elsif ( $opcode eq 'movzx' || $opcode eq 'movsx' ) {
                    my $src_bits = $src->type ? $src->type->bits : 64;
                    if ( $opcode eq 'movzx' && $src_bits == 32 ) {

                        # 32-bit zero-extend: just mov (writes to 32-bit reg, zeros upper 32)
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $rex   = 0x40 | ( $did >= 8 ? 4 : 0 ) | ( $sid >= 8 ? 1 : 0 );
                        my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $sid & 7 );
                        $bytes .= pack( 'CCC', $rex, MOV_R_RM, $modrm );
                    }
                    else {
                        my $dst_r = $resolve->($dst);
                        my $did   = $reg_id->($dst_r);
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $rex_w = ( $dst->type && $dst->type->bits >= 64 ) ? REX_W : 0;
                        my $rex   = 0x40 | $rex_w | ( $did >= 8 ? 4 : 0 ) | ( $sid >= 8 ? 1 : 0 );
                        my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $sid & 7 );
                        if ( $opcode eq 'movzx' && $src_bits <= 8 ) {
                            $bytes .= pack( 'CCCC', $rex, 0x0F, 0xB6, $modrm );
                        }
                        elsif ( $opcode eq 'movzx' && $src_bits <= 16 ) {
                            $bytes .= pack( 'CCCC', $rex, 0x0F, 0xB7, $modrm );
                        }
                        elsif ( $opcode eq 'movsx' && $src_bits <= 8 ) {
                            $bytes .= pack( 'CCCC', $rex, 0x0F, 0xBE, $modrm );
                        }
                        elsif ( $opcode eq 'movsx' && $src_bits <= 16 ) {
                            $bytes .= pack( 'CCCC', $rex, 0x0F, 0xBF, $modrm );
                        }
                        else {
                            # movsx 32->64: MOVSXD (0x63)
                            $bytes .= pack( 'CCC', $rex, 0x63, $modrm );
                        }
                    }
                }
                elsif ( $opcode eq 'add' ||
                    $opcode eq 'sub' ||
                    $opcode eq 'and' ||
                    $opcode eq 'or'  ||
                    $opcode eq 'xor' ||
                    $opcode eq 'adc' ||
                    $opcode eq 'sbb' ) {
                    my $dst_r   = $resolve->($dst);
                    my $did     = $reg_id->($dst_r);
                    my $bits    = $dst->type ? $dst->type->bits : 64;
                    my %imm_ext = ( add => 0,    sub => 5,    and => 4,    or => 1,    xor => 6,    adc => 2,    sbb => 3 );
                    my %reg_op  = ( add => 0x01, sub => 0x29, and => 0x21, or => 0x09, xor => 0x31, adc => 0x11, sbb => 0x19 );
                    my %reg_mem = ( add => 0x03, sub => 0x2B, and => 0x23, or => 0x0B, xor => 0x33, adc => 0x13, sbb => 0x1B );
                    my $rex_w   = $bits >= 64 ? REX_W : 0;
                    if ( $src->kind eq 'imm' ) {
                        my $rex   = 0x40 | $rex_w | ( $did >= 8 ? 1 : 0 );
                        my $ext   = $imm_ext{$opcode};
                        my $modrm = 0xC0 | ( $ext << 3 ) | ( $did & 7 );
                        $bytes .= pack( 'CCCV', $rex, ARITH_IMM, $modrm, $src->value );
                    }
                    elsif ( $src->kind eq 'mem' ) {
                        my $op = $reg_mem{$opcode};
                        my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $src, $did & 7 );
                        my $rex = 0x40 | $rex_w | ( $did >= 8 ? 4 : 0 ) | $rex_x | $rex_b;
                        $bytes .= pack( 'CCC', $rex, $op, $modrm );
                        $bytes .= join '', $extra->@*;
                    }
                    else {
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $rex   = 0x40 | $rex_w | ( $sid >= 8 ? 4 : 0 ) | ( $did >= 8 ? 1 : 0 );
                        my $op    = $reg_op{$opcode};
                        my $modrm = 0xC0 | ( ( $sid & 7 ) << 3 ) | ( $did & 7 );
                        $bytes .= pack( 'CCC', $rex, $op, $modrm );
                    }
                }
                elsif ( $opcode eq 'mul' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $bits  = $dst->type  ? $dst->type->bits : 64;
                    my $rex_w = $bits >= 64 ? REX_W            : 0;
                    if ( $src->kind eq 'imm' ) {

                        # imul dst, dst, imm32  => REX.W 69 /r
                        my $rex   = 0x40 | $rex_w | ( $did >= 8 ? 4 : 0 ) | ( $did >= 8 ? 1 : 0 );
                        my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $did & 7 );
                        $bytes .= pack( 'CCCV', $rex, IMUL_IMM, $modrm, $src->value );
                    }
                    elsif ( $src->kind eq 'mem' ) {

                        # imul dst, [mem]  => REX.W 0F AF /r
                        my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $src, $did & 7 );
                        my $rex = 0x40 | $rex_w | ( $did >= 8 ? 4 : 0 ) | $rex_x | $rex_b;
                        $bytes .= pack( 'CCC', $rex, 0x0F, 0xAF ) . pack( 'C', $modrm );
                        $bytes .= join '', $extra->@*;
                    }
                    else {
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $rex   = 0x40 | $rex_w | ( $did >= 8 ? 4 : 0 ) | ( $sid >= 8 ? 1 : 0 );

                        # imul dst, src  => REX.W 0F AF /r
                        my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $sid & 7 );
                        $bytes .= pack( 'CCC', $rex, 0x0F, 0xAF ) . pack( 'C', $modrm );
                    }
                }
                elsif ( $opcode eq 'umulh' ) {
                    my $dst_r = $resolve->($dst);
                    my $src_r = $resolve->($src);
                    my $did   = $reg_id->($dst_r);
                    my $sid   = $reg_id->($src_r);
                    my $rex_w = REX_W;

                    # MOV RAX, dst  (RAX = dst, first operand; 0x8B: MOV r64, r/m64; reg=dest=RAX, r/m=src=dst)
                    my $rax_rex   = 0x40 | $rex_w | ( $did >= 8 ? 1 : 0 );
                    my $rax_modrm = 0xC0 | ( 0 << 3 ) | ( $did & 7 );
                    $bytes .= pack( 'CCC', $rax_rex, 0x8B, $rax_modrm );

                    # MUL src  (RDX:RAX = RAX * src; /4 = MUL opcode extension)
                    my $mul_rex   = 0x40 | $rex_w | ( $sid >= 8 ? 1 : 0 );
                    my $mul_modrm = 0xC0 | ( 4 << 3 ) | ( $sid & 7 );
                    $bytes .= pack( 'CCC', $mul_rex, 0xF7, $mul_modrm );

                    # MOV dst, RDX  (dst = high 64 bits; 0x89: MOV r/m64, r64; reg=src=RDX, r/m=dest=dst)
                    my $rdx_rex   = 0x40 | $rex_w | ( $did >= 8 ? 1 : 0 );
                    my $rdx_modrm = 0xC0 | ( 2 << 3 ) | ( $did & 7 );
                    $bytes .= pack( 'CCC', $rdx_rex, 0x89, $rdx_modrm );
                }
                elsif ( $opcode eq 'udiv' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $rex_w = ( $dst->type && $dst->type->bits >= 64 ) ? REX_W : 0;

                    # MOV RAX/EAX, dst
                    my $rax_rex   = 0x40 | $rex_w | ( $did >= 8 ? 1 : 0 );
                    my $rax_modrm = 0xC0 | ( 0 << 3 ) | ( $did & 7 );
                    $bytes .= pack( 'CCC', $rax_rex, 0x8B, $rax_modrm );

                    # XOR EDX/RDX, EDX/RDX  (zero high part of dividend)
                    my $xor_rex = 0x40 | $rex_w;
                    $bytes .= pack( 'CCC', $xor_rex, 0x31, 0xD2 );

                    # DIV src  (EDX:EAX or RDX:RAX / src -> quotient; /6 = DIV)
                    if ( $src->kind eq 'mem' ) {
                        my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $src, 6 );
                        my $rex = 0x40 | $rex_w | $rex_x | $rex_b;
                        $bytes .= pack( 'CCC', $rex, 0xF7, $modrm ) . join '', $extra->@*;
                    }
                    else {
                        my $src_r     = $resolve->($src);
                        my $sid       = $reg_id->($src_r);
                        my $div_rex   = 0x40 | $rex_w | ( $sid >= 8 ? 1 : 0 );
                        my $div_modrm = 0xC0 | ( 6 << 3 ) | ( $sid & 7 );
                        $bytes .= pack( 'CCC', $div_rex, 0xF7, $div_modrm );
                    }

                    # MOV dst, RAX/EAX  (dst = quotient)
                    my $mov_rex   = 0x40 | $rex_w | ( $did >= 8 ? 1 : 0 );
                    my $mov_modrm = 0xC0 | ( 0 << 3 ) | ( $did & 7 );
                    $bytes .= pack( 'CCC', $mov_rex, 0x89, $mov_modrm );
                }
                elsif ( $opcode eq 'sdiv' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $rex_w = ( $dst->type && $dst->type->bits >= 64 ) ? REX_W : 0;

                    # MOV RAX/EAX, dst
                    my $rax_rex   = 0x40 | $rex_w | ( $did >= 8 ? 1 : 0 );
                    my $rax_modrm = 0xC0 | ( 0 << 3 ) | ( $did & 7 );
                    $bytes .= pack( 'CCC', $rax_rex, 0x8B, $rax_modrm );

                    # CDQ/CQO  (sign-extend EAX/RAX into EDX/RDX:EAX/RAX)
                    $bytes .= $rex_w ? pack( 'CC', 0x48, 0x99 ) : pack( 'C', 0x99 );

                    # IDIV src  (EDX:EAX or RDX:RAX / src -> quotient, remainder; /7 = IDIV)
                    if ( $src->kind eq 'mem' ) {
                        my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $src, 7 );
                        my $rex = 0x40 | $rex_w | $rex_x | $rex_b;
                        $bytes .= pack( 'CCC', $rex, 0xF7, $modrm ) . join '', $extra->@*;
                    }
                    else {
                        my $src_r     = $resolve->($src);
                        my $sid       = $reg_id->($src_r);
                        my $div_rex   = 0x40 | $rex_w | ( $sid >= 8 ? 1 : 0 );
                        my $div_modrm = 0xC0 | ( 7 << 3 ) | ( $sid & 7 );
                        $bytes .= pack( 'CCC', $div_rex, 0xF7, $div_modrm );
                    }

                    # MOV dst, RAX/EAX  (dst = quotient)
                    my $mov_rex   = 0x40 | $rex_w | ( $did >= 8 ? 1 : 0 );
                    my $mov_modrm = 0xC0 | ( 0 << 3 ) | ( $did & 7 );
                    $bytes .= pack( 'CCC', $mov_rex, 0x89, $mov_modrm );
                }
                elsif ( $opcode eq 'div128_64' || $opcode eq 'rem128_64' ) {
                    my ( $dst, $src_lo, $src_hi, $src_div ) = $inst->operands->@*;
                    my $rex_w = REX_W;

                    # Every operand may be a register or a memory spill slot.  A memory source keeps the value out of
                    # the one reload scratch, which is what lets the spiller satisfy all three sources at once.
                    my $mov_to = sub ( $reg_idx, $op ) {
                        if ( $op->kind eq 'mem' ) {
                            my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $op, $reg_idx );
                            my $rex = 0x40 | $rex_w | ( $reg_idx >= 8 ? 4 : 0 ) | $rex_x | $rex_b;
                            return pack( 'CCC', $rex, 0x8B, $modrm ) . join '', $extra->@*;
                        }
                        my $r     = $resolve->($op);
                        my $rid   = $reg_id->($r);
                        my $rex   = 0x40 | $rex_w | ( $reg_idx >= 8 ? 4 : 0 ) | ( $rid >= 8 ? 1 : 0 );
                        my $modrm = 0xC0 | ( ( $reg_idx & 7 ) << 3 ) | ( $rid & 7 );
                        return pack( 'CCC', $rex, 0x8B, $modrm );
                    };

                    # MOV RAX, src_lo  (0x8B: MOV r64, r/m64; reg=dest=RAX, r/m=src_lo)
                    $bytes .= $mov_to->( 0, $src_lo );

                    # MOV RDX, src_hi
                    $bytes .= $mov_to->( 2, $src_hi );

                    # DIV src_div  (RDX:RAX / src_div -> RAX = quotient, RDX = remainder; /6 = DIV)
                    if ( $src_div->kind eq 'mem' ) {
                        my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $src_div, 6 );
                        my $rex = 0x40 | $rex_w | $rex_x | $rex_b;
                        $bytes .= pack( 'CCC', $rex, 0xF7, $modrm ) . join '', $extra->@*;
                    }
                    else {
                        my $div_r     = $resolve->($src_div);
                        my $div_id    = $reg_id->($div_r);
                        my $div_rex   = 0x40 | $rex_w | ( $div_id >= 8 ? 1 : 0 );
                        my $div_modrm = 0xC0 | ( 6 << 3 ) | ( $div_id & 7 );
                        $bytes .= pack( 'CCC', $div_rex, 0xF7, $div_modrm );
                    }
                    my $store_reg = $opcode eq 'div128_64' ? 0 : 2;

                    # MOV dst, RAX/RDX  (0x89: MOV r/m64, r64; reg=src, r/m=dest)
                    if ( $dst->kind eq 'mem' ) {
                        my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $dst, $store_reg );
                        my $rex = 0x40 | $rex_w | ( $store_reg >= 8 ? 4 : 0 ) | $rex_x | $rex_b;
                        $bytes .= pack( 'CCC', $rex, 0x89, $modrm ) . join '', $extra->@*;
                    }
                    else {
                        my $dst_r       = $resolve->($dst);
                        my $did         = $reg_id->($dst_r);
                        my $store_rex   = 0x40 | $rex_w | ( $did >= 8 ? 1 : 0 );
                        my $store_modrm = 0xC0 | ( $store_reg << 3 ) | ( $did & 7 );
                        $bytes .= pack( 'CCC', $store_rex, 0x89, $store_modrm );
                    }
                }
                elsif ( $opcode eq 'shl' || $opcode eq 'lshr' || $opcode eq 'ashr' ) {
                    my $dst_r  = $resolve->($dst);
                    my $did    = $reg_id->($dst_r);
                    my $bits   = $dst->type ? $dst->type->bits : 64;
                    my %ext    = ( shl => 4, lshr => 5, ashr => 7 );
                    my $rex_w  = $bits >= 64 ? REX_W : 0;
                    my $rex    = 0x40 | $rex_w | ( $did >= 8 ? 1 : 0 );
                    my $extval = $ext{$opcode};
                    if ( $src->kind eq 'imm' ) {

                        # shift by imm8: REX.W C1 /ext ib
                        my $modrm = 0xC0 | ( $extval << 3 ) | ( $did & 7 );
                        $bytes .= pack( 'CCCC', $rex, SHIFT_IMM, $modrm, $src->value );
                    }
                    else {
                        # shift by CL: REX.W D3 /ext rm
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        if ( $sid != 1 ) {
                            my $mrex   = 0x40 | ( $sid >= 8 ? 1 : 0 );
                            my $mmodrm = 0xC0 | ( 1 << 3 ) | ( $sid & 7 );
                            $bytes .= pack( 'CCC', $mrex, 0x8B, $mmodrm );
                        }
                        my $smodrm = 0xC0 | ( $extval << 3 ) | ( $did & 7 );
                        $bytes .= pack( 'CCC', $rex, 0xD3, $smodrm );
                    }
                }
                elsif ( $opcode eq 'alloca' ) {
                    my $asan_off = ( $alloca_top + 15 ) & ~15;
                    $alloca_map->{ $dst->value } = $asan_off if $alloca_map;
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my $size  = $src->value;
                    $alloca_frame = ( $alloca_frame + 15 ) & ~15;
                    $alloca_frame += $size;
                    my $aligned_top = ( $alloca_top + 15 ) & ~15;
                    my $rex         = 0x48 | ( $did >= 8 ? 4 : 0 );
                    my $mod         = ( $aligned_top == 0 ) ? 0 : ( $aligned_top >= -128 && $aligned_top <= 127 ) ? 1 : 2;
                    my $modrm       = ( $mod << 6 ) | ( ( $did & 7 ) << 3 ) | 4;
                    my $sib         = 0x24;
                    $bytes .= pack( 'C', $rex ) . pack( 'CC', 0x8D, $modrm ) . pack( 'C', $sib );
                    $bytes .= pack( 'c', $aligned_top ) if $mod == 1;
                    $bytes .= pack( 'V', $aligned_top ) if $mod == 2;
                    $alloca_top = $aligned_top + $size;
                }
                elsif ( $opcode eq 'lea' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $src, $did );
                    my $rex = 0x48 | $rex_x | $rex_b | ( $did >= 8 ? 4 : 0 );
                    $bytes .= pack( 'C', $rex ) . pack( 'C', 0x8D ) . pack( 'C', $modrm );
                    $bytes .= join '', $extra->@*;
                }
                elsif ( $opcode eq 'atomic_hw_xchg' ) {
                    my ( $mem, $reg ) = $inst->operands->@*;
                    $emit_locked_rmw->( $mem, $reg, "\x87", "\x86" );    # LOCK XCHG r/m, r
                }
                elsif ( $opcode eq 'atomic_hw_cmpxchg' ) {
                    my ( $mem, $accum, $reg ) = $inst->operands->@*;
                    die 'CMPXCHG requires RAX as its implicit accumulator' unless $resolve->($accum) eq $platform->return_register;
                    $emit_locked_rmw->( $mem, $reg, "\x0F\xB1", "\x0F\xB0" );    # LOCK CMPXCHG r/m, r
                }
                elsif ( $opcode eq 'atomic_hw_xadd' ) {
                    my ( $mem, $reg ) = $inst->operands->@*;
                    $emit_locked_rmw->( $mem, $reg, "\x0F\xC1", "\x0F\xC0" );    # LOCK XADD r/m, r
                }
                elsif ( $opcode eq 'atomic_hw_fence' ) {
                    $bytes .= pack( 'CCC', 0x0F, 0xAE, 0xF0 );                   # MFENCE
                }
                elsif ( $opcode eq 'load' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $src, $did );
                    my $bits = ( $src->type && $src->type->kind eq 'int' ) ? $src->type->bits : 64;
                    if ( $bits < 32 ) {
                        my $signed = $src->type && $src->type->kind eq 'int' ? $src->type->signed : 1;
                        my $rex    = 0x40 | $rex_x | $rex_b | ( $did >= 8 ? 4 : 0 );
                        if ($signed) {

                            # movsx r32, r/m8 (0x0F 0xBE) or movsx r32, r/m16 (0x0F 0xBF)
                            my $op2 = ( $bits <= 8 ) ? 0xBE : 0xBF;
                            $bytes .= pack( 'C', $rex ) . pack( 'CCC', 0x0F, $op2, $modrm );
                        }
                        else {
                            # movzx r32, r/m8 (0x0F 0xB6) or movzx r32, r/m16 (0x0F 0xB7)
                            my $op2 = ( $bits <= 8 ) ? 0xB6 : 0xB7;
                            $bytes .= pack( 'C', $rex ) . pack( 'CCC', 0x0F, $op2, $modrm );
                        }
                    }
                    else {
                        my $rex = 0x40 | ( $bits >= 64 ? 0x08 : 0 ) | $rex_x | $rex_b | ( $did >= 8 ? 4 : 0 );
                        if ($rex) { $bytes .= pack( 'C', $rex ) }
                        $bytes .= pack( 'C', MOV_R_RM ) . pack( 'C', $modrm );
                    }
                    $bytes .= join '', $extra->@*;
                }
                elsif ( $opcode eq 'store' ) {
                    my $src_r = $resolve->($src);
                    my $sid   = $reg_id->($src_r);
                    my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $dst, $sid );
                    my $bits = ( $dst->type && $dst->type->kind eq 'int' ) ? $dst->type->bits : 64;
                    if ( $bits <= 8 ) {
                        my $rex = 0x40 | $rex_x | $rex_b | ( $sid >= 8 ? 4 : 0 );
                        $bytes .= pack( 'C', $rex ) . pack( 'CC', 0x88, $modrm );
                    }
                    elsif ( $bits <= 16 ) {
                        my $rex = 0x40 | $rex_x | $rex_b | ( $sid >= 8 ? 4 : 0 );
                        $bytes .= pack( 'C', 0x66 ) . pack( 'C', $rex ) . pack( 'CC', MOV_RM_R, $modrm );
                    }
                    else {
                        my $rex = 0x40 | ( $bits >= 64 ? 0x08 : 0 ) | $rex_x | $rex_b | ( $sid >= 8 ? 4 : 0 );
                        if ($rex) { $bytes .= pack( 'C', $rex ) }
                        $bytes .= pack( 'C', MOV_RM_R ) . pack( 'C', $modrm );
                    }
                    $bytes .= join '', $extra->@*;
                }
                elsif ( $opcode eq 'store_imm' ) {
                    my ( $mem, $imm ) = $inst->operands->@*;
                    my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $mem, 0 );    # /0 ext = mov
                    my $bits = ( $mem->type && $mem->type->kind eq 'int' ) ? $mem->type->bits : 64;
                    if ( $bits <= 8 ) {
                        my $rex = 0x40 | $rex_x | $rex_b;
                        $bytes .= pack( 'C', $rex ) . pack( 'CC', 0xC6, $modrm );
                        $bytes .= join '', $extra->@*;
                        $bytes .= pack( 'C', $imm->value & 0xFF );
                    }
                    elsif ( $bits <= 16 ) {
                        my $rex = 0x40 | $rex_x | $rex_b;
                        $bytes .= pack( 'C', 0x66 ) . pack( 'C', $rex ) . pack( 'CC', MOV_IMM_RM, $modrm );
                        $bytes .= join '', $extra->@*;
                        $bytes .= pack( 'v', $imm->value & 0xFFFF );
                    }
                    else {
                        # `mov r/m64, imm32` sign-extends its 32-bit immediate, so a 64-bit value outside signed 32-bit
                        # range cannot be
                        # put in memory with it: 4294967296 was stored as 0 and 4294967295 as -1. There is no `mov
                        # r/m64, imm64` to fall back on, so the value goes out as its two 32-bit halves, each of which
                        # is exact. A 32-bit store does not sign-extend, and the destination needs no register of its
                        # own, so this costs one extra instruction and nothing else. Only a freshly written slot wants
                        # this: the halves are not written atomically, which does not matter for a value no other thread
                        # can see yet.
                        my $value = $imm->value;
                        $value = $value->numify if ref($value) && $value->isa('Math::BigInt');
                        if ( $bits >= 64 && ( $value > 0x7FFFFFFF || $value < -0x80000000 ) ) {
                            my $base_disp = $mem->value->{disp} // 0;
                            my @halves    = ( [ $base_disp, $value & 0xFFFFFFFF ], [ $base_disp + 4, ( $value >> 32 ) & 0xFFFFFFFF ] );
                            for my $half (@halves) {
                                my $half_mem = Brocken::Jenny::MIR::MachineOperand->new(
                                    kind  => 'mem',
                                    value => { %{ $mem->value }, disp => $half->[0] },
                                    type  => Brocken::Lindsay::IR::Type::i32()
                                );
                                my ( $hmodrm, $hextra, $hrex_x, $hrex_b ) = $mem_modrm->( $half_mem, 0 );
                                $bytes .= pack( 'C', 0x40 | $hrex_x | $hrex_b );            # no REX.W: a 32-bit store
                                $bytes .= pack( 'C', MOV_IMM_RM ) . pack( 'C', $hmodrm );
                                $bytes .= join '', $hextra->@*;
                                $bytes .= pack( 'V', $half->[1] );
                            }
                        }
                        else {
                            my $rex = 0x40 | ( $bits >= 64 ? 0x08 : 0 ) | $rex_x | $rex_b;
                            if ($rex) { $bytes .= pack( 'C', $rex ) }
                            $bytes .= pack( 'C', MOV_IMM_RM ) . pack( 'C', $modrm );
                            $bytes .= join '', $extra->@*;
                            $bytes .= pack( 'V', $value );
                        }
                    }
                }

                # SSE float opcodes
                elsif ( $opcode eq 'fload' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);
                    my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $src, $did );
                    my $bits = $src->type && $src->type->kind eq 'float' ? $src->type->bits     : 64;
                    my $op   = $bits >= 64                               ? [ 0xF2, 0x0F, 0x10 ] : [ 0xF3, 0x0F, 0x10 ];
                    my $rex  = 0x40 | $rex_x | $rex_b | ( $did >= 8 ? 4 : 0 );
                    $bytes .= pack( 'C', $op->[0] );
                    if ( $rex > 0x40 ) { $bytes .= pack( 'C', $rex ) }
                    $bytes .= pack( 'CC', $op->[1], $op->[2] ) . pack( 'C', $modrm );
                    $bytes .= join '', $extra->@*;
                }
                elsif ( $opcode eq 'fstore' ) {
                    my $src_r = $resolve->($src);
                    my $sid   = $reg_id->($src_r);
                    my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $dst, $sid );
                    my $bits = $src->type && $src->type->kind eq 'float' ? $src->type->bits     : 64;
                    my $op   = $bits >= 64                               ? [ 0xF2, 0x0F, 0x11 ] : [ 0xF3, 0x0F, 0x11 ];
                    my $rex  = 0x40 | $rex_x | $rex_b | ( $sid >= 8 ? 4 : 0 );
                    $bytes .= pack( 'C', $op->[0] );
                    if ( $rex > 0x40 ) { $bytes .= pack( 'C', $rex ) }
                    $bytes .= pack( 'CC', $op->[1], $op->[2] ) . pack( 'C', $modrm );
                    $bytes .= join '', $extra->@*;
                }
                elsif ( $opcode eq 'fmov' ) {
                    my $dst_r = $resolve->($dst);
                    my $src_r = $resolve->($src);
                    my $did   = $reg_id->($dst_r);
                    my $sid   = $reg_id->($src_r);
                    my $bits  = $src->type && $src->type->kind eq 'float' ? $src->type->bits     : 64;
                    my $op    = $bits >= 64                               ? [ 0xF2, 0x0F, 0x10 ] : [ 0xF3, 0x0F, 0x10 ];
                    my $rex   = 0x40 | ( $did >= 8 ? 4 : 0 ) | ( $sid >= 8 ? 1 : 0 );
                    my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $sid & 7 );
                    $bytes .= pack( 'C', $op->[0] );
                    if ( $rex > 0x40 ) { $bytes .= pack( 'C', $rex ) }
                    $bytes .= pack( 'CC', $op->[1], $op->[2] ) . pack( 'C', $modrm );
                }
                elsif ( $opcode eq 'fmov_gp2f' ) {
                    my $dst_r = $resolve->($dst);
                    my $src_r = $resolve->($src);
                    my $did   = $reg_id->($dst_r);
                    my $sid   = $reg_id->($src_r);
                    my $bits  = $dst->type ? $dst->type->bits : 32;
                    if ( $sid >= 8 ) {

                        # AMD Zen 4 erratum: MOVD/MOVQ from R8-R15 to XMM
                        # produces wrong results.  Work around by moving
                        # through RAX, which the register allocator reserves
                        # for fmov_gp2f instructions.
                        # mov src, rax   (0x89 /r: reg=src, r/m=rax)
                        my $rex_mov = 0x40 | 0x08 | ( $sid >= 8 ? 0x04 : 0 );
                        my $modrm_m = 0xC0 | ( ( $sid & 7 ) << 3 ) | 0;
                        $bytes .= pack( 'C', $rex_mov ) if $rex_mov > 0x40;
                        $bytes .= pack( 'CC', 0x89, $modrm_m );

                        # movq rax, xmm  (same as normal path with sid=0)
                        my $rex = $bits >= 64 ? 0x48 : 0x40;
                        $rex |= ( $did >= 8 ? 0x04 : 0 ) | ( 0 >= 8 ? 1 : 0 );
                        my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | 0;
                        $bytes .= pack( 'C',  0x66 );
                        $bytes .= pack( 'C',  $rex ) if $rex > 0x40;
                        $bytes .= pack( 'CC', 0x0F, 0x6E ) . pack( 'C', $modrm );
                    }
                    else {
                        my $rex = $bits >= 64 ? 0x48 : 0x40;
                        $rex |= ( $did >= 8 ? 4 : 0 ) | ( $sid >= 8 ? 1 : 0 );
                        my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $sid & 7 );
                        $bytes .= pack( 'C',  0x66 );
                        $bytes .= pack( 'C',  $rex ) if $rex > 0x40;
                        $bytes .= pack( 'CC', 0x0F, 0x6E ) . pack( 'C', $modrm );
                    }
                }
                elsif ( $opcode eq 'fadd' ||
                    $opcode eq 'fsub'  ||
                    $opcode eq 'fmul'  ||
                    $opcode eq 'fdiv'  ||
                    $opcode eq 'fsqrt' ||
                    $opcode eq 'fmin'  ||
                    $opcode eq 'fmax' ) {
                    my $dst_r = $resolve->($dst);
                    my $src_r = $resolve->($src);
                    my $did   = $reg_id->($dst_r);
                    my $sid   = $reg_id->($src_r);
                    my $bits  = $dst->type ? $dst->type->bits : 32;
                    my %ss_op = ( fadd => 0x58, fsub => 0x5C, fmul => 0x59, fdiv => 0x5E, fsqrt => 0x51, fmin => 0x5D, fmax => 0x5F );
                    my $op    = $bits >= 64 ? [ 0xF2, 0x0F, $ss_op{$opcode} ] : [ 0xF3, 0x0F, $ss_op{$opcode} ];
                    my $rex   = 0x40 | ( $did >= 8 ? 4 : 0 ) | ( $sid >= 8 ? 1 : 0 );
                    my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $sid & 7 );
                    $bytes .= pack( 'C', $op->[0] );
                    if ( $rex > 0x40 ) { $bytes .= pack( 'C', $rex ) }
                    $bytes .= pack( 'CC', $op->[1], $op->[2] ) . pack( 'C', $modrm );
                }
                elsif ( $opcode eq 'cvtsi2sd' ) {
                    my $dst_r = $resolve->($dst);
                    my $src_r = $resolve->($src);
                    my $did   = $reg_id->($dst_r);
                    my $sid   = $reg_id->($src_r);
                    my $bits  = $src->type ? $src->type->bits : 64;

                    # The opcode name says `sd`, but as with fload/fstore/fmov
                    # this handles both float widths and the prefix picks which:
                    # F2 is the double form (cvtsi2sd), F3 the single one (cvtsi2ss). The float width lives on the
                    # destination; the `bits` above is the *integer* source width, which only decides REX.W.
                    my $fbits = $dst->type && $dst->type->kind eq 'float' ? $dst->type->bits : 64;
                    my $rex   = 0x40 | ( $did >= 8 ? 4 : 0 ) | ( $sid >= 8 ? 1 : 0 );
                    $rex |= 0x48 if $bits >= 64;
                    my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $sid & 7 );
                    $bytes .= pack( 'C', $fbits >= 64 ? 0xF2 : 0xF3 );
                    if ( $rex > 0x40 ) { $bytes .= pack( 'C', $rex ) }
                    $bytes .= pack( 'CCC', 0x0F, 0x2A, $modrm );
                }
                elsif ( $opcode eq 'cvttsd2si' ) {
                    my $dst_r = $resolve->($dst);
                    my $src_r = $resolve->($src);
                    my $did   = $reg_id->($dst_r);
                    my $sid   = $reg_id->($src_r);
                    my $bits  = $dst->type ? $dst->type->bits : 64;

                    # As above: F2 is cvttsd2si (double source), F3 is cvttss2si (single source). The float width is on
                    # the source; `bits` is the integer destination width and only decides REX.W. Reading a
                    # single-precision value as a double here is what left `my i64 $j = $f32;` wrong even once the f32
                    # slot itself was stored and loaded correctly.
                    my $fbits = $src->type && $src->type->kind eq 'float' ? $src->type->bits : 64;
                    my $rex   = 0x40 | ( $did >= 8 ? 4 : 0 ) | ( $sid >= 8 ? 1 : 0 );
                    $rex |= 0x48 if $bits >= 64;
                    my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $sid & 7 );
                    $bytes .= pack( 'C', $fbits >= 64 ? 0xF2 : 0xF3 );
                    if ( $rex > 0x40 ) { $bytes .= pack( 'C', $rex ) }
                    $bytes .= pack( 'CCC', 0x0F, 0x2C, $modrm );
                }
                elsif ( $opcode eq 'fxor' || $opcode eq 'fand' ) {
                    my $dst_r = $resolve->($dst);
                    my $src_r = $resolve->($src);
                    my $did   = $reg_id->($dst_r);
                    my $sid   = $reg_id->($src_r);
                    my $bits  = $dst->type ? $dst->type->bits : 32;
                    my %ss_op = ( fxor => 0x57, fand => 0x54 );
                    my $op    = $bits >= 64 ? [ 0x66, 0x0F, $ss_op{$opcode} ] : [ 0x0F, $ss_op{$opcode} ];
                    my $rex   = 0x40 | ( $did >= 8 ? 4 : 0 ) | ( $sid >= 8 ? 1 : 0 );
                    my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $sid & 7 );

                    if ( $bits >= 64 ) {
                        $bytes .= pack( 'C', $op->[0] );
                        if ( $rex > 0x40 ) { $bytes .= pack( 'C', $rex ) }
                        $bytes .= pack( 'CC', $op->[1], $op->[2] ) . pack( 'C', $modrm );
                    }
                    else {
                        $bytes .= pack( 'CCC', $rex, $op->[0], $op->[1] ) . pack( 'C', $modrm );
                    }
                }
                elsif ( $opcode eq 'fcmp' ) {
                    my $dst_r = $resolve->($dst);
                    my $src_r = $resolve->($src);
                    my $did   = $reg_id->($dst_r);
                    my $sid   = $reg_id->($src_r);
                    my $bits  = $dst->type  ? $dst->type->bits     : 32;
                    my $op    = $bits >= 64 ? [ 0x66, 0x0F, 0x2E ] : [ 0x0F, 0x2E ];
                    my $rex   = 0x40 | ( $did >= 8 ? 4 : 0 ) | ( $sid >= 8 ? 1 : 0 );
                    my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $sid & 7 );

                    if ( $bits >= 64 ) {
                        $bytes .= pack( 'C', $op->[0] );
                        if ( $rex > 0x40 ) { $bytes .= pack( 'C', $rex ) }
                        $bytes .= pack( 'CC', $op->[1], $op->[2] ) . pack( 'C', $modrm );
                    }
                    else {
                        $bytes .= pack( 'CCC', $rex, $op->[0], $op->[1] ) . pack( 'C', $modrm );
                    }
                }
                elsif ( $opcode eq 'label' ) {
                    $labels{ $dst->value } = $current_offset->();
                }
                elsif ( $opcode eq 'jmp' ) {
                    push @fixups, { offset => $current_offset->(), type => 'jmp_rel32', target => $dst->value, size => 5 };
                    $bytes .= pack( 'C', JMP_REL32 ) . "\x00\x00\x00\x00";
                }
                elsif ( $opcode eq 'beq' || $opcode eq 'bne' ) {
                    my $cond_r = $resolve->($dst);
                    my $cid    = $reg_id->($cond_r);

                    # cmp reg, 0: REX.W 83 /7 0  (4 bytes)
                    my $rex   = 0x48 | ( $cid >= 8 ? 1 : 0 );
                    my $modrm = 0xC0 | ( 7 << 3 ) | ( $cid & 7 );
                    $bytes .= pack( 'CCCC', $rex, CMP_IMM8, $modrm, 0 );
                    my $jcc = ( $opcode eq 'beq' ? JE : JNE );
                    push @fixups, { offset => $current_offset->(), type => 'jcc_rel32', jcc => $jcc, target => $src->value, size => 6 };
                    $bytes .= pack( 'CC', 0x0F, $jcc ) . "\x00\x00\x00\x00";
                }
                elsif ( $opcode eq 'cmp' ) {
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);

                    # Use operand type width: 64-bit for i64, 32-bit for narrower types.  Narrow signed values are
                    # loaded with movsx (sign- extending to 64 bits), but 32-bit cmp on the lower 32 bits is still
                    # correct because the sign bit is preserved at bit 31.
                    # Using 64-bit cmp for i32 would be wrong because 32-bit mov zero-extends, making negative values
                    # appear as large 64-bit positive numbers.
                    my $bits  = $dst->type  ? $dst->type->bits : 32;
                    my $rex_w = $bits >= 64 ? REX_W            : 0;
                    if ( $src->kind eq 'imm' ) {
                        my $rex   = 0x40 | $rex_w | ( $did >= 8 ? 1 : 0 );
                        my $modrm = 0xC0 | ( 7 << 3 ) | ( $did & 7 );
                        $bytes .= pack( 'CCCV', $rex, ARITH_IMM, $modrm, $src->value );
                    }
                    elsif ( $src->kind eq 'mem' ) {
                        my ( $modrm, $extra, $rex_x, $rex_b ) = $mem_modrm->( $src, $did & 7 );
                        my $rex = 0x40 | $rex_w | ( $did >= 8 ? 4 : 0 ) | $rex_x | $rex_b;
                        $bytes .= pack( 'CCC', $rex, 0x3B, $modrm );
                        $bytes .= join '', $extra->@*;
                    }
                    else {
                        my $src_r = $resolve->($src);
                        my $sid   = $reg_id->($src_r);
                        my $rex   = 0x40 | $rex_w | ( $did >= 8 ? 4 : 0 ) | ( $sid >= 8 ? 1 : 0 );
                        my $modrm = 0xC0 | ( ( $did & 7 ) << 3 ) | ( $sid & 7 );
                        $bytes .= pack( 'CCC', $rex, 0x3B, $modrm );
                    }
                }
                elsif ( $opcode eq 'sete' ||
                    $opcode eq 'setne' ||
                    $opcode eq 'setl'  ||
                    $opcode eq 'setg'  ||
                    $opcode eq 'setle' ||
                    $opcode eq 'setge' ||
                    $opcode eq 'setb'  ||
                    $opcode eq 'seta'  ||
                    $opcode eq 'setbe' ||
                    $opcode eq 'setae' ||
                    $opcode eq 'setp'  ||
                    $opcode eq 'setnp' ) {
                    my %cc = (
                        sete  => 0x94,
                        setne => 0x95,
                        setl  => 0x9C,
                        setg  => 0x9F,
                        setle => 0x9E,
                        setge => 0x9D,
                        setb  => 0x92,
                        seta  => 0x97,
                        setbe => 0x96,
                        setae => 0x93,
                        setp  => 0x9A,
                        setnp => 0x9B
                    );
                    my $dst_r = $resolve->($dst);
                    my $did   = $reg_id->($dst_r);

                    # Zero register first (32-bit mov reg,0 clears upper 32 on x86_64, doesn't clobber flags)
                    my $zx_rex = 0x40 | ( $did >= 8 ? 1 : 0 );
                    $bytes .= pack( 'C', $zx_rex ) if $zx_rex != 0x40;
                    $bytes .= pack( 'C', 0xB8 + ( $did & 7 ) ) . pack( 'V', 0 );
                    my $rex   = 0x40 | ( $did >= 8 ? 1 : 0 );
                    my $modrm = 0xC0 | ( $did & 7 );
                    $bytes .= pack( 'CCC', $rex, 0x0F, $cc{$opcode} ) . pack( 'C', $modrm );
                }
                elsif ( $opcode eq 'ctx_swap' ) {
                    my $ctx_r    = $resolve->($dst);        # fiber register (r12)
                    my $cid      = $reg_id->($ctx_r);
                    my $target_r = $resolve->($src);        # target FCB pointer
                    my $tid      = $reg_id->($target_r);
                    my $fcl      = fcb_layout($platform);

                    # 1. mov r11, rsp -- save current SP
                    $bytes .= pack( 'CCC', 0x4C, 0x8B, 0xDC );

                    # 2. Save callee regs to current FCB
                    my @callee = $fcl->{saved}->@*;
                    for my $off_idx ( 0 .. $#callee ) {
                        my $reg  = $callee[$off_idx];
                        my $rid  = $reg_id->($reg);
                        my $disp = $off_idx * 8;
                        my $rex  = 0x48 | ( $rid >= 8 ? 4 : 0 ) | ( $cid >= 8 ? 1 : 0 );
                        my $rm   = $cid & 7;
                        my $mod  = $disp ? 2 : 0;
                        $mod = 1 if $mod == 0 && $rm == 5;
                        my $modrm = ( $mod << 6 ) | ( ( $rid & 7 ) << 3 ) | $rm;
                        $bytes .= pack( 'C', $rex ) . pack( 'C', 0x89 );

                        if ( $rm == 4 ) {
                            $bytes .= pack( 'CC', $modrm, 0x24 );
                        }
                        else {
                            $bytes .= pack( 'C', $modrm );
                        }
                        if    ( $mod == 2 ) { $bytes .= pack( 'V', $disp ) }
                        elsif ( $mod == 1 ) { $bytes .= "\x00" }
                    }

                    # 3. Save SP (r11) at FCB.saved_sp
                    my $rsp_off = $fcl->{saved_sp};
                    my $rex_s   = 0x48 | 0x04 | ( $cid >= 8 ? 0x01 : 0 );
                    my $rm_s    = $cid & 7;
                    my $mod_s   = $rsp_off ? 2 : 0;
                    $mod_s = 1 if $mod_s == 0 && $rm_s == 5;
                    my $modrm_s = ( $mod_s << 6 ) | ( ( 0xB & 7 ) << 3 ) | $rm_s;
                    $bytes .= pack( 'C', $rex_s ) . pack( 'C', 0x89 );
                    if ( $rm_s == 4 ) { $bytes .= pack( 'CC', $modrm_s, 0x24 ) }
                    else              { $bytes .= pack( 'C', $modrm_s ) }
                    if    ( $mod_s == 2 ) { $bytes .= pack( 'V', $rsp_off ) }
                    elsif ( $mod_s == 1 ) { $bytes .= "\x00" }

                    # 4. Compute resume_pc -- LEA r10, [rip + rel] placeholder
                    my $lea_off = $current_offset->();
                    $bytes .= pack( 'C*', 0x4C, 0x8D, 0x15, 0x00, 0x00, 0x00, 0x00 );

                    # 5. Store resume_pc at FCB[64]
                    $bytes .= pack( 'C*', 0x4D, 0x89, 0x54, 0x24, 0x40 );

                    # 6. Switch fiber register to target FCB
                    my $rex_m   = 0x48 | ( $cid >= 8 ? 1 : 0 ) | ( $tid >= 8 ? 4 : 0 );
                    my $modrm_m = 0xC0 | ( ( $tid & 7 ) << 3 ) | ( $cid & 7 );
                    $bytes .= pack( 'C', $rex_m ) . pack( 'CC', 0x89, $modrm_m );

                    # 7. Load target resume_pc FIRST (before restoring r12)
                    $bytes .= pack( 'C*', 0x4D, 0x8B, 0x54, 0x24, 0x40 );

                    # 8. Restore callee regs from target FCB (rsp last -- r12 not restored,
                    #    it was set to the target FCB address in step 6 and the FCB
                    #    self-pointer at FCB[16] equals the same value, so skipping it
                    #    avoids a redundant load that clobbers the base register mid-loop)
                    my @cregs = ( $fcl->{saved}->@*, 'rsp' );
                    for my $off_idx ( 0 .. $#cregs ) {
                        my $reg = $cregs[$off_idx];
                        next if $reg eq $platform->fiber_reg;
                        my $rid  = $reg_id->($reg);
                        my $disp = $off_idx * 8;
                        my $rex  = 0x48 | ( $rid >= 8 ? 4 : 0 ) | ( $cid >= 8 ? 1 : 0 );
                        my $rm   = $cid & 7;
                        my $mod  = $disp ? 2 : 0;
                        $mod = 1 if $mod == 0 && $rm == 5;
                        my $modrm = ( $mod << 6 ) | ( ( $rid & 7 ) << 3 ) | $rm;
                        $bytes .= pack( 'C', $rex ) . pack( 'C', 0x8B );

                        if ( $rm == 4 ) {
                            $bytes .= pack( 'CC', $modrm, 0x24 );
                        }
                        else {
                            $bytes .= pack( 'C', $modrm );
                        }
                        if    ( $mod == 2 ) { $bytes .= pack( 'V', $disp ) }
                        elsif ( $mod == 1 ) { $bytes .= "\x00" }
                    }

                    # 9. jmp r10 -- jump to target's resume_pc
                    $bytes .= pack( 'C*', 0x41, 0xFF, 0xE2 );

                    # 10. Patch LEA to point after jmp r10
                    my $after = $current_offset->();
                    my $rel   = $after - $lea_off - 7;
                    substr $bytes, $lea_off + 3, 4, pack( 'V', $rel );
                }
                elsif ( $opcode eq 'syscall' ) {
                    $bytes .= pack( 'CC', 0x0F, 0x05 );
                }
                elsif ( $opcode eq 'lea_func' ) {
                    my $dst_r     = $resolve->($dst);
                    my $did       = $reg_id->($dst_r);
                    my $func_name = $src->value;
                    my $rex       = 0x48 | ( $did >= 8 ? 4 : 0 );
                    my $modrm     = 0x05 | ( ( $did & 7 ) << 3 );
                    push @func_fixups, { offset => $current_offset->() + 3, type => 'lea_rel32', target => $func_name };
                    $bytes .= pack( 'C', $rex ) . pack( 'CC', 0x8D, $modrm ) . "\x00\x00\x00\x00";
                }
                elsif ( $opcode eq 'lea_rodata' ) {
                    my $dst_r      = $resolve->($dst);
                    my $did        = $reg_id->($dst_r);
                    my $label_name = $src->value;
                    my $rex        = 0x48 | ( $did >= 8 ? 4 : 0 );
                    my $modrm      = 0x05 | ( ( $did & 7 ) << 3 );
                    push @func_fixups, { offset => $current_offset->() + 3, type => 'lea_rodata_rel32', target => $label_name };
                    $bytes .= pack( 'C', $rex ) . pack( 'CC', 0x8D, $modrm ) . "\x00\x00\x00\x00";
                }
                elsif ( $opcode eq 'call_func' ) {
                    my $func_name = $dst->value;
                    push @func_fixups, { offset => $current_offset->(), type => 'call_rel32', target => $func_name, library => $inst->ffi_library };
                    $bytes .= pack( 'C', 0xE8 ) . "\x00\x00\x00\x00";
                }
                elsif ( $opcode eq 'call_indirect' ) {
                    my $src_r = $resolve->($src);
                    my $sid   = $reg_id->($src_r);
                    my $rex   = $sid >= 8 ? 0x41 : 0x00;
                    my $modrm = 0xD0 | ( $sid & 7 );
                    if ($rex) { $bytes .= pack( 'C', $rex ) }
                    $bytes .= pack( 'CC', 0xFF, $modrm );
                }
                elsif ( $opcode eq 'jmp_func' ) {
                    my $func_name = $dst->value;
                    push @func_fixups, { offset => $current_offset->(), type => 'jmp_func_rel32', target => $func_name };
                    $bytes .= pack( 'C', 0xE9 ) . "\x00\x00\x00\x00";
                }
                elsif ( $opcode eq 'ret' ) {
                    if ( $is_leaf && !$needs_frame ) {
                        $bytes .= pack( 'C', RET_BYTE );
                    }
                    else {
                        for my $i ( reverse 0 .. $#$used_callee ) {
                            my $reg = $used_callee->[$i];
                            my $rid = $reg_id->($reg);
                            my $off = $total_frame - $call_arg_frame - ( $i * 8 ) - 8;
                            my $rex = 0x48 | ( $rid >= 8 ? 4 : 0 );
                            $bytes .= pack( 'C', $rex ) . pack( 'CCCV', 0x8B, ( 2 << 6 ) | ( ( $rid & 7 ) << 3 ) | 4, 0x24, $off );
                        }
                        $bytes .= pack( 'CCC', 0x48, 0x89, 0xEC );    # mov rsp, rbp
                        $bytes .= pack( 'C',   POP_BASE + 5 );        # pop rbp
                        $bytes .= pack( 'C',   RET_BYTE );
                    }
                }
            }
        }
        for my $fixup (@fixups) {
            my $target_pos = $labels{ $fixup->{target} };
            die "undefined label: $fixup->{target}" unless defined $target_pos;
            my $src_pos = $fixup->{offset};
            my $rel     = $target_pos - ( $src_pos + $fixup->{size} );
            if ( $fixup->{type} eq 'jmp_rel32' ) {
                substr $bytes, $fixup->{offset} + 1, 4, pack( 'V', $rel & 0xFFFFFFFF );
            }
            elsif ( $fixup->{type} eq 'jcc_rel32' ) {
                substr $bytes, $fixup->{offset} + 2, 4, pack( 'V', $rel & 0xFFFFFFFF );
            }
        }
        %$label_map = %labels if $label_map;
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
                    # one below it.  Neither is a spill slot, and counting it here would both size the spill area wrong
                    # and overlap the outgoing argument area.  _compute_call_arg_frame sizes the latter.
                    next if $addr->{raw};
                    $max_disp = List::Util::max( $max_disp, $addr->{disp} // 0 );
                    $found    = 1;
                }
            }
        }
        return $found ? ( ( $max_disp + 8 + 15 ) & ~15 ) : 0;
    }

    # Size of the outgoing argument area at the bottom of the frame, holding the arguments the register set could not
    # carry.  A callee reads those at fixed offsets off the caller's stack pointer and `call` does not move it.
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

    # Builds DWARF debug sections from IR functions and emitted code.
    # Returns a hashref of section_name => bytes suitable for Linker::set_debug_data.
    method build_debug_data(
        $ir_funcs, $func_blobs,
        $source_file   = 'source.brocken',
        $text_base     = 0,
        $class_info    = {},
        $debug_level   = 0,
        $eh_frame_base = 0
    ) {
        require Brocken::Jenny::Linker::DWARF;
        my @func_ranges;
        my @source_locs;
        my $text_offset = 0;
        my %ir_by_name  = map { $_->name => $_ } @$ir_funcs;

        # Debug ranges must follow emitted blobs, not the IR list: codegen skips empty functions and appends helper
        # blobs (setjmp stubs, GC class trampolines) that have no matching IR function. Indexing the two arrays in
        # lockstep used to misalign every range after the first extra blob, which made .eh_frame FDEs point at the
        # wrong code.
        for my $blob (@$func_blobs) {
            my $fname      = $blob->{name};
            my $ir_name    = $fname eq '_real_main' ? '_BROCKEN_ENTRY' : $fname;
            my $ir_fn      = $ir_by_name{$ir_name};
            my $fstart     = $text_offset;
            my $fend       = $text_offset + length( $blob->{bytes} );
            my $alloca_map = $blob->{alloca_map} // {};

            # Collect params from IR function
            my @params;
            if ($ir_fn) {
                for my $p ( $ir_fn->params->@* ) {
                    next if $p->name && $p->name eq '%__heap_base';
                    my $vreg = '%' . $p->name . '.addr';
                    my $slot = $alloca_map->{$vreg};
                    push @params,
                        { name => ( $p->name =~ s/^%//r ), type => 'Int', slot => defined $slot ? $slot : 0, line => 0, col => 0, artificial => 0 };
                }
            }

            # Collect locals from IR alloca instructions with debug metadata
            my @locals;
            if ($ir_fn) {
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
            }
            my $func_source_file = $fname =~ /^Brocken::Runtime::/ ? '<runtime>' : $source_file;
            push @func_ranges,
                {
                name        => $fname,
                start       => $fstart,
                end         => $fend,
                params      => \@params,
                locals      => \@locals,
                source_file => $func_source_file,
                unwind      => $blob->{unwind} // {}
                };

            # Collect source_locs from IR instructions using precise byte offsets from source_map
            my $source_map = $blob->{source_map} // {};
            my $inst_idx   = 0;
            if ($ir_fn) {
                for my $block ( $ir_fn->blocks->@* ) {
                    for my $inst ( $block->instructions->@* ) {
                        if ( $inst->line ) {
                            my $offset = defined( $source_map->{$inst_idx} ) ? $fstart + $source_map->{$inst_idx} : $fstart;
                            push @source_locs, { offset => $offset, line => $inst->line, col => $inst->col, file => $func_source_file };
                        }
                        $inst_idx++;
                    }
                }
            }
            $text_offset = $fend;
        }
        my %seen;
        my @uniq_files = grep { !$seen{$_}++ } map { $_->{source_file} // $source_file } @func_ranges;
        my $dwarf      = Brocken::Jenny::Linker::DWARF->new(
            source_locs   => \@source_locs,
            text_base     => $text_base,
            source_file   => $source_file,
            source_files  => \@uniq_files,
            func_ranges   => \@func_ranges,
            class_info    => $class_info,
            arch          => 'x64',
            platform      => $platform,
            debug         => $debug_level,
            eh_frame_base => $eh_frame_base
        );
        return $dwarf->build_all;
    }
};
#
1;
