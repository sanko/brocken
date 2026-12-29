package Brocken::Jenny::ThreadHeap v0.0.1 {

    # Process-owned storage for shared-memory threads.
    #
    # Unlike isolates, a shared thread never gets a private mapped arena: its ICB view points SHARED_HEAP at the one
    # process-owned state block, so allocator and reference-count metadata are shared. The view, worker stack, FCB,
    # argument block, and handle record are malloc'd so a detached worker can never outlive storage owned by the
    # parent frame. Join, detach, and the synthesized worker converge on thread_record_release so exactly one caller
    # frees the record after both the OS handle and the worker body are finished with it.
    #
    # Native fiber stacks are the exception: shared-thread workers keep the malloc'd stack, but `fiber_create` uses
    # alloc_stack, which maps the stack as MAP_STACK on OpenBSD (see that helper for why).
    #
    # Long-lived synchronization handles have a different lifetime. Condvar, rwlock, barrier, once, and semaphore
    # creates allocate their zeroed platform blocks from the shared arena through bump_alloc, so every worker sees the
    # same storage without a new runtime helper or export. Mutex handles remain on the existing malloc path.
    use v5.42;
    no warnings qw[portable];
    use Brocken::ICB;
    use Brocken::Jenny::MIR;
    use constant STACK_SIZE       => 64 * 1024;
    use constant RECORD_SIZE      => 80;
    use constant RESULT_OFFSET    => 56;
    use constant EXCEPTION_OFFSET => 64;

    # The release op is separate from the published state: 4 is a join that has already read the raw result word and
    # taken ownership of the exception box, so the helper frees the record without releasing that box again.
    use constant RELEASE_JOIN_CONSUMED => 4;

    sub _mi ( $opcode, $operands, $comment ) {
        return Brocken::Jenny::MIR::MachineInstruction->new( opcode => $opcode, operands => $operands, comment => $comment );
    }

    sub _imm ($value) {
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'imm', value => $value, type => Brocken::Lindsay::IR::Type::i64() );
    }

    sub _vreg ( $name, $type ) {
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'virt_reg', value => $name, type => $type );
    }

    sub _mem ( $base, $disp, $type ) {
        my $name = ref $base ? $base->value : $base;
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'mem', value => { base => $name, disp => $disp }, type => $type );
    }

    sub _func ($name) {
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'func', value => $name );
    }

    sub _phys ($name) {
        return Brocken::Jenny::MIR::MachineOperand->new( kind => 'phys_reg', value => $name );
    }

    sub alloc ( $mbb, $platform, $dst, $size, $comment ) {
        my $i64  = Brocken::Lindsay::IR::Type::i64();
        my @args = $platform->abi->argument_locations( ['int'] )->@*;
        $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[0] ), _imm($size) ],                 "$comment: malloc size" ) );
        $mbb->add_instruction( _mi( 'call_func', [ _func('malloc') ],                                "$comment: malloc" ) );
        $mbb->add_instruction( _mi( 'mov',       [ $dst, _phys( $platform->abi->return_register ) ], $comment ) );
        return $dst;
    }

    # A fiber stack has to be a real stack mapping on OpenBSD. The kernel's page-fault path calls
    # uvm_map_inentry_sp() with the current stack pointer and kills the process with SIGSEGV/SEGV_ACCERR (reporting
    # the PC as si_addr) whenever that pointer falls in a mapping without UVM_ET_STACK. A malloc'd fiber stack is
    # such a mapping, so the fiber dies on its first page fault -- including faults caused by heap or libc access,
    # not only by touching its own stack. mmap with MAP_STACK marks the entry, and is also what the destructor
    # expects: it releases OpenBSD blocks with munmap (see the hidden fiber record class in Katsuro::Lowerer).
    # Everywhere else a plain malloc keeps the existing behavior.
    use constant OPENBSD_MAP_STACK_FLAGS => 0x5002;    # MAP_ANON 0x1000 | MAP_PRIVATE 0x2 | MAP_STACK 0x4000
    sub alloc_stack ( $mbb, $platform, $dst, $size, $comment ) {
        return alloc( $mbb, $platform, $dst, $size, $comment ) unless $platform->is_openbsd;

        # mmap(NULL, size, PROT_READ|PROT_WRITE, flags, -1, 0)
        my @args = $platform->abi->argument_locations( [ ('int') x 6 ] )->@*;
        my @vals = ( _imm(0), _imm($size), _imm(3), _imm( OPENBSD_MAP_STACK_FLAGS() ), _imm(-1), _imm(0) );
        $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[$_] ), $vals[$_] ], "$comment: mmap arg$_" ) ) for 0 .. 5;
        $mbb->add_instruction( _mi( 'call_func', [ _func('mmap') ],                 "$comment: mmap(MAP_STACK)" ) );
        $mbb->add_instruction( _mi( 'mov',       [ $dst, _phys( $platform->abi->return_register ) ], $comment ) );
        return $dst;
    }

    # Allocate process-lifetime synchronization storage from the caller's shared arena. The hidden ICB arrives as
    # %__heap_base, exactly as it does for channel calls that allocate in the receiver's heap; bump_alloc takes the
    # process lock internally when a SHARED_HEAP state block is published and aliases the main ICB otherwise.
    sub alloc_shared ( $mbb, $platform, $dst, $size, $comment ) {
        my $ptr  = Brocken::Lindsay::IR::Type::ptr();
        my @args = $platform->abi->argument_locations( [ 'int', 'int' ] )->@*;
        $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[0] ), _vreg( '%__heap_base', $ptr ) ], "$comment: bump_alloc arg0 heap_base" ) );
        $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[1] ), _imm($size) ],                   "$comment: bump_alloc arg1 size" ) );
        $mbb->add_instruction( _mi( 'call_func', [ _func('Brocken::Runtime::bump_alloc') ],            "$comment: bump_alloc" ) );
        $mbb->add_instruction( _mi( 'mov',       [ $dst, _phys( $platform->abi->return_register ) ],   "$comment: shared arena" ) );
        return $dst;
    }

    sub free ( $mbb, $platform, $ptr, $comment ) {
        my @args = $platform->abi->argument_locations( ['int'] )->@*;
        $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[0] ), $ptr ], "$comment: free arg" ) );
        $mbb->add_instruction( _mi( 'call_func', [ _func('free') ],           "$comment: free" ) );
        return 1;
    }

    sub zero ( $mbb, $ptr, $size, $tag ) {
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        for ( my $off = 0; $off < $size; $off += 8 ) {
            $mbb->add_instruction( _mi( 'store_imm', [ _mem( $ptr, $off, $i64 ), _imm(0) ], "$tag.zero[$off]" ) );
        }
        return 1;
    }

    # Allocate a private ICB view and publish the shared state pointer the runtime allocator resolves through. Only the
    # control words the worker owns are seeded here; fuel, limits, capabilities, and stack limit are installed by the
    # backend beside the FCB setup.
    sub emit_view ( $mbb, $platform, $view, $shared, $tag ) {
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        alloc( $mbb, $platform, $view, Brocken::ICB::SIZE(), "$tag view" );
        zero( $mbb, $view, Brocken::ICB::SIZE(), "$tag.view" );
        $mbb->add_instruction( _mi( 'store', [ _mem( $view, Brocken::ICB::SHARED_HEAP(), $ptr ), $shared ], "$tag.view SHARED_HEAP" ) );
        return $view;
    }

    # Record layout: +0 OS thread handle, +8 ICB view, +16 shared state, +24 stack, +32 FCB, +40 argument block,
    # +48 release state, +56 raw result word, +64 boxed exception. Join/detach load the handle before calling
    # thread_record_release; that helper is the only place that frees the record and its process-owned fields.
    sub emit_record ( $mbb, $platform, $record, $view, $shared, $stack, $fcb, $arg, $tag ) {
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        alloc( $mbb, $platform, $record, RECORD_SIZE(), "$tag record" );
        zero( $mbb, $record, RECORD_SIZE(), "$tag.record" );
        for my $pair ( [ 8, $view ], [ 16, $shared ], [ 24, $stack ], [ 32, $fcb ], [ 40, $arg ] ) {
            $mbb->add_instruction( _mi( 'store', [ _mem( $record, $pair->[0], $ptr ), $pair->[1] ], "$tag.record +$pair->[0]" ) );
        }
        return $record;
    }

    sub emit_release ( $mbb, $platform, $record, $op, $tag ) {
        my @args = $platform->abi->argument_locations( [ 'int', 'int' ] )->@*;
        $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[0] ), $record ],   "$tag release: record" ) );
        $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[1] ), _imm($op) ], "$tag release: op=$op" ) );
        $mbb->add_instruction( _mi( 'call_func', [ _func('Brocken::Runtime::thread_record_release') ], "$tag release" ) );
        return 1;
    }

    # Checked join transfers the record's raw result word and its optional exception box into caller slots. Only the
    # exception box is record-owned: release op 4 skips decrefing it because the joiner took that reference, while
    # ordinary scalar joins use op 2 so the helper releases an exception nobody consumed. The joiner boxes the raw
    # result on its own ICB.
    sub emit_join_boxes ( $mbb, $platform, $record, $value_slot, $exception_slot, $tag ) {
        my $i64       = Brocken::Lindsay::IR::Type::i64();
        my $ptr       = Brocken::Lindsay::IR::Type::ptr();
        my $value     = _vreg( "$tag.join.value",     $i64 );
        my $exception = _vreg( "$tag.join.exception", $ptr );
        $mbb->add_instruction( _mi( 'load',  [ $value,     _mem( $record, RESULT_OFFSET(), $i64 ) ],    "$tag join: load raw result" ) );
        $mbb->add_instruction( _mi( 'load',  [ $exception, _mem( $record, EXCEPTION_OFFSET(), $ptr ) ], "$tag join: load exception box" ) );
        $mbb->add_instruction( _mi( 'store', [ _mem( $value_slot, 0, $i64 ),     $value ],     "$tag join: store raw result" ) );
        $mbb->add_instruction( _mi( 'store', [ _mem( $exception_slot, 0, $ptr ), $exception ], "$tag join: store exception box" ) );
        return 1;
    }

    sub emit_detach ( $mbb, $platform, $record, $tag ) {
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        my $thr = _vreg( "$tag.detach.thr", $ptr );
        $mbb->add_instruction( _mi( 'load', [ $thr, _mem( $record, 0, $ptr ) ], "$tag detach: load thread" ) );
        if ( $platform->is_windows ) {
            my @args = $platform->abi->argument_locations( ['int'] )->@*;
            $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[0] ), $thr ], "$tag detach: CloseHandle arg" ) );
            $mbb->add_instruction( _mi( 'call_func', [ _func('CloseHandle') ],    "$tag detach: CloseHandle" ) );
        }
        else {
            my @args = $platform->abi->argument_locations( ['int'] )->@*;
            $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[0] ), $thr ], "$tag detach: pthread_detach arg" ) );
            $mbb->add_instruction( _mi( 'call_func', [ _func('pthread_detach') ], "$tag detach: pthread_detach" ) );
        }
        emit_release( $mbb, $platform, $record, 1, "$tag.detach" );
        return 1;
    }

    sub emit_id ( $mbb, $platform, $dst, $tag ) {
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        if ( $platform->is_windows ) {
            my $slot = _vreg( "$tag.id.slot", Brocken::Lindsay::IR::Type::ptr() );
            $mbb->add_instruction( _mi( 'alloca',    [ $slot, _imm(8) ], "$tag thread id slot" ) );
            $mbb->add_instruction( _mi( 'store_imm', [ _mem( $slot, 0, $i64 ), _imm(0) ], "$tag thread id slot = 0" ) );
            $mbb->add_instruction( _mi( 'call_func', [ _func('GetCurrentThreadId') ], "$tag GetCurrentThreadId" ) );

            # A 32-bit DLL return zeroes the upper half of the full-width register on both x86-64 and AArch64, so storing
            # the ABI return register into an i64 slot yields a clean zero-extended id on every Windows backend.
            $mbb->add_instruction(
                _mi( 'store', [ _mem( $slot, 0, $i64 ), _phys( $platform->abi->return_register ) ], "$tag store GetCurrentThreadId" ) );
            $mbb->add_instruction( _mi( 'load', [ $dst, _mem( $slot, 0, $i64 ) ], "$tag thread_id result" ) );
        }
        else {
            $mbb->add_instruction( _mi( 'call_func', [ _func('pthread_self') ],                          "$tag pthread_self" ) );
            $mbb->add_instruction( _mi( 'mov',       [ $dst, _phys( $platform->abi->return_register ) ], "$tag thread_id result" ) );
        }
        return $dst;
    }

    # Sleep and yield stay client-owned calls. POSIX uses nanosleep with a stack-local timespec; Windows uses the
    # millisecond Sleep API. The source lowerer has already clamped negative durations to zero, so neither call can
    # turn a negative i64 into an effectively infinite wait.
    sub emit_sleep ( $mbb, $platform, $ms, $seconds, $nanos, $tag ) {
        my @args = $platform->abi->argument_locations( ['int'] )->@*;
        if ( $platform->is_windows ) {
            $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[0] ), $ms ], "$tag sleep: Sleep arg" ) );
            $mbb->add_instruction( _mi( 'call_func', [ _func('Sleep') ],         "$tag sleep: Sleep" ) );
            return 1;
        }
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        my $ts  = _vreg( "$tag.sleep.ts", $ptr );
        $mbb->add_instruction( _mi( 'alloca',    [ $ts, _imm(16) ], "$tag sleep timespec" ) );
        $mbb->add_instruction( _mi( 'store',     [ _mem( $ts, 0, $i64 ), $seconds ], "$tag sleep seconds" ) );
        $mbb->add_instruction( _mi( 'store',     [ _mem( $ts, 8, $i64 ), $nanos ],   "$tag sleep nanoseconds" ) );
        $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[0] ), $ts ], "$tag sleep: nanosleep arg" ) );
        $mbb->add_instruction( _mi( 'call_func', [ _func('nanosleep') ], "$tag sleep: nanosleep" ) );
        return 1;
    }

    sub emit_yield ( $mbb, $platform, $tag ) {
        my @args = $platform->abi->argument_locations( ['int'] )->@*;
        if ( $platform->is_windows ) {
            $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[0] ), _imm(0) ], "$tag yield: Sleep(0) arg" ) );
            $mbb->add_instruction( _mi( 'call_func', [ _func('Sleep') ],             "$tag yield: Sleep(0)" ) );
            return 1;
        }
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        my $ts  = _vreg( "$tag.yield.ts", $ptr );
        $mbb->add_instruction( _mi( 'alloca', [ $ts, _imm(16) ], "$tag yield timespec" ) );
        zero( $mbb, $ts, 16, "$tag.yield" );
        $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[0] ), $ts ], "$tag yield: nanosleep arg" ) );
        $mbb->add_instruction( _mi( 'call_func', [ _func('nanosleep') ],     "$tag yield: nanosleep(0)" ) );
        return 1;
    }

    # Liveness is derived from the release state the worker publishes at +48. Values 0 and 1 are still-running states;
    # 2 is worker-finished and 3 is released. Reading the word is intentionally unsynchronized: it is one aligned word,
    # and join/detach consume the handle, so a caller that queries after releasing its handle is already outside the
    # typed-handle contract.
    sub emit_is_alive ( $mbb, $platform, $record, $dst, $tag ) {
        my $i64   = Brocken::Lindsay::IR::Type::i64();
        my $state = _vreg( "$tag.alive.state", $i64 );
        my $two   = _imm(2);
        $mbb->add_instruction( _mi( 'load', [ $state, _mem( $record, 48, $i64 ) ], "$tag alive: load release state" ) );
        if ( $platform->is_x64 ) {

            # setb writes only the low byte, so seed the full destination word first.
            $mbb->add_instruction( _mi( 'mov',  [ $dst,   _imm(0) ], "$tag alive result zero" ) );
            $mbb->add_instruction( _mi( 'cmp',  [ $state, $two ],    "$tag alive: state < 2" ) );
            $mbb->add_instruction( _mi( 'setb', [$dst], "$tag alive result" ) );
        }
        elsif ( $platform->is_arm64 ) {
            $mbb->add_instruction( _mi( 'cmp',     [ $state, $two ], "$tag alive: state < 2" ) );
            $mbb->add_instruction( _mi( 'cset_cc', [$dst],           "$tag alive result" ) );
        }
        else {
            $mbb->add_instruction( _mi( 'mv',    [ $dst, $state ], "$tag alive: mv state" ) );
            $mbb->add_instruction( _mi( 'sltiu', [ $dst, $two ],   "$tag alive result" ) );
        }
        return $dst;
    }
}
#
1;
