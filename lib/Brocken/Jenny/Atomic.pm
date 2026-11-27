package Brocken::Jenny::Atomic v0.0.1 {

    # Shared lowering for the shared-memory atomic scalar instructions. All three native backends use the same
    # process-owned mutex published in the shared state block, so the operation itself is an ordinary load/store/ALU
    # sequence inside the critical section. The memory order is carried by the IR and validated at the source boundary;
    # the lock gives sequentially consistent behavior, which is at least as strong as every accepted order. Keeping the
    # sequence here keeps x86-64, ARM64 and RISC-V64 from drifting apart in argument order or callee spelling.

    use v5.42;
    no warnings qw[portable];
    use Carp ();
    use Brocken::ICB;
    use Brocken::Jenny::MIR;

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

    sub _label ( $name ) {
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'label', value => $name );
    }

    sub _mem ( $base, $disp, $type ) {
        my $name = ref $base ? $base->value : $base;
        return Brocken::Jenny::MIR::MachineOperand->new(
            kind => 'mem', value => { base => $name, disp => $disp }, type => $type
        );
    }

    sub _func ($name) {
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => $name );
    }

    sub _phys ($name) {
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $name );
    }

    sub _mutex_names ($platform) {
        return ( 'AcquireSRWLockExclusive', 'ReleaseSRWLockExclusive' ) if $platform->is_windows;
        return ( 'pthread_mutex_lock', 'pthread_mutex_unlock' );
    }

    # The shared state block is published by thread_shared_state_init before any atomic runs. Its lock lives at the
    # fixed ICB tail offset, the same slot the runtime allocator and thread release path use.
    sub _emit_lock_arg ( $mbb, $state, $tag ) {
        my $ptr  = Brocken::Lindsay::IR::Type::ptr();
        my $lock = _vreg( "$tag.lock", $ptr );
        # MIR arithmetic is two-operand: dst += src. Copy the published state into the temporary first, then add the
        # fixed ICB tail offset. Emitting a three-operand `add` would leave the offset unused in the native backend.
        $mbb->add_instruction( _mi( 'mov', [ $lock, $state ], "$tag lock base" ) );
        $mbb->add_instruction(
            _mi( 'add', [ $lock, _imm( Brocken::ICB::SHARED_LOCK() ) ], "$tag lock address" )
        );
        return $lock;
    }

    sub _emit_mutex_call ( $mbb, $platform, $name, $arg, $tag ) {
        my @args = $platform->abi->argument_locations( ['int'] )->@*;
        $mbb->add_instruction( _mi( 'mov', [ _phys( $args[0] ), $arg ], "$tag $name arg" ) );
        $mbb->add_instruction( _mi( 'call_func', [ _func($name) ], "$tag $name" ) );
        return 1;
    }

    sub _materialize ( $mbb, $op, $tag, $suffix = 'imm' ) {
        return $op unless $op->kind eq 'imm';
        my $tmp = _vreg( "$tag.$suffix", Brocken::Lindsay::IR::Type::i64() );
        $mbb->add_instruction( _mi( 'mov', [ $tmp, $op ], "$tag materialize imm" ) );
        return $tmp;
    }

    sub emit ( $mbb, $platform, $inst, $ops ) {
        my $opcode = $inst->opcode;
        my $tag    = $inst->name // 'atomic';
        $tag =~ s/^%//;
        my $i64      = Brocken::Lindsay::IR::Type::i64();
        my $ptr      = Brocken::Lindsay::IR::Type::ptr();
        my $state    = $ops->[0];
        my $cell     = $ops->[1];
        my $value    = _materialize( $mbb, $ops->[2], $tag, 'value' )    if @$ops > 2;
        my $expected = _materialize( $mbb, $ops->[2], $tag, 'expected' ) if $opcode eq 'atomic_cmpxchg_i64';
        my $desired  = _materialize( $mbb, $ops->[3], $tag, 'desired' )  if $opcode eq 'atomic_cmpxchg_i64';
        my ( $lock_name, $unlock_name ) = _mutex_names($platform);

        my $lock = _emit_lock_arg( $mbb, $state, $tag );
        _emit_mutex_call( $mbb, $platform, $lock_name, $lock, "$tag enter" );

        if ( $opcode eq 'atomic_load_i64' ) {
            my $dst = _vreg( $inst->name, $i64 );
            $mbb->add_instruction( _mi( 'load', [ $dst, _mem( $cell, 0, $i64 ) ], "$tag load" ) );
        }
        elsif ( $opcode eq 'atomic_store_i64' ) {
            $mbb->add_instruction( _mi( 'store', [ _mem( $cell, 0, $i64 ), $value ], "$tag store" ) );
        }
        elsif ( $opcode eq 'atomic_exchange_i64' ) {
            my $dst = _vreg( $inst->name, $i64 );
            $mbb->add_instruction( _mi( 'load',  [ $dst, _mem( $cell, 0, $i64 ) ], "$tag exchange load" ) );
            $mbb->add_instruction( _mi( 'store', [ _mem( $cell, 0, $i64 ), $value ], "$tag exchange store" ) );
        }
        elsif ( $opcode eq 'atomic_cmpxchg_i64' ) {
            my $dst  = _vreg( $inst->name, $i64 );
            my $diff = _vreg( "$tag.cas.diff", $i64 );
            my $skip = _label("$tag.cas.skip");
            $mbb->add_instruction( _mi( 'load', [ $dst, _mem( $cell, 0, $i64 ) ], "$tag cmpxchg load" ) );
            $mbb->add_instruction( _mi( 'mov',  [ $diff, $dst ], "$tag cmpxchg compare base" ) );
            $mbb->add_instruction( _mi( 'sub',  [ $diff, $expected ], "$tag cmpxchg compare" ) );
            $mbb->add_instruction( _mi( 'bne',  [ $diff, $skip ], "$tag cmpxchg mismatch" ) );
            $mbb->add_instruction( _mi( 'store', [ _mem( $cell, 0, $i64 ), $desired ], "$tag cmpxchg store" ) );
            $mbb->add_instruction( _mi( 'label', [$skip], "$tag cmpxchg done" ) );
        }
        elsif ( $opcode eq 'atomic_fetch_add_i64' ) {
            my $dst = _vreg( $inst->name, $i64 );
            my $sum = _vreg( "$tag.add.sum", $i64 );
            $mbb->add_instruction( _mi( 'load',  [ $dst, _mem( $cell, 0, $i64 ) ], "$tag fetch_add load" ) );
            $mbb->add_instruction( _mi( 'mov',   [ $sum, $dst ], "$tag fetch_add add base" ) );
            $mbb->add_instruction( _mi( 'add',   [ $sum, $value ], "$tag fetch_add add" ) );
            $mbb->add_instruction( _mi( 'store', [ _mem( $cell, 0, $i64 ), $sum ], "$tag fetch_add store" ) );
        }
        elsif ( $opcode ne 'atomic_fence' ) {
            Carp::croak("Unsupported atomic opcode '$opcode'");
        }

        _emit_mutex_call( $mbb, $platform, $unlock_name, $lock, "$tag leave" );
        return 1;
    }

};

1;
