package Brocken::Jenny::Condvar v0.0.1 {

    # Native lowering for the process-owned condition-variable handles. Storage comes from the process shared arena via
    # bump_alloc and is zeroed by create; the platform's wait/signal calls then operate directly on that handle. No new
    # runtime helper is exported, so the runtime ABI stays at abi_v1 and the same MIR shape works for x86-64, ARM64,
    # and RISC-V64.

    use v5.42;
    no warnings qw[portable];
    use Carp ();
    use Brocken::Jenny::MIR;
    use Brocken::Jenny::ThreadHeap;

    use constant CONDVAR_SIZE => 64;

    sub _mi ( $opcode, $operands, $comment ) {
        return Brocken::Jenny::MIR::MachineInstruction->new(
            opcode   => $opcode,
            operands => $operands,
            comment  => $comment
        );
    }

    sub _imm ( $value ) {
        return Brocken::Jenny::MIR::MachineOperand->new(
            kind => 'imm', value => $value,
            type => Brocken::Lindsay::IR::Type::i64()
        );
    }

    sub _vreg ( $name, $type ) {
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $name, type => $type );
    }

    sub _func ($name) {
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => $name );
    }

    sub _phys ($name) {
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $name );
    }

    # MIR ABI calls move their arguments into physical registers before `call_func`; the comment carries the callee name
    # so compiled MIR snapshots can pin the platform primitive without depending on register allocation.
    sub _emit_registered_call ( $mbb, $platform, $name, $args, $tag ) {
        my $kinds = [ map { 'int' } @$args ];
        my @locations = $platform->abi->argument_locations($kinds)->@*;
        for my $i ( 0 .. $#$args ) {
            $mbb->add_instruction(
                _mi( 'mov', [ _phys( $locations[$i] ), $args->[$i] ], "$tag $name arg$i" )
            );
        }
        $mbb->add_instruction( _mi( 'call_func', [ _func($name) ], "$tag $name") );
        return 1;
    }

    sub _condvar_names ($platform) {
        return ( 'InitializeConditionVariable', 'SleepConditionVariableSRW', 'WakeConditionVariable',
            'WakeAllConditionVariable' ) if $platform->is_windows;
        return ( 'pthread_cond_init', 'pthread_cond_wait', 'pthread_cond_signal', 'pthread_cond_broadcast' );
    }

    sub emit ( $mbb, $platform, $inst, $ops ) {
        my $opcode = $inst->opcode;
        my $tag    = $opcode;
        my $ptr    = Brocken::Lindsay::IR::Type::ptr();
        my ( $init, $wait, $signal, $broadcast ) = _condvar_names($platform);

        if ( $opcode eq 'condvar_create' ) {
            my $dst = _vreg( $inst->name, $ptr );
            Brocken::Jenny::ThreadHeap::alloc_shared( $mbb, $platform, $dst, CONDVAR_SIZE(), $tag );
            Brocken::Jenny::ThreadHeap::zero( $mbb, $dst, CONDVAR_SIZE(), "$tag.condvar" );
            if ( $platform->is_windows ) {
                _emit_registered_call( $mbb, $platform, $init, [$dst], $tag );
            }
            else {
                _emit_registered_call( $mbb, $platform, $init, [ $dst, _imm(0) ], $tag );
            }
            return 1;
        }

        my $condvar = $ops->[0];
        if ( $opcode eq 'condvar_wait' ) {
            my $mutex = $ops->[1];
            if ( $platform->is_windows ) {
                return _emit_registered_call(
                    $mbb, $platform, $wait, [ $condvar, $mutex, _imm(0xFFFFFFFF), _imm(0) ], $tag
                );
            }
            return _emit_registered_call( $mbb, $platform, $wait, [ $condvar, $mutex ], $tag );
        }
        if ( $opcode eq 'condvar_signal' ) {
            return _emit_registered_call( $mbb, $platform, $signal, [$condvar], $tag );
        }
        if ( $opcode eq 'condvar_broadcast' ) {
            return _emit_registered_call( $mbb, $platform, $broadcast, [$condvar], $tag );
        }
        Carp::croak("Unsupported condvar opcode '$opcode'");
    }

};

1;
