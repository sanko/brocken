package Brocken::Jenny::IsolateHeap v0.0.1 {

    # Owned backing storage for native isolates.
    #
    # An isolate needs a heap that is private to its OS thread. Before this helper existed, isolate_create carved the ICB
    # out of the parent's alloca frame, set heap_cursor to zero and called no runtime initialiser: the worker could return
    # a constant but any allocation dereferenced an uninitialised allocator. This module emits the MIR that maps one
    # contiguous region -- ICB at the front, Immix arena directly after it -- and seeds the fields the allocator reads.
    # isolate_join emits the matching unmap after the thread has been reaped.
    #
    # Keeping the ICB at the front of the mapping means the pointer passed to the runtime as %__heap_base *is* the
    # allocation base. block_of() derives the arena as shared_heap(heap_base) + icb_size(); the mapping arrives zeroed so
    # SHARED_HEAP stays zero and isolates keep their private arena. Shared-memory threads will seed that field instead.
    use v5.42;
    no warnings qw[portable];
    use Brocken::ICB;
    use Brocken::Jenny::MIR;
    use constant REGION_SIZE => Brocken::ICB::SIZE() + Brocken::ICB::HEAP_SIZE();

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

    # MAP_PRIVATE | MAP_ANONYMOUS. Every platform spells the anonymous bit differently, and getting it wrong is not a
    # graceful failure: 0x10 is MAP_FIXED on the BSDs and macOS, so mmap(NULL, ..., 0x12, -1, 0) tries to map at address
    # zero, returns MAP_FAILED, and the seeder below writes through -1. Keep the values explicit rather than assuming the
    # Linux layout carries over.
    sub _mmap_flags ($platform) {
        return 0x22 if $platform->is_linux;      # MAP_ANONYMOUS 0x20
        return 0x0A if $platform->is_haiku;      # MAP_ANONYMOUS 0x08
        return 0x102 if $platform->is_solaris;   # MAP_ANON 0x100
        return 0x1002;                           # MAP_ANON 0x1000: macOS and the BSDs
    }

    # Allocate the region and seed the allocator metadata. The mapping arrives zero-filled, so every field _init() sets
    # to zero is already correct; only the non-zero cursors and the first block's line state need storing here. The
    # caller installs ICB.stack_limit afterwards from the isolate's own stack.
    sub emit_create ( $mbb, $platform, $icb, $tag ) {
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        if ( $platform->is_windows ) {

            # VirtualAlloc(NULL, size, MEM_COMMIT|MEM_RESERVE, PAGE_READWRITE)
            my @args = $platform->abi->argument_locations( [ ('int') x 4 ] )->@*;
            my @vals = ( _imm(0), _imm( REGION_SIZE() ), _imm(0x3000), _imm(0x04) );
            $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[$_] ), $vals[$_] ], "VirtualAlloc arg$_" ) ) for 0 .. 3;
            $mbb->add_instruction( _mi( 'call_func', [ _func('VirtualAlloc') ],         'VirtualAlloc isolate region' ) );
        }
        else {
            # mmap(NULL, size, PROT_READ|PROT_WRITE, flags, -1, 0)
            my @args = $platform->abi->argument_locations( [ ('int') x 6 ] )->@*;
            my @vals = ( _imm(0), _imm( REGION_SIZE() ), _imm(3), _imm( _mmap_flags($platform) ), _imm(-1), _imm(0) );
            $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[$_] ), $vals[$_] ], "mmap arg$_" ) ) for 0 .. 5;
            $mbb->add_instruction( _mi( 'call_func', [ _func('mmap') ],                 'mmap isolate region' ) );
        }
        $mbb->add_instruction( _mi( 'mov', [ $icb, _phys( $platform->abi->return_register ) ], 'isolate ICB = region base' ) );

        # The native encoders only accept two-operand add (dst += imm), so build each address with a mov/add pair. A
        # three-operand add would silently drop the immediate and seed the allocator with the ICB base itself, letting
        # the first allocation overwrite SHARED_HEAP.
        my $arena = _vreg( "$tag.arena", $ptr );
        $mbb->add_instruction( _mi( 'mov', [ $arena, $icb ],                         'isolate arena = ICB' ) );
        $mbb->add_instruction( _mi( 'add', [ $arena, _imm( Brocken::ICB::SIZE() ) ], 'isolate arena += icb_size' ) );
        my $los = _vreg( "$tag.los", $ptr );
        $mbb->add_instruction( _mi( 'mov', [ $los, $icb ],                              'isolate LOS base' ) );
        $mbb->add_instruction( _mi( 'add', [ $los, _imm( Brocken::ICB::HEAP_SIZE() ) ], 'isolate LOS += heap_size' ) );
        my $line0 = _vreg( "$tag.line0", $ptr );
        $mbb->add_instruction( _mi( 'mov', [ $line0, $arena ],   'isolate line 0 base' ) );
        $mbb->add_instruction( _mi( 'add', [ $line0, _imm(32) ], 'isolate line 0 += 32' ) );
        my $limit = _vreg( "$tag.imit", $ptr );
        $mbb->add_instruction( _mi( 'mov', [ $limit, $arena ],    'isolate immix limit base' ) );
        $mbb->add_instruction( _mi( 'add', [ $limit, _imm(256) ], 'isolate immix limit += 256' ) );
        $mbb->add_instruction(
            _mi( 'store_imm', [ _mem( $icb, Brocken::ICB::ARENA_SIZE(), $i64 ), _imm( Brocken::ICB::HEAP_SIZE() ) ], 'ICB.arena_size' ) );
        $mbb->add_instruction( _mi( 'store',     [ _mem( $icb,   Brocken::ICB::LOS_HEAD(),      $ptr ), $los ],    'ICB.los_head' ) );
        $mbb->add_instruction( _mi( 'store',     [ _mem( $icb,   Brocken::ICB::HEAP_CURSOR(),   $ptr ), $line0 ],  'ICB.heap_cursor' ) );
        $mbb->add_instruction( _mi( 'store',     [ _mem( $icb,   Brocken::ICB::IMMIX_CURSOR(),  $ptr ), $line0 ],  'ICB.immix_cursor' ) );
        $mbb->add_instruction( _mi( 'store',     [ _mem( $icb,   Brocken::ICB::CURRENT_BLOCK(), $ptr ), $arena ],  'ICB.current_block' ) );
        $mbb->add_instruction( _mi( 'store',     [ _mem( $icb,   Brocken::ICB::IMMIX_LIMIT(),   $ptr ), $limit ],  'ICB.immix_limit' ) );
        $mbb->add_instruction( _mi( 'store_imm', [ _mem( $arena, 0,                             $i64 ), _imm(1) ], 'isolate block 0: mark line 0' ) );
        return $icb;
    }

    # Release the region after pthread_join/WaitForSingleObject has reaped the thread. The handle record keeps the base
    # beside the thread id precisely so join can find it without a side table.
    sub emit_reclaim ( $mbb, $platform, $icb, $tag ) {
        if ( $platform->is_windows ) {
            my @args = $platform->abi->argument_locations( [ 'int', 'int', 'int' ] )->@*;
            $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[0] ), $icb ],         'VirtualFree arg1: base' ) );
            $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[1] ), _imm(0) ],      'VirtualFree arg2: 0' ) );
            $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[2] ), _imm(0x8000) ], 'VirtualFree arg3: MEM_RELEASE' ) );
            $mbb->add_instruction( _mi( 'call_func', [ _func('VirtualFree') ], "$tag: VirtualFree isolate region" ) );
        }
        else {
            my @args = $platform->abi->argument_locations( [ 'int', 'int' ] )->@*;
            $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[0] ), $icb ],                  'munmap arg1: base' ) );
            $mbb->add_instruction( _mi( 'mov',       [ _phys( $args[1] ), _imm( REGION_SIZE() ) ], 'munmap arg2: size' ) );
            $mbb->add_instruction( _mi( 'call_func', [ _func('munmap') ], "$tag: munmap isolate region" ) );
        }
        return 1;
    }
}
#
1;
