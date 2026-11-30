package Brocken::Jenny::Barrier v0.0.1 {

    # Native lowering for process-owned barriers. Windows and POSIX use their direct barrier APIs. Darwin never shipped
    # pthread_barrier_*, so macOS gets a process-owned mutex/condvar rendezvous with generation counters instead; source
    # and IR semantics are identical and no unavailable symbol reaches Mach-O. Storage comes from the process shared
    # arena via bump_alloc and is zeroed by create, and every synchronization handle stays client-owned. No new runtime
    # helper is exported, so the ABI marker stays at
    # abi_v1 and the same MIR shape works for x86-64 and AArch64.
    use v5.42;
    no warnings qw[portable];
    use Carp ();
    use Brocken::Jenny::MIR;
    use Brocken::Jenny::ThreadHeap;
    use constant BARRIER_SIZE       => 128;
    use constant MACOS_BARRIER_SIZE => 256;

    # macOS layout: pthread_mutex_t and pthread_cond_t are both 64 bytes, followed by three 64-bit counters. The
    # trailing padding keeps the block comfortably aligned for either primitive without hard-coding a private struct.
    use constant MUTEX_OFFSET        => 0;
    use constant COND_OFFSET         => 64;
    use constant GENERATION_OFFSET   => 128;
    use constant ARRIVED_OFFSET      => 136;
    use constant PARTICIPANTS_OFFSET => 144;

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

    sub _barrier_names ($platform) {
        return ( 'InitializeSynchronizationBarrier', 'EnterSynchronizationBarrier' ) if $platform->is_windows;
        return ( 'pthread_barrier_init',             'pthread_barrier_wait' );
    }

    sub _set_eq_opcode ($platform) {
        return 'cset_eq' if $platform->is_arm64;
        return 'sete'    if $platform->is_x64;
        Carp::croak('The macOS barrier fallback requires an x86-64 or AArch64 backend');
    }

    sub _field_address ( $mbb, $base, $offset, $tag ) {
        my $ptr  = Brocken::Lindsay::IR::Type::ptr();
        my $addr = _vreg( $tag, $ptr );
        $mbb->add_instruction( _mi( 'mov', [ $addr, $base ],         "$tag: copy base" ) );
        $mbb->add_instruction( _mi( 'add', [ $addr, _imm($offset) ], "$tag: +$offset" ) );
        return $addr;
    }

    sub _store_i64 ( $mbb, $slot, $value, $comment ) {
        my $opcode = $value->kind eq 'imm' ? 'store_imm' : 'store';
        $mbb->add_instruction( _mi( $opcode, [ $slot, $value ], $comment ) );
        return 1;
    }

    sub _emit_emulated_create ( $mbb, $platform, $dst, $count, $tag ) {
        my $mutex = _field_address( $mbb, $dst, MUTEX_OFFSET(), "$tag.barrier mutex" );
        my $cond  = _field_address( $mbb, $dst, COND_OFFSET(),  "$tag.barrier condvar" );
        my $i64   = Brocken::Lindsay::IR::Type::i64();
        _emit_registered_call( $mbb, $platform, 'pthread_mutex_init', [ $mutex, _imm(0) ], $tag );
        _emit_registered_call( $mbb, $platform, 'pthread_cond_init',  [ $cond,  _imm(0) ], $tag );
        _store_i64( $mbb, _mem( $dst, PARTICIPANTS_OFFSET(), $i64 ), $count, "$tag.barrier participants" );
        return 1;
    }

    sub _emit_emulated_wait ( $mbb, $platform, $inst, $barrier, $tag ) {
        my $id           = $inst->name // 'barrier_wait';
        my $unique       = "$tag.$id";
        my $i64          = Brocken::Lindsay::IR::Type::i64();
        my $ptr          = Brocken::Lindsay::IR::Type::ptr();
        my $set_eq       = _set_eq_opcode($platform);
        my $mutex        = _field_address( $mbb, $barrier, MUTEX_OFFSET(), "$unique.mutex" );
        my $cond         = _field_address( $mbb, $barrier, COND_OFFSET(),  "$unique.condvar" );
        my $observed     = _vreg( "$unique.observed",     $i64 );
        my $arrived      = _vreg( "$unique.arrived",      $i64 );
        my $participants = _vreg( "$unique.participants", $i64 );
        my $current      = _vreg( "$unique.current",      $i64 );
        my $generation   = _vreg( "$unique.generation",   $i64 );
        my $is_last      = _vreg( "$unique.is_last",      $i64 );
        my $same_gen     = _vreg( "$unique.same_gen",     $i64 );
        my $loop_lbl     = _lbl("$unique.loop");
        my $sleep_lbl    = _lbl("$unique.sleep");
        my $last_lbl     = _lbl("$unique.release");
        _emit_registered_call( $mbb, $platform, 'pthread_mutex_lock', [$mutex], $tag );
        $mbb->add_instruction( _mi( 'load',  [ $observed, _mem( $barrier, GENERATION_OFFSET(), $i64 ) ], "$tag wait: observed generation" ) );
        $mbb->add_instruction( _mi( 'load',  [ $arrived,  _mem( $barrier, ARRIVED_OFFSET(), $i64 ) ],    "$tag wait: load arrivals" ) );
        $mbb->add_instruction( _mi( 'add',   [ $arrived,  _imm(1) ],                                     "$tag wait: increment arrivals" ) );
        $mbb->add_instruction( _mi( 'store', [ _mem( $barrier, ARRIVED_OFFSET(), $i64 ), $arrived ], "$tag wait: store arrivals" ) );
        $mbb->add_instruction( _mi( 'load',  [ $participants, _mem( $barrier, PARTICIPANTS_OFFSET(), $i64 ) ], "$tag wait: load participants" ) );
        $mbb->add_instruction( _mi( 'cmp',   [ $arrived,      $participants ],                                 "$tag wait: compare arrivals" ) );
        $mbb->add_instruction( _mi( $set_eq, [$is_last],                                                "$tag wait: last arrival" ) );
        $mbb->add_instruction( _mi( 'bne',   [ $is_last, $last_lbl ],                                   "$tag wait: branch if last" ) );
        $mbb->add_instruction( _mi( 'label', [$loop_lbl],                                               "$tag wait: loop" ) );
        $mbb->add_instruction( _mi( 'load',  [ $current, _mem( $barrier, GENERATION_OFFSET(), $i64 ) ], "$tag wait: current generation" ) );
        $mbb->add_instruction( _mi( 'cmp',   [ $current, $observed ],                                   "$tag wait: compare generations" ) );
        $mbb->add_instruction( _mi( $set_eq, [$same_gen],                                               "$tag wait: generation still current" ) );
        $mbb->add_instruction( _mi( 'bne',   [ $same_gen, $sleep_lbl ],                                 "$tag wait: branch if still waiting" ) );
        $mbb->add_instruction( _mi( 'jmp',   [$last_lbl],                                               "$tag wait: generation advanced" ) );
        $mbb->add_instruction( _mi( 'label', [$sleep_lbl],                                              "$tag wait: sleep" ) );
        _emit_registered_call( $mbb, $platform, 'pthread_cond_wait', [ $cond, $mutex ], $tag );
        $mbb->add_instruction( _mi( 'jmp',       [$loop_lbl],                                                  "$tag wait: recheck generation" ) );
        $mbb->add_instruction( _mi( 'label',     [$last_lbl],                                                  "$tag wait: release" ) );
        $mbb->add_instruction( _mi( 'load',      [ $generation, _mem( $barrier, GENERATION_OFFSET(), $i64 ) ], "$tag wait: load generation" ) );
        $mbb->add_instruction( _mi( 'add',       [ $generation, _imm(1) ],                                     "$tag wait: advance generation" ) );
        $mbb->add_instruction( _mi( 'store',     [ _mem( $barrier, GENERATION_OFFSET(), $i64 ), $generation ], "$tag wait: store generation" ) );
        $mbb->add_instruction( _mi( 'store_imm', [ _mem( $barrier, ARRIVED_OFFSET(), $i64 ), _imm(0) ],        "$tag wait: reset arrivals" ) );
        _emit_registered_call( $mbb, $platform, 'pthread_cond_broadcast', [$cond],  $tag );
        _emit_registered_call( $mbb, $platform, 'pthread_mutex_unlock',   [$mutex], $tag );
        return 1;
    }

    sub emit ( $mbb, $platform, $inst, $ops ) {
        my $opcode = $inst->opcode;
        my $tag    = $opcode;
        my $ptr    = Brocken::Lindsay::IR::Type::ptr();
        my $i64    = Brocken::Lindsay::IR::Type::i64();
        my ( $init, $wait ) = _barrier_names($platform);
        if ( $opcode eq 'barrier_create' ) {
            my $count = $ops->[0];
            my $dst   = _vreg( $inst->name, $ptr );
            if ( $platform->is_macos ) {
                Brocken::Jenny::ThreadHeap::alloc_shared( $mbb, $platform, $dst, MACOS_BARRIER_SIZE(), $tag );
                Brocken::Jenny::ThreadHeap::zero( $mbb, $dst, MACOS_BARRIER_SIZE(), "$tag.barrier" );
                return _emit_emulated_create( $mbb, $platform, $dst, $count, $tag );
            }
            Brocken::Jenny::ThreadHeap::alloc_shared( $mbb, $platform, $dst, BARRIER_SIZE(), $tag );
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
            return _emit_emulated_wait( $mbb, $platform, $inst, $barrier, $tag ) if $platform->is_macos;

            # Windows' EnterSynchronizationBarrier also takes a flags word; leaving it unset would pass whatever happens
            # to be in rdx (often a worker argument) and Windows would raise STATUS_INVALID_PARAMETER on reserved bits.
            my $args = $platform->is_windows ? [ $barrier, _imm(0) ] : [$barrier];
            return _emit_registered_call( $mbb, $platform, $wait, $args, $tag );
        }
        Carp::croak("Unsupported barrier opcode '$opcode'");
    }
};
1;
