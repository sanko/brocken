package Brocken::Jenny::Mutex v0.0.1 {

    # Native lowering for the process-owned mutex handles. Storage is malloc'd and zeroed by create; the platform's
    # lock/unlock calls then operate directly on that handle. No runtime helper is exported, so the runtime ABI stays
    # at abi_v1 and the same MIR shape works for x86-64, ARM64, and RISC-V64.

    use v5.42;
    no warnings qw[portable];
    use Carp ();
    use Brocken::Jenny::MIR;
    use Brocken::Jenny::ThreadHeap;

    use constant MUTEX_SIZE => 64;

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

    sub _mutex_names ($platform) {
        return ( 'AcquireSRWLockExclusive', 'ReleaseSRWLockExclusive' ) if $platform->is_windows;
        return ( 'pthread_mutex_lock', 'pthread_mutex_unlock' );
    }

    sub emit ( $mbb, $platform, $inst, $ops ) {
        my $opcode = $inst->opcode;
        my $tag    = $opcode;
        my $ptr    = Brocken::Lindsay::IR::Type::ptr();

        if ( $opcode eq 'mutex_create' ) {
            my $dst = _vreg( $inst->name, $ptr );
            Brocken::Jenny::ThreadHeap::alloc( $mbb, $platform, $dst, MUTEX_SIZE(), $tag );
            Brocken::Jenny::ThreadHeap::zero( $mbb, $dst, MUTEX_SIZE(), "$tag.mutex" );
            if ( !$platform->is_windows ) {
                _emit_registered_call(
                    $mbb, $platform, 'pthread_mutex_init', [ $dst, _imm(0) ], $tag
                );
            }
            return 1;
        }

        my $handle = $ops->[0];
        if ( $opcode eq 'mutex_acquire' ) {
            my ($lock) = _mutex_names($platform);
            return _emit_registered_call( $mbb, $platform, $lock, [$handle], $tag );
        }
        if ( $opcode eq 'mutex_release' ) {
            my ( undef, $unlock ) = _mutex_names($platform);
            return _emit_registered_call( $mbb, $platform, $unlock, [$handle], $tag );
        }
        Carp::croak("Unsupported mutex opcode '$opcode'");
    }

};

1;
