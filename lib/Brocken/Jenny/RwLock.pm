package Brocken::Jenny::RwLock v0.0.1 {

    # Native lowering for process-owned reader-writer locks. Storage comes from the process shared arena via bump_alloc
    # and is zeroed by create; POSIX then runs pthread_rwlock_init, while Windows uses SRWLOCK_INIT (all zeroes) and
    # needs no constructor call. The lock/unlock
    # opcodes choose the shared or exclusive primitive directly, so no runtime helper is exported and the ABI stays at
    # abi_v1. The same MIR shape works for x86-64, ARM64, and RISC-V64.

    use v5.42;
    no warnings qw[portable];
    use Carp ();
    use Brocken::Jenny::MIR;
    use Brocken::Jenny::ThreadHeap;

    use constant RWLOCK_SIZE => 64;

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

    sub _opcode_callee ( $platform, $opcode ) {
        return 'AcquireSRWLockShared'   if $platform->is_windows && $opcode eq 'rwlock_read_lock';
        return 'ReleaseSRWLockShared'   if $platform->is_windows && $opcode eq 'rwlock_read_unlock';
        return 'AcquireSRWLockExclusive' if $platform->is_windows && $opcode eq 'rwlock_write_lock';
        return 'ReleaseSRWLockExclusive' if $platform->is_windows && $opcode eq 'rwlock_write_unlock';
        return 'pthread_rwlock_rdlock'  if $opcode eq 'rwlock_read_lock';
        return 'pthread_rwlock_unlock'  if $opcode eq 'rwlock_read_unlock';
        return 'pthread_rwlock_wrlock'  if $opcode eq 'rwlock_write_lock';
        return 'pthread_rwlock_unlock'  if $opcode eq 'rwlock_write_unlock';
        return undef;
    }

    sub emit ( $mbb, $platform, $inst, $ops ) {
        my $opcode = $inst->opcode;
        my $tag    = $opcode;
        my $ptr    = Brocken::Lindsay::IR::Type::ptr();

        if ( $opcode eq 'rwlock_create' ) {
            my $dst = _vreg( $inst->name, $ptr );
            Brocken::Jenny::ThreadHeap::alloc_shared( $mbb, $platform, $dst, RWLOCK_SIZE(), $tag );
            Brocken::Jenny::ThreadHeap::zero( $mbb, $dst, RWLOCK_SIZE(), "$tag.rwlock" );
            _emit_registered_call( $mbb, $platform, 'pthread_rwlock_init', [ $dst, _imm(0) ], $tag )
                unless $platform->is_windows;
            return 1;
        }

        my $handle = $ops->[0];
        my $callee = _opcode_callee( $platform, $opcode );
        Carp::croak("Unsupported rwlock opcode '$opcode'") unless defined $callee;
        return _emit_registered_call( $mbb, $platform, $callee, [$handle], $tag );
    }

};

1;
