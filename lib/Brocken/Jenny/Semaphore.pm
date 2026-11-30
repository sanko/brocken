package Brocken::Jenny::Semaphore v0.0.1 {

    # Native lowering for typed semaphore handles. Storage is a shared-arena mutex, condition variable, and i64 permit
    # count allocated with bump_alloc. The count is guarded by the mutex and waiters sleep on the condition variable, so
    # the same MIR works on
    # POSIX and Windows without POSIX semaphore APIs or new PE imports. No runtime helper is exported, so the ABI marker
    # stays at abi_v1 and the same shape works for x86-64, ARM64, and RISC-V64.

    use v5.42;
    no warnings qw[portable];
    use Carp ();
    use Brocken::Jenny::MIR;
    use Brocken::Jenny::ThreadHeap;

    use constant SEMAPHORE_SIZE => 144;
    use constant MUTEX_OFFSET   => 0;
    use constant COND_OFFSET    => 64;
    use constant COUNT_OFFSET   => 128;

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

    sub _lbl ($name) {
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'label', value => $name );
    }

    sub _mem ( $base, $disp, $type ) {
        my $name = ref $base ? $base->value : $base;
        return Brocken::Jenny::MIR::MachineOperand->new(
            kind  => 'mem', value => { base => $name, disp => $disp }, type => $type
        );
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

    sub _lock_names ($platform) {
        return ( 'AcquireSRWLockExclusive', 'ReleaseSRWLockExclusive' ) if $platform->is_windows;
        return ( 'pthread_mutex_lock', 'pthread_mutex_unlock' );
    }

    sub _cond_names ($platform) {
        return ( 'InitializeConditionVariable', 'SleepConditionVariableSRW', 'WakeConditionVariable' )
            if $platform->is_windows;
        return ( 'pthread_cond_init', 'pthread_cond_wait', 'pthread_cond_signal' );
    }

    sub _field_address ( $mbb, $base, $offset, $tag ) {
        my $ptr  = Brocken::Lindsay::IR::Type::ptr();
        my $addr = _vreg( $tag, $ptr );
        $mbb->add_instruction( _mi( 'mov', [ $addr, $base ], "$tag: copy base" ) );
        $mbb->add_instruction( _mi( 'add', [ $addr, _imm($offset) ], "$tag: +$offset" ) );
        return $addr;
    }

    sub _lock ( $mbb, $platform, $mutex, $tag ) {
        my ($lock) = _lock_names($platform);
        return _emit_registered_call( $mbb, $platform, $lock, [$mutex], $tag );
    }

    sub _unlock ( $mbb, $platform, $mutex, $tag ) {
        my ( undef, $unlock ) = _lock_names($platform);
        return _emit_registered_call( $mbb, $platform, $unlock, [$mutex], $tag );
    }

    sub _wait ( $mbb, $platform, $cond, $mutex, $tag ) {
        my ( undef, $wait ) = _cond_names($platform);
        my $args = $platform->is_windows ? [ $cond, $mutex, _imm(0xFFFFFFFF), _imm(0) ] : [ $cond, $mutex ];
        return _emit_registered_call( $mbb, $platform, $wait, $args, $tag );
    }

    sub _signal ( $mbb, $platform, $cond, $tag ) {
        my ( undef, undef, $signal ) = _cond_names($platform);
        return _emit_registered_call( $mbb, $platform, $signal, [$cond], $tag );
    }

    sub _store ( $mbb, $slot, $value, $comment ) {
        my $opcode = $value->kind eq 'imm' ? 'store_imm' : 'store';
        $mbb->add_instruction( _mi( $opcode, [ $slot, $value ], $comment ) );
        return 1;
    }

    sub _emit_create ( $mbb, $platform, $dst, $count, $tag ) {
        my $i64   = Brocken::Lindsay::IR::Type::i64();
        my $mutex = _field_address( $mbb, $dst, MUTEX_OFFSET(), "$tag.semaphore mutex" );
        my $cond  = _field_address( $mbb, $dst, COND_OFFSET(),  "$tag.semaphore condvar" );
        my ( $init ) = _cond_names($platform);

        if ( $platform->is_windows ) {
            _emit_registered_call( $mbb, $platform, $init, [$cond], $tag );
        }
        else {
            _emit_registered_call( $mbb, $platform, 'pthread_mutex_init', [ $mutex, _imm(0) ], $tag );
            _emit_registered_call( $mbb, $platform, $init, [ $cond, _imm(0) ], $tag );
        }
        _store( $mbb, _mem( $dst, COUNT_OFFSET(), $i64 ), $count, "$tag.semaphore count" );
        return 1;
    }

    sub _emit_wait ( $mbb, $platform, $inst, $sem, $tag ) {
        my $i64    = Brocken::Lindsay::IR::Type::i64();
        my $unique = "$tag." . ( $inst->name // 'semaphore_wait' );
        my $mutex  = _field_address( $mbb, $sem, MUTEX_OFFSET(), "$unique.mutex" );
        my $cond   = _field_address( $mbb, $sem, COND_OFFSET(),  "$unique.condvar" );
        my $count  = _vreg( "$unique.count", $i64 );
        my $next   = _vreg( "$unique.next",  $i64 );
        my $loop_lbl = _lbl("$unique.loop");
        my $end_lbl  = _lbl("$unique.end");

        _lock( $mbb, $platform, $mutex, $tag );
        $mbb->add_instruction( _mi( 'label', [$loop_lbl], "$tag semaphore: loop" ) );
        $mbb->add_instruction(
            _mi( 'load', [ $count, _mem( $sem, COUNT_OFFSET(), $i64 ) ], "$tag semaphore: load count" )
        );
        $mbb->add_instruction( _mi( 'beq', [ $count, _lbl("$unique.sleep") ], "$tag semaphore: wait for permit" ) );
        $mbb->add_instruction( _mi( 'mov', [ $next, $count ], "$tag semaphore: copy count for consume" ) );
        $mbb->add_instruction( _mi( 'sub', [ $next, _imm(1) ], "$tag semaphore: consume permit" ) );
        $mbb->add_instruction(
            _mi( 'store', [ _mem( $sem, COUNT_OFFSET(), $i64 ), $next ], "$tag semaphore: store count" )
        );
        _unlock( $mbb, $platform, $mutex, "$tag semaphore acquire unlock" );
        $mbb->add_instruction( _mi( 'jmp', [$end_lbl], "$tag semaphore: acquired exit" ) );

        $mbb->add_instruction( _mi( 'label', [_lbl("$unique.sleep")], "$tag semaphore: sleep" ) );
        _wait( $mbb, $platform, $cond, $mutex, "$tag semaphore wait" );
        $mbb->add_instruction( _mi( 'jmp', [$loop_lbl], "$tag semaphore: recheck count" ) );
        $mbb->add_instruction( _mi( 'label', [$end_lbl], "$tag semaphore: end" ) );
        return 1;
    }

    sub _emit_post ( $mbb, $platform, $inst, $sem, $tag ) {
        my $i64   = Brocken::Lindsay::IR::Type::i64();
        my $unique = "$tag." . ( $inst->name // 'semaphore_post' );
        my $mutex = _field_address( $mbb, $sem, MUTEX_OFFSET(), "$unique.mutex" );
        my $cond  = _field_address( $mbb, $sem, COND_OFFSET(),  "$unique.condvar" );
        my $count = _vreg( "$unique.count", $i64 );
        my $next  = _vreg( "$unique.next",  $i64 );

        _lock( $mbb, $platform, $mutex, $tag );
        $mbb->add_instruction(
            _mi( 'load', [ $count, _mem( $sem, COUNT_OFFSET(), $i64 ) ], "$tag semaphore post: load count" )
        );
        $mbb->add_instruction( _mi( 'mov', [ $next, $count ], "$tag semaphore post: copy count" ) );
        $mbb->add_instruction( _mi( 'add', [ $next, _imm(1) ], "$tag semaphore post: add permit" ) );
        $mbb->add_instruction(
            _mi( 'store', [ _mem( $sem, COUNT_OFFSET(), $i64 ), $next ], "$tag semaphore post: store count" )
        );
        _signal( $mbb, $platform, $cond, "$tag semaphore post" );
        _unlock( $mbb, $platform, $mutex, "$tag semaphore post unlock" );
        return 1;
    }

    sub emit ( $mbb, $platform, $inst, $ops ) {
        my $opcode = $inst->opcode;
        my $tag    = $opcode;
        my $ptr    = Brocken::Lindsay::IR::Type::ptr();

        if ( $opcode eq 'semaphore_create' ) {
            my $dst   = _vreg( $inst->name, $ptr );
            my $count = $ops->[0];
            Brocken::Jenny::ThreadHeap::alloc_shared( $mbb, $platform, $dst, SEMAPHORE_SIZE(), $tag );
            Brocken::Jenny::ThreadHeap::zero( $mbb, $dst, SEMAPHORE_SIZE(), "$tag.semaphore" );
            return _emit_create( $mbb, $platform, $dst, $count, $tag );
        }

        my $sem = $ops->[0];
        return _emit_wait( $mbb, $platform, $inst, $sem, $tag ) if $opcode eq 'semaphore_wait';
        return _emit_post( $mbb, $platform, $inst, $sem, $tag ) if $opcode eq 'semaphore_post';
        Carp::croak("Unsupported semaphore opcode '$opcode'");
    }

};

1;
