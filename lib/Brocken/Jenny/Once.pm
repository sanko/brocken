package Brocken::Jenny::Once v0.0.1 {

    # Native lowering for typed once objects. A once object is a shared-arena mutex, condition variable, and i64 state
    # word allocated with bump_alloc. Initialization is claimed under the mutex; concurrent callers wait on the condition
    # variable until the owner
    # publishes completion or failure. No native once API is used, so macOS needs no unavailable primitive, and no
    # runtime helper is exported: the ABI marker stays at abi_v1 and the same MIR shape works on every native backend.
    use v5.42;
    no warnings qw[portable];
    use Carp ();
    use Brocken::Jenny::MIR;
    use Brocken::Jenny::ThreadHeap;
    use constant ONCE_SIZE    => 144;
    use constant MUTEX_OFFSET => 0;
    use constant COND_OFFSET  => 64;
    use constant STATE_OFFSET => 128;

    sub _mi ( $opcode, $operands, $comment ) {
        return Brocken::Jenny::MIR::MachineInstruction->new( opcode => $opcode, operands => $operands, comment => $comment );
    }

    sub _imm ($value) {
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $value, type => Brocken::Lindsay::IR::Type::i64() );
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
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => $name, disp => $disp }, type => $type );
    }

    # MIR ABI calls move their arguments into physical registers before `call_func`; the comment carries the callee name
    # so compiled MIR snapshots can pin the platform primitive without depending on register allocation.
    sub _emit_registered_call ( $mbb, $platform, $name, $args, $tag ) {
        my $kinds     = [ map {'int'} @$args ];
        my @locations = $platform->abi->argument_locations($kinds)->@*;
        for my $i ( 0 .. $#$args ) {
            $mbb->add_instruction( _mi( 'mov', [ _phys( $locations[$i] ), $args->[$i] ], "$tag $name arg$i" ) );
        }
        $mbb->add_instruction( _mi( 'call_func', [ _func($name) ], "$tag $name" ) );
        return 1;
    }

    sub _lock_names ($platform) {
        return ( 'AcquireSRWLockExclusive', 'ReleaseSRWLockExclusive' ) if $platform->is_windows;
        return ( 'pthread_mutex_lock',      'pthread_mutex_unlock' );
    }

    sub _cond_names ($platform) {
        return ( 'InitializeConditionVariable', 'SleepConditionVariableSRW', 'WakeAllConditionVariable' ) if $platform->is_windows;
        return ( 'pthread_cond_init',           'pthread_cond_wait',         'pthread_cond_broadcast' );
    }

    sub _field_address ( $mbb, $base, $offset, $tag ) {
        my $ptr  = Brocken::Lindsay::IR::Type::ptr();
        my $addr = _vreg( $tag, $ptr );
        $mbb->add_instruction( _mi( 'mov', [ $addr, $base ],         "$tag: copy base" ) );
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

    sub _broadcast ( $mbb, $platform, $cond, $tag ) {
        my ( undef, undef, $broadcast ) = _cond_names($platform);
        return _emit_registered_call( $mbb, $platform, $broadcast, [$cond], $tag );
    }

    sub _emit_create ( $mbb, $platform, $dst, $tag ) {
        my $i64    = Brocken::Lindsay::IR::Type::i64();
        my $mutex  = _field_address( $mbb, $dst, MUTEX_OFFSET(), "$tag.once mutex" );
        my $cond   = _field_address( $mbb, $dst, COND_OFFSET(),  "$tag.once condvar" );
        my ($init) = _cond_names($platform);
        if ( $platform->is_windows ) {
            _emit_registered_call( $mbb, $platform, $init, [$cond], $tag );
        }
        else {
            _emit_registered_call( $mbb, $platform, 'pthread_mutex_init', [ $mutex, _imm(0) ], $tag );
            _emit_registered_call( $mbb, $platform, $init,                [ $cond,  _imm(0) ], $tag );
        }
        $mbb->add_instruction( _mi( 'store_imm', [ _mem( $dst, STATE_OFFSET(), $i64 ), _imm(0) ], "$tag.once state" ) );
        return 1;
    }

    sub _emit_enter ( $mbb, $platform, $inst, $once, $tag ) {
        my $i64       = Brocken::Lindsay::IR::Type::i64();
        my $unique    = "$tag." . ( $inst->name // 'once_enter' );
        my $mutex     = _field_address( $mbb, $once, MUTEX_OFFSET(), "$unique.mutex" );
        my $cond      = _field_address( $mbb, $once, COND_OFFSET(),  "$unique.condvar" );
        my $state     = _vreg( "$unique.state",    $i64 );
        my $finished  = _vreg( "$unique.finished", $i64 );
        my $active    = _vreg( "$unique.active",   $i64 );
        my $result    = _vreg( $inst->name,        $i64 );
        my $loop_lbl  = _lbl("$unique.loop");
        my $wait_lbl  = _lbl("$unique.wait");
        my $claim_lbl = _lbl("$unique.claim");
        my $done_lbl  = _lbl("$unique.done");
        my $end_lbl   = _lbl("$unique.end");
        _lock( $mbb, $platform, $mutex, $tag );
        $mbb->add_instruction( _mi( 'label', [$loop_lbl], "$tag once: loop" ) );
        $mbb->add_instruction( _mi( 'load',  [ $state,    _mem( $once, STATE_OFFSET(), $i64 ) ], "$tag once: load state" ) );
        $mbb->add_instruction( _mi( 'mov',   [ $finished, $state ],                              "$tag once: copy state for finished test" ) );
        $mbb->add_instruction( _mi( 'sub',   [ $finished, _imm(2) ],                             "$tag once: test finished" ) );
        $mbb->add_instruction( _mi( 'beq',   [ $finished, $done_lbl ],                           "$tag once: already finished" ) );
        $mbb->add_instruction( _mi( 'mov',   [ $active,   $state ],                              "$tag once: copy state for active test" ) );
        $mbb->add_instruction( _mi( 'sub',   [ $active,   _imm(1) ],                             "$tag once: test active" ) );
        $mbb->add_instruction( _mi( 'bne',   [ $active,   $claim_lbl ],                          "$tag once: claim initialization" ) );
        $mbb->add_instruction( _mi( 'label', [$wait_lbl], "$tag once: wait" ) );
        _wait( $mbb, $platform, $cond, $mutex, "$tag once wait" );
        $mbb->add_instruction( _mi( 'jmp',       [$loop_lbl],                                      "$tag once: recheck state" ) );
        $mbb->add_instruction( _mi( 'label',     [$claim_lbl],                                     "$tag once: claim" ) );
        $mbb->add_instruction( _mi( 'store_imm', [ _mem( $once, STATE_OFFSET(), $i64 ), _imm(1) ], "$tag once: claim state" ) );
        _unlock( $mbb, $platform, $mutex, "$tag once claim unlock" );
        $mbb->add_instruction( _mi( 'mov',   [ $result, _imm(1) ], "$tag once: return claim" ) );
        $mbb->add_instruction( _mi( 'jmp',   [$end_lbl],           "$tag once: claimed exit" ) );
        $mbb->add_instruction( _mi( 'label', [$done_lbl],          "$tag once: done" ) );
        _unlock( $mbb, $platform, $mutex, "$tag once done unlock" );
        $mbb->add_instruction( _mi( 'mov',   [ $result, _imm(0) ], "$tag once: return skip" ) );
        $mbb->add_instruction( _mi( 'label', [$end_lbl],           "$tag once: end" ) );
        return 1;
    }

    sub _emit_finish ( $mbb, $platform, $inst, $once, $status, $tag ) {
        my $i64         = Brocken::Lindsay::IR::Type::i64();
        my $unique      = "$tag." . ( $inst->name // 'once_finish' );
        my $mutex       = _field_address( $mbb, $once, MUTEX_OFFSET() + 0, "$unique.mutex" );
        my $cond        = _field_address( $mbb, $once, COND_OFFSET() + 0,  "$unique.condvar" );
        my $zero        = _vreg( "$unique.zero", $i64 );
        my $done        = _vreg( "$unique.done", $i64 );
        my $skip_lbl    = _lbl("$unique.skip");
        my $success_lbl = _lbl("$unique.success");
        my $end_lbl     = _lbl("$unique.end");
        $mbb->add_instruction( _mi( 'mov', [ $zero, $status ],      "$tag once finish: copy status for no-op test" ) );
        $mbb->add_instruction( _mi( 'sub', [ $zero, _imm(0) ],      "$tag once finish: test no-op" ) );
        $mbb->add_instruction( _mi( 'beq', [ $zero, $skip_lbl ],    "$tag once finish: no-op" ) );
        $mbb->add_instruction( _mi( 'mov', [ $done, $status ],      "$tag once finish: copy status for success test" ) );
        $mbb->add_instruction( _mi( 'sub', [ $done, _imm(1) ],      "$tag once finish: test success" ) );
        $mbb->add_instruction( _mi( 'beq', [ $done, $success_lbl ], "$tag once finish: success" ) );
        _lock( $mbb, $platform, $mutex, "$tag once finish reset lock" );
        $mbb->add_instruction( _mi( 'store_imm', [ _mem( $once, STATE_OFFSET(), $i64 ), _imm(0) ], "$tag once finish: reset state" ) );
        _broadcast( $mbb, $platform, $cond, "$tag once finish reset" );
        _unlock( $mbb, $platform, $mutex, "$tag once finish reset unlock" );
        $mbb->add_instruction( _mi( 'jmp',   [$end_lbl],     "$tag once finish: reset exit" ) );
        $mbb->add_instruction( _mi( 'label', [$success_lbl], "$tag once finish success" ) );
        _lock( $mbb, $platform, $mutex, "$tag once finish publish lock" );
        $mbb->add_instruction( _mi( 'store_imm', [ _mem( $once, STATE_OFFSET(), $i64 ), _imm(2) ], "$tag once finish: publish state" ) );
        _broadcast( $mbb, $platform, $cond, "$tag once finish publish" );
        _unlock( $mbb, $platform, $mutex, "$tag once finish publish unlock" );
        $mbb->add_instruction( _mi( 'label', [$skip_lbl], "$tag once finish skip" ) );
        $mbb->add_instruction( _mi( 'label', [$end_lbl],  "$tag once finish end" ) );
        return 1;
    }

    sub emit ( $mbb, $platform, $inst, $ops ) {
        my $opcode = $inst->opcode;
        my $tag    = $opcode;
        my $ptr    = Brocken::Lindsay::IR::Type::ptr();
        if ( $opcode eq 'once_create' ) {
            my $dst = _vreg( $inst->name, $ptr );
            Brocken::Jenny::ThreadHeap::alloc_shared( $mbb, $platform, $dst, ONCE_SIZE(), $tag );
            Brocken::Jenny::ThreadHeap::zero( $mbb, $dst, ONCE_SIZE(), "$tag.once" );
            return _emit_create( $mbb, $platform, $dst, $tag );
        }
        my $once = $ops->[0];
        return _emit_enter( $mbb, $platform, $inst, $once, $tag )             if $opcode eq 'once_enter';
        return _emit_finish( $mbb, $platform, $inst, $once, $ops->[1], $tag ) if $opcode eq 'once_finish';
        Carp::croak("Unsupported once opcode '$opcode'");
    }
};
1;
