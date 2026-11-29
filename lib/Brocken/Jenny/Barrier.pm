package Brocken::Jenny::Barrier v0.0.1 {

    # Native lowering for process-owned barriers. Darwin never shipped the pthread_barrier API, so both source and IR
    # lowering reject macOS before an unavailable symbol can reach Mach-O. Everywhere else create allocates and zeroes
    # a generously sized block (POSIX pthread_barrier_t embeds a mutex and condition variable, so 64 bytes is not
    # enough on glibc), then initializes it with the platform primitive. No runtime helper is exported, so the ABI
    # marker stays at abi_v1 and the same MIR shape works for x86-64, ARM64, and RISC-V64.

    use v5.42;
    no warnings qw[portable];
    use Carp ();
    use Brocken::Jenny::MIR;
    use Brocken::Jenny::ThreadHeap;

    use constant BARRIER_SIZE => 128;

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

    sub _barrier_names ($platform) {
        return ( 'InitializeSynchronizationBarrier', 'EnterSynchronizationBarrier' ) if $platform->is_windows;
        return ( 'pthread_barrier_init', 'pthread_barrier_wait' );
    }

    sub emit ( $mbb, $platform, $inst, $ops ) {
        Carp::croak('Barriers are not supported on macOS targets')
            if $platform->is_macos;

        my $opcode = $inst->opcode;
        my $tag    = $opcode;
        my $ptr    = Brocken::Lindsay::IR::Type::ptr();
        my ( $init, $wait ) = _barrier_names($platform);

        if ( $opcode eq 'barrier_create' ) {
            my $count = $ops->[0];
            my $dst   = _vreg( $inst->name, $ptr );
            Brocken::Jenny::ThreadHeap::alloc( $mbb, $platform, $dst, BARRIER_SIZE(), $tag );
            Brocken::Jenny::ThreadHeap::zero( $mbb, $dst, BARRIER_SIZE(), "$tag.barrier" );
            if ( $platform->is_windows ) {
                _emit_registered_call( $mbb, $platform, $init, [ $dst, $count, _imm(0) ], $tag );
            }
            else {
                _emit_registered_call( $mbb, $platform, $init, [ $dst, _imm(0), $count ], $tag );
            }
            return 1;
        }

        my $barrier = $ops->[0];
        if ( $opcode eq 'barrier_wait' ) {
            # Windows' EnterSynchronizationBarrier also takes a flags word; leaving it unset would pass whatever happens
            # to be in rdx (often a worker argument) and Windows would raise STATUS_INVALID_PARAMETER on reserved bits.
            my $args = $platform->is_windows ? [ $barrier, _imm(0) ] : [$barrier];
            return _emit_registered_call( $mbb, $platform, $wait, $args, $tag );
        }
        Carp::croak("Unsupported barrier opcode '$opcode'");
    }

};

1;
