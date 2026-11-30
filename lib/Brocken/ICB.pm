package Brocken::ICB v0.0.1 {
    use v5.42;

    BEGIN {
        require Brocken::Layout;
        my @FIELD_DEFS = (
            { name => 'heap_cursor',             type => 'ptr' },
            { name => 'current_fcb',             type => 'ptr' },
            { name => 'fiber_head',              type => 'ptr' },
            { name => 'immix_cursor',            type => 'ptr' },
            { name => 'immix_limit',             type => 'ptr' },
            { name => 'free_blocks',             type => 'ptr' },
            { name => 'free16_head',             type => 'ptr' },
            { name => 'suspect_buffer_head',     type => 'ptr' },
            { name => 'fuel',                    type => 'i64' },
            { name => 'err_code',                type => 'i64' },
            { name => 'current_block',           type => 'ptr' },
            { name => 'memory_limit',            type => 'i64' },
            { name => 'memory_used',             type => 'i64' },
            { name => 'capabilities',            type => 'i64' },
            { name => 'gate_table',              type => 'ptr' },
            { name => 'host_icb',                type => 'ptr' },
            { name => 'exception_handler_stack', type => 'ptr' },
            { name => 'thrown_value',            type => 'i64' },
            { name => 'free_big_head',           type => 'ptr' },
            { name => 'stack_limit',             type => 'ptr' },
            { name => 'suspect_count',           type => 'i64' },
            { name => 'arena_size',              type => 'i64' },
            { name => 'los_head',                type => 'ptr' },
            { name => 'process_argc',            type => 'i64' },
            { name => 'process_argv',            type => 'ptr' },
            { name => 'process_envc',            type => 'i64' },
            { name => 'process_envp',            type => 'ptr' },
            { name => 'process_argv_value',      type => 'ptr' },
            { name => 'process_env_value',       type => 'ptr' },
            { name => 'state_table',             type => 'ptr' },
            { name => 'unwind_ip',               type => 'ptr' },
            { name => 'unwind_fp',               type => 'ptr' },
            { name => 'unwind_landing',          type => 'ptr' },
            { name => 'unwind_frame_size',       type => 'i64' },
            { name => 'unwind_action',           type => 'i64' },
            { name => 'unwind_exception',        type => 'ptr' },
            # Zero for the main ICB and every isolate ICB: allocator access then aliases the ICB itself. A shared-memory
            # thread points this at a process-owned heap state block while keeping the control fields above private.
            { name => 'shared_heap',             type => 'ptr' },
            # Re-entrancy bookkeeping for the process lock. These stay on each ICB view: reading the owner word from the
            # shared state block would be a data race before the mutex is held.
            { name => 'shared_lock_owner',       type => 'ptr' },
            { name => 'shared_lock_depth',       type => 'i64' },
            # Zero on the main ICB and every isolate. A shared-memory worker seeds this with its platform thread id so
            # runtime and compiler-emitted diagnostics can carry a stable tag without changing single-thread text.
            { name => 'thread_id',               type => 'i64' }
        );
        my $layout    = Brocken::Layout::layout_fields(@FIELD_DEFS);
        my %ERR_CODES = ( OK => 0, OOM => 1, NO_FUEL => 2, SECURITY => 3, DIV_ZERO => 4, THROW => 5, STACK => 6, CANCELLED => 7 );
        my @lines;
        for my $f ( $layout->{fields}->@* ) {
            push @lines, sprintf 'sub Brocken::ICB::%s () { %d }', uc $f->{name}, $f->{offset};
        }
        push @lines, sprintf 'sub Brocken::ICB::SIZE () { %d }', $layout->{size};
        for my $k ( sort keys %ERR_CODES ) {
            push @lines, sprintf 'sub Brocken::ICB::ERR_%s () { %d }', $k, $ERR_CODES{$k};
        }
        eval join "\n", @lines;
        die "ICB constant generation failed: $@" if $@;
    }
    use Exporter 'import';
    our @EXPORT_OK = qw[
        HEAP_CURSOR CURRENT_FCB FIBER_HEAD IMMIX_CURSOR IMMIX_LIMIT
        FREE_BLOCKS FREE16_HEAD SUSPECT_BUFFER_HEAD FUEL ERR_CODE
        CURRENT_BLOCK MEMORY_LIMIT MEMORY_USED CAPABILITIES
        GATE_TABLE HOST_ICB EXCEPTION_HANDLER_STACK THROWN_VALUE FREE_BIG_HEAD
        STACK_LIMIT SUSPECT_COUNT ARENA_SIZE LOS_HEAD
        PROCESS_ARGC PROCESS_ARGV PROCESS_ENVC PROCESS_ENVP
        PROCESS_ARGV_VALUE PROCESS_ENV_VALUE STATE_TABLE
        UNWIND_IP UNWIND_FP UNWIND_LANDING UNWIND_FRAME_SIZE UNWIND_ACTION UNWIND_EXCEPTION SHARED_HEAP
        SHARED_LOCK_OWNER SHARED_LOCK_DEPTH THREAD_ID
        SIZE ERR_OK ERR_OOM ERR_NO_FUEL ERR_SECURITY ERR_DIV_ZERO ERR_THROW ERR_STACK ERR_CANCELLED
        HEAP_SIZE SHARED_LOCK
        BLOCK_SIZE BLOCK_LIVE_COUNT_OFFSET BLOCK_NEXT_FREE_OFFSET
    ];

    # The heap the runtime is told it owns, in bytes. The entry preamble passes
    # this to Brocken::Runtime::_init, so any target whose memory has to be reserved up front -- a Wasm initial memory
    # section, unlike a native mmap that grows on demand -- has to cover it. Wasm reserved one 64KB page while asking
    # for 1MB here, so the arena bookkeeping the runtime keeps ran past the end of linear memory and a second boxed
    # variable trapped.
    use constant HEAP_SIZE => 0x100000;

    # A shared heap state block reuses the ICB-sized header for allocator metadata. Its process-owned lock occupies the
    # tail words that a normal ICB devotes to process/EH/unwind state; the re-entrancy owner/depth words are appended to
    # each private ICB instead, so checking them never races with another thread. 64 bytes is enough for pthread_mutex_t
    # on supported POSIX targets and for a Windows SRWLOCK. The owner/depth constants above are generated from the two
    # appended fields.
    use constant SHARED_LOCK => 184;

    # Immix block geometry. A block is BLOCK_SIZE bytes and its trailer holds the live allocation count and the next
    # line index to scan. core.brocken reads these through the Brocken::icb_size/block_* intrinsics below, which the
    # lowerer resolves against these constants, so the runtime never carries a second copy of the layout.
    use constant BLOCK_SIZE              => 32768;
    use constant BLOCK_LIVE_COUNT_OFFSET => BLOCK_SIZE - 16;
    use constant BLOCK_NEXT_FREE_OFFSET  => BLOCK_SIZE - 8;
};
#
1;
