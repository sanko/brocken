use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
class Brocken::Jenny::Linker::Wasm v0.0.1 : isa(Brocken::Jenny::Linker) {
    use Fcntl qw[O_WRONLY O_CREAT O_EXCL O_TRUNC O_RDWR];
    use Brocken::Katsuro::Platform;
    use Brocken::ICB ();

    # Only modules that read @ARGV or %ENV import these. Their order fixes the four low function indices, which the
    # injected entry prologue calls directly; every defined function moves up by the same amount.
    use constant WASI_MODULE => 'wasi_snapshot_preview1';
    my @WASI_PROCESS_IMPORTS = qw[args_sizes_get args_get environ_sizes_get environ_get];

    # The address the bump allocator starts handing out from. 1024 rather than 0, because 0 doubles as the out-of-memory
    # answer: `bump_alloc` returns it on exhaustion and `check_alloc` traps on it, so a heap that began at 0 could never
    # tell "the first block" from "no block".
    field $heap_base : param = 1024;

    # The heap the entry preamble tells the runtime it owns. A native link backs that with an mmap that grows on demand,
    # but a Wasm module declares its memory once, in the initial memory section, and the allocator happily hands out
    # addresses across the whole heap it was promised. Reserving a single page while promising 1MB meant the arena
    # bookkeeping ran off the
    # end of linear memory: one boxed variable fit in what was actually there, and a second trapped on an address past
    # the memory.
    field $heap_size : param = Brocken::ICB::HEAP_SIZE;

    # The Wasm frame region sits above the arena rather than inside it. The runtime's Immix arena runs from `heap_base +
    # ICB::SIZE` for `heap_size` bytes, and the Wasm lowering keeps its per-call frame bump in the space that follows.
    # Reserving it here means an allocation cannot walk into a live frame; the lowering seeds `%heap_ptr` at exactly
    # `heap_base + ICB::SIZE + heap_size`.
    use constant FRAME_RESERVE => 0x10000;

    # WASI's argv/environ calls copy the C strings into a caller-owned buffer and write a pointer table to a separate
    # address. Process-state modules reserve four regions above the literals so both vectors can be captured by a real
    # WASI implementation as well as by the Node harness's import object. This is scratch outside the Brocken arena,
    # so the heap size itself is unchanged.
    use constant PROCESS_REGION_SIZE  => 0x8000;
    use constant PROCESS_SCRATCH_SIZE => 4 * PROCESS_REGION_SIZE;

    # Four things have to fit: the base itself, the ICB of runtime state written there (cursor, limit, cap,
    # free-list head, and the counters that sit beside them), the whole arena, and the frame reserve above it. The fixed
    # single page this used to emit covered the default base of 1024 by coincidence; a base above 64KB would have put
    # the runtime state itself out of bounds, and the frames had nowhere reserved for them at all.
    #
    # String literals live above the frame reserve (see `_rodata_base`), so their bytes have to be counted here too: a
    # module whose literals ran past the last page would validate but trap on the first load of a string.
    method _rodata_size () {
        my $size = 0;
        $size += length( $self->rodata->{$_} ) for keys $self->rodata->%*;
        return $size;
    }
    method _process_scratch_base () { return $self->_rodata_base + $self->_rodata_size }

    # args_get/environ_get take both a pointer table and a string buffer. They have to be distinct: overlapping them
    # lets the copied NUL-terminated strings overwrite the pointer table the runtime later walks.
    method _process_regions () {
        my $base = $self->_process_scratch_base;
        return (
            $base,                              # argv pointer table
            $base + PROCESS_REGION_SIZE,        # argv string bytes
            $base + 2 * PROCESS_REGION_SIZE,    # environ pointer table
            $base + 3 * PROCESS_REGION_SIZE     # environ string bytes
        );
    }

    method _initial_pages () {
        my $top = $self->_rodata_base + $self->_rodata_size;
        $top += PROCESS_SCRATCH_SIZE if $self->_process_import_count;
        my $pages = int( ( $top + 65535 ) / 65536 );
        return $pages < 1 ? 1 : $pages;
    }

    # The address string literals are placed at: above the arena and its frame reserve, so a bump-allocated frame can
    # never walk into a literal, and above the zero page so a null pointer stays distinguishable from a real one.
    method _rodata_base () {
        return $heap_base + Brocken::ICB::SIZE() + $heap_size + FRAME_RESERVE;
    }

    # Lay the interned literals out in one blob in label order, the same order every native linker uses, and hand back
    # the blob plus a label -> offset map so a `rodata_addr` fixup can be resolved to an absolute linear-memory address.
    method _rodata_layout () {
        my %offsets;
        my $blob = '';
        my $off  = 0;
        for my $label ( sort keys $self->rodata->%* ) {
            $offsets{$label} = $off;
            my $bytes = $self->rodata->{$label};
            $blob .= $bytes;
            $off += length $bytes;
        }
        return ( $blob, \%offsets );
    }

    # Shared by both emission paths below, so the page count cannot drift
    # between them: the runtime reads this section to decide how much heap it has, and the two paths used to build their
    # own.
    method _memory_section () {
        my $content = pack( 'C', 1 ) . pack( 'C', 0 ) . $self->_uleb( $self->_initial_pages );
        return pack( 'C', 5 ) . $self->_uleb( length $content ) . $content;
    }

    # Global Section (ID 6): one mutable i64, the linear-memory frame bump pointer. It has to be a global rather than a
    # local because a Wasm local belongs to one function. The bump pointer is shared by every function -- the caller
    # carves its frame, then the callee carries on from where the caller left off -- so a per-function copy let a callee
    # hand out the same addresses its caller was still using, and the caller's saved parameter slots were overwritten
    # mid-call. That is what made a runtime helper that called another runtime helper read a clobbered pointer and
    # fault.
    #
    # The initialiser is a constant; the entry sets it from the real heap base
    # before the first allocation.
    method _global_section () {

        # valtype 0x7E = i64, mutability 0x01 = var, init expr = i64.const 0; end
        my $entry   = pack( 'C', 0x7E ) . pack( 'C', 0x01 ) . pack( 'C', 0x42 ) . $self->_sleb(0) . pack( 'C', 0x0B );
        my $content = $self->_uleb(1) . $entry;
        return pack( 'C', 6 ) . $self->_uleb( length $content ) . $content;
    }
    method _process_import_count() { return $self->uses_process_state ? scalar(@WASI_PROCESS_IMPORTS) : 0 }

    # The four imports share one type: (i32, i32) -> i32. It is appended after the defined functions' types, so no
    # existing type index changes and the import section can name the new one directly.
    method _process_import_type_index($defined_type_count) { return $self->_process_import_count ? $defined_type_count : undef }

    method _wasi_type_entry() {
        return pack( 'C', 0x60 ) . $self->_uleb(2) . pack( 'C', 0x7F ) . pack( 'C', 0x7F ) . $self->_uleb(1) . pack( 'C', 0x7F );
    }

    method _process_import_section($type_idx) {
        return '' unless $self->_process_import_count;
        my $module  = WASI_MODULE();
        my $content = $self->_uleb( scalar @WASI_PROCESS_IMPORTS );
        for my $field (@WASI_PROCESS_IMPORTS) {
            $content .= $self->_uleb( length $module ) . $module;
            $content .= $self->_uleb( length $field ) . $field;
            $content .= pack( 'C', 0x00 ) . $self->_uleb($type_idx);    # kind func, type index
        }
        return pack( 'C', 2 ) . $self->_uleb( length $content ) . $content;
    }

    # Decode the local groups at the front of a code entry. The linker needs the original boundary to splice the
    # process-state prologue into the body, and the count to give the one scratch local a fresh index.
    method _decode_uleb( $bytes, $pos_ref ) {
        my ( $value, $shift ) = ( 0, 0 );
        while (1) {
            die 'Wasm write_executable: truncated LEB128 in locals' if $$pos_ref >= length $bytes;
            my $byte = ord substr( $bytes, $$pos_ref++, 1 );
            $value |= ( $byte & 0x7F ) << $shift;
            last unless $byte & 0x80;
            $shift += 7;
        }
        return $value;
    }

    method _decode_locals($bytes) {
        my $pos    = 0;
        my $groups = $self->_decode_uleb( $bytes, \$pos );
        my @decoded;
        my $total = 0;
        for ( 1 .. $groups ) {
            my $count = $self->_decode_uleb( $bytes, \$pos );
            die 'Wasm write_executable: truncated locals declaration' if $pos >= length $bytes;
            my $type = ord substr( $bytes, $pos++, 1 );
            push @decoded, [ $count, $type ];
            $total += $count;
        }
        return ( \@decoded, $pos, $total );
    }

    method _encode_locals($groups) {
        my $out = $self->_uleb( scalar @$groups );
        for my $group ( $groups->@* ) {
            $out .= $self->_uleb( $group->[0] ) . pack( 'C', $group->[1] );
        }
        return $out;
    }

    # Raw Wasm for the process-state prologue. It is injected after the locals declaration rather than lowered from IR
    # because WASI uses 32-bit pointers throughout while Brocken models a pointer as i64: the wrapping has to happen at
    # exactly the call boundary. The two count outputs are zeroed and widened in their ICB slots; the two pointer-table
    # addresses are recorded as i64s there after WASI fills the tables. The size outputs go in unused low linear memory,
    # and the tables and strings live in separate reserved regions above the literals. None of that writes the
    # cached-container slots: they are the sentinel the lazy getters use to decide whether to build the containers.
    method _wasi_capture_bytes( $scratch_local, $argv_table, $argv_buf, $envp_table, $env_buf ) {
        my $local_get = 0x20;
        my $local_set = 0x21;
        my $i32_const = 0x41;
        my $i64_const = 0x42;
        my $i32_load  = 0x28;
        my $i32_store = 0x36;
        my $i64_add   = 0x7C;
        my $i32_wrap  = 0xA7;
        my $i64_ext_u = 0xAD;
        my $i64_store = 0x37;
        my $call      = 0x10;
        my $drop      = 0x1A;
        my $addr      = sub ($offset) {
            return pack( 'C', $local_get ) . $self->_uleb(0) .    # heap base parameter
                pack( 'C', $i64_const ) . $self->_sleb($offset) . pack( 'C', $i64_add ) . pack( 'C', $i32_wrap );
        };
        my $zero = sub ($offset) {
            return $addr->($offset) . pack( 'C', $i64_const ) . $self->_sleb(0) . pack( 'C', $i64_store ) . $self->_uleb(3) . $self->_uleb(0);
        };
        my $normalize = sub ($offset) {
            return $addr->($offset) .
                pack( 'C', $i32_load ) .
                $self->_uleb(2) .
                $self->_uleb(0) .
                pack( 'C', $i64_ext_u ) .
                pack( 'C', $local_set ) .
                $self->_uleb($scratch_local) .
                $addr->($offset) .
                pack( 'C', $local_get ) .
                $self->_uleb($scratch_local) .
                pack( 'C', $i64_store ) .
                $self->_uleb(3) .
                $self->_uleb(0);
        };

        # WASI fills the pointer table at the address it is given; record that address in the ICB as the i64 the
        # runtime later dereferences. It is not a 32-bit output to widen like argc and envc.
        my $record_table = sub ( $offset, $table ) {
            return $addr->($offset) . pack( 'C', $i64_const ) . $self->_sleb($table) . pack( 'C', $i64_store ) . $self->_uleb(3) . $self->_uleb(0);
        };
        my $invoke = sub ( $idx, $first, $second ) {
            return $first . $second . pack( 'C', $call ) . $self->_uleb($idx) . pack( 'C', $drop );
        };
        my $const_addr = sub ($address) {
            return pack( 'C', $i32_const ) . $self->_sleb($address);
        };
        my $zero_word = sub ($address) {
            return $const_addr->($address) . pack( 'C', $i32_const ) . $self->_uleb(0) . pack( 'C', $i32_store ) . $self->_uleb(2) . $self->_uleb(0);
        };
        my $ARGC      = Brocken::ICB::PROCESS_ARGC();
        my $ARGV      = Brocken::ICB::PROCESS_ARGV();
        my $ENVC      = Brocken::ICB::PROCESS_ENVC();
        my $ENVP      = Brocken::ICB::PROCESS_ENVP();
        my $ARGVV     = Brocken::ICB::PROCESS_ARGV_VALUE();
        my $ENVV      = Brocken::ICB::PROCESS_ENV_VALUE();
        my $ARGS_SIZE = 64;                                                              # below the 1024 bump-allocator start
        my $ENV_SIZE  = 72;
        my $out       = '';
        $out .= $zero->($_) for ( $ARGC, $ARGV, $ENVC, $ENVP, $ARGVV, $ENVV );
        $out .= $zero_word->($ARGS_SIZE) . $zero_word->($ENV_SIZE);
        $out .= $invoke->( 0, $addr->($ARGC), $const_addr->($ARGS_SIZE) );               # args_sizes_get
        $out .= $normalize->($ARGC);
        $out .= $invoke->( 1, $const_addr->($argv_table), $const_addr->($argv_buf) );    # args_get
        $out .= $record_table->( $ARGV, $argv_table );
        $out .= $invoke->( 2, $addr->($ENVC), $const_addr->($ENV_SIZE) );                # environ_sizes_get
        $out .= $normalize->($ENVC);
        $out .= $invoke->( 3, $const_addr->($envp_table), $const_addr->($env_buf) );     # environ_get
        $out .= $record_table->( $ENVP, $envp_table );
        return $out;
    }

    method _inject_process_state_capture($func_data) {
        return unless $self->_process_import_count;
        my ($entry) = grep { $_->{name} eq '_BROCKEN_ENTRY' } $func_data->@*;
        die 'Wasm write_executable: process state requested without _BROCKEN_ENTRY' unless $entry;
        my $bytes = $entry->{bytes};
        my ( $groups, $locals_end, $extra_locals ) = $self->_decode_locals($bytes);
        my $scratch = scalar( $entry->{param_valtypes}->@* ) + $extra_locals;
        push $groups->@*, [ 1, 0x7E ];                                                   # one i64 scratch for widened WASI pointers
        my @regions = $self->_process_regions;
        my $cap     = $self->_wasi_capture_bytes( $scratch, @regions );
        my $locals  = $self->_encode_locals($groups);
        my $delta   = length($locals) - $locals_end + length($cap);
        $entry->{bytes} = $locals . $cap . substr( $bytes, $locals_end );

        for my $fixup ( $entry->{fixups}->@* ) {
            $fixup->{offset} += $delta;
        }
        return;
    }

    # A `_start` export, so `wasmtime run module.wasm` runs the module as a WASI command instead of needing `--invoke
    # _BROCKEN_ENTRY` and a heap base on the command line. The native linkers each have such a stub; this one did not.
    #
    # A WASI `_start` is `() -> ()`, so it cannot supply a heap base the way `_BROCKEN_ENTRY` takes one as a parameter,
    # and passes the link-time one itself. The entry's return value is dropped: propagating it would mean importing
    # wasi_snapshot_preview1.proc_exit, and this module emits no import section, which would also break every caller
    # that instantiates it directly. So a program returning 42 and one returning 1 both exit 0. The `drop` is emitted
    # only when the entry actually leaves a value behind, since dropping from an empty stack is itself a validation
    # error.
    #
    # The base is pushed in the entry's own parameter type, which is i64 because a Wasm pointer is 64 bits. `i32.const`
    # would make the call a type error. `i32.const`/`i64.const` take a *signed* LEB128, hence _sleb rather than the
    # _uleb used for indices and section sizes; for a base of 1024 the two encodings happen to agree, which is how the
    # unsigned form could pass.
    method _start_body( $entry_index, $entry = undef ) {
        my $body   = pack( 'C', 0x00 );                                            # no locals
        my $vt     = $entry ? $entry->{param_valtypes}[0] : undef;
        my $is_i64 = defined $vt && $vt == 0x7E;
        $body .= pack( 'C', $is_i64 ? 0x42 : 0x41 ) . $self->_sleb($heap_base);    # i64.const / i32.const
        $body .= pack( 'C', 0x10 ) . $self->_uleb($entry_index);                   # call <entry>
        my $rt      = $entry      ? $entry->{return_valtype}                                : undef;
        my $returns = defined $rt ? ( ref $rt eq 'ARRAY' ? scalar $rt->@* : $rt ne 'void' ) : 1;
        $body .= pack( 'C', 0x1A ) if $returns;                                    # drop
        $body .= pack( 'C', 0x0B );                                                # end
        return $body;
    }

    method write_executable ( $output_file, $codegen_output, $platform ) {
        if ( ref $codegen_output eq 'ARRAY' ) {

            # Multi-function: array of {name, bytes, fixups, return_valtype}
            my @funcs = $codegen_output->@*;
            my %func_offsets;
            my $import_count = $self->_process_import_count;
            my $index_shift  = $import_count;

            # Assign function indices and record type info
            my @func_data;
            for my $fd (@funcs) {
                $func_offsets{ $fd->{name} } = scalar(@func_data);
                push @func_data,
                    {
                    name           => $fd->{name},
                    bytes          => $fd->{bytes},
                    fixups         => $fd->{fixups}         // [],
                    return_valtype => $fd->{return_valtype} // 0x7F,
                    param_valtypes => $fd->{param_valtypes} // []
                    };
            }

            # The WASI command stub, appended once the indices exist so it can name the entry. It carries no fixups: its
            # call target is already known. Only the multi-function path has the metadata _start_body needs, so the
            # single-function path below does not get one.
            if ( defined( my $entry_index = $func_offsets{_BROCKEN_ENTRY} ) ) {
                push @func_data,
                    {
                    name           => '_start',
                    bytes          => $self->_start_body( $entry_index + $index_shift, $func_data[$entry_index] ),
                    fixups         => [],
                    return_valtype => 'void',
                    param_valtypes => []
                    };
            }

            # Fill the raw ICB process slots from WASI before the runtime builds the managed containers. This has to
            # happen before fixups are resolved, since the injected prologue changes the entry body's byte offsets.
            $self->_inject_process_state_capture( \@func_data );

            # Resolve cross-function call and rodata-address fixups. Each 5-byte placeholder is replaced by a shorter
            # LEB128, so rebuild each function in a single ordered pass rather than splicing in place and invalidating
            # the offsets of the fixups that follow.
            my ( $rodata_blob, $rodata_offsets ) = $self->_rodata_layout;
            my $rodata_base = $self->_rodata_base;
            for my $fd (@func_data) {
                my @fixups = sort { $a->{offset} <=> $b->{offset} } $fd->{fixups}->@*;
                next unless @fixups;
                my $bytes = $fd->{bytes};
                my $out   = '';
                my $pos   = 0;
                for my $fixup (@fixups) {
                    my $at = $fixup->{offset};
                    my $encoded;
                    if ( $fixup->{type} eq 'call_idx' ) {
                        my $target_idx = $func_offsets{ $fixup->{target} };
                        die "Wasm write_executable: undefined function '$fixup->{target}'" unless defined $target_idx;
                        $encoded = $self->_uleb( $target_idx + $index_shift );
                    }
                    elsif ( $fixup->{type} eq 'rodata_addr' ) {
                        my $off = $rodata_offsets->{ $fixup->{target} };
                        die "Wasm write_executable: undefined rodata label '$fixup->{target}'" unless defined $off;

                        # The immediate of an `i64.const` is a *signed* LEB128, so an address whose top payload bit
                        # lands in the final byte (64, say) needs the extra sign byte `_sleb` adds.
                        $encoded = $self->_sleb( $rodata_base + $off );
                    }
                    else {
                        next;
                    }
                    die "Wasm write_executable: fixup out of range in $fd->{name}" if $at < $pos || $at + 5 > length($bytes);
                    $out .= substr( $bytes, $pos, $at - $pos );
                    $out .= $encoded;
                    $pos = $at + 5;
                }
                $fd->{bytes} = $out . substr( $bytes, $pos );
            }

            # Build type types (deduplicate by param + return types)
            my %type_map;
            my @type_table;
            for my $fd (@func_data) {
                my $params = join( ',', map { $_ // '0x7F' } $fd->{param_valtypes}->@* );
                my $ret    = ref $fd->{return_valtype} eq 'ARRAY' ? join( ',', @{ $fd->{return_valtype} } ) : $fd->{return_valtype};
                my $key    = "$params|$ret";
                if ( !exists $type_map{$key} ) {
                    $type_map{$key} = scalar @type_table;
                    push @type_table, $fd;
                }
            }

            # WASM section IDs: 1=Type, 2=Import, 3=Function, 4=Table, 5=Memory, 6=Global, 7=Export, 8=Start, 9=Element,
            # 10=Code, 11=Data
            # Value types: 0x7F=i32, 0x7E=i64, 0x7D=f32, 0x7C=f64
            # Functype opcode: 0x60
            # Type Section (ID 1)
            my $type_sec = '';
            for my $fd (@type_table) {
                my $params = '';
                for my $vt ( $fd->{param_valtypes}->@* ) {
                    $params .= pack( 'C', $vt // 0x7F );
                }
                my $rt = $fd->{return_valtype};
                if ( ref $rt eq 'ARRAY' ) {
                    $type_sec
                        .= pack( 'C', 0x60 ) .
                        $self->_uleb( scalar $fd->{param_valtypes}->@* ) .
                        $params .
                        pack( 'C',  scalar $rt->@* ) .
                        pack( 'C*', $rt->@* );
                }
                elsif ( $rt eq 'void' ) {
                    $type_sec .= pack( 'C', 0x60 ) . $self->_uleb( scalar $fd->{param_valtypes}->@* ) . $params . "\x00";
                }
                else {
                    $type_sec .= pack( 'C', 0x60 ) . $self->_uleb( scalar $fd->{param_valtypes}->@* ) . $params . "\x01" . pack( 'C', $rt );
                }
            }
            my $wasi_type_idx = $self->_process_import_type_index( scalar @type_table );
            $type_sec .= $self->_wasi_type_entry if defined $wasi_type_idx;
            my $type_count = $self->_uleb( scalar @type_table + ( defined $wasi_type_idx ? 1 : 0 ) );
            $type_sec = pack( 'C', 1 ) . $self->_uleb( length($type_sec) + length($type_count) ) . $type_count . $type_sec;

            # Import Section (ID 2): must sit between Type and Function, and the four imported functions occupy indices
            # 0..3 so the injected prologue can call them without fixups.
            my $import_sec = defined $wasi_type_idx ? $self->_process_import_section($wasi_type_idx) : '';

            # Memory Section (ID 5)
            my $mem_sec = $self->_memory_section;

            # Global Section (ID 6)
            my $global_sec = $self->_global_section;

            # Function Section (ID 3) -- map each function to its type
            my $func_sec = '';
            for my $fd (@func_data) {
                my $params = join( ',', map { $_ // '0x7F' } $fd->{param_valtypes}->@* );
                my $ret    = ref $fd->{return_valtype} eq 'ARRAY' ? join( ',', @{ $fd->{return_valtype} } ) : $fd->{return_valtype};
                my $key    = "$params|$ret";
                $func_sec .= $self->_uleb( $type_map{$key} );
            }
            my $func_count = $self->_uleb( scalar @func_data );
            $func_sec = pack( 'C', 3 ) . $self->_uleb( length($func_sec) + length($func_count) ) . $func_count . $func_sec;

            # Export Section (ID 7) -- export all named functions
            my $export_sec = '';
            for my $i ( 0 .. $#func_data ) {
                my $name = $func_data[$i]{name};
                $export_sec .= $self->_uleb( length($name) ) . $name . pack( 'C', 0x00 ) . $self->_uleb( $i + $index_shift );
            }
            if ($import_count) {

                # The Node test harness writes WASI argv/environ into this memory through the imported helpers. It is
                # only exported for process-state modules; ordinary modules keep their original export shape.
                $export_sec .= $self->_uleb(6) . 'memory' . pack( 'C', 0x02 ) . $self->_uleb(0);
            }
            my $export_count = $self->_uleb( scalar @func_data + ( $import_count ? 1 : 0 ) );
            $export_sec = pack( 'C', 7 ) . $self->_uleb( length($export_sec) + length($export_count) ) . $export_count . $export_sec;

            # Code Section (ID 10)
            my $code_sec = '';
            for my $fd (@func_data) {
                $code_sec .= $self->_uleb( length( $fd->{bytes} ) ) . $fd->{bytes};
            }
            my $code_count = $self->_uleb( scalar @func_data );
            $code_sec = pack( 'C', 10 ) . $self->_uleb( length($code_sec) + length($code_count) ) . $code_count . $code_sec;
            die 'Wasm code section too large' if length($code_sec) > 268435456;

            # Data Section (ID 11): one active segment holding every interned literal, placed above the arena and its
            # frame reserve. The code refers to the same addresses through `rodata_addr` fixups, so the base has to be
            # the one `_rodata_base` promised the page count. Omitted entirely when the module interns no literals.
            my $data_sec = '';
            if ( length $rodata_blob ) {
                my $offset_expr = pack( 'C', 0x41 ) . $self->_sleb($rodata_base) . pack( 'C', 0x0B );                      # i32.const <base>; end
                my $segment     = pack( 'C', 0x00 ) . $offset_expr . $self->_uleb( length $rodata_blob ) . $rodata_blob;
                my $content     = $self->_uleb(1) . $segment;
                $data_sec = pack( 'C', 11 ) . $self->_uleb( length $content ) . $content;
            }
            sysopen my $fh, $output_file, O_WRONLY | O_CREAT | O_TRUNC or die $!;
            binmode $fh;

            # WASM magic number \0asm + version 1 (MVP)
            print $fh "\0asm\x01\x00\x00\x00";
            print $fh $type_sec, $import_sec, $func_sec, $mem_sec, $global_sec, $export_sec, $code_sec, $data_sec;
            close $fh;
            return;
        }

        # Single-function path (backward compat with hashref from emit_function)
        my $body        = $codegen_output->{body};
        my $locals      = $codegen_output->{locals};
        my $name        = $codegen_output->{name} // '_BROCKEN_ENTRY';
        my $type_idx    = 0;
        my $func_idx    = 0;
        my $ret_valtype = $codegen_output->{return_valtype} // 0x7F;
        my $type_sec;

        # Resolve call fixups the same way the multi-function path does. A single-function module only has index 0 to
        # talk to, so the LEB128 placeholder is replaced with that index instead of shoring up the bogus 5-byte one.
        my @resolve;
        for my $fx ( sort { $a->{offset} <=> $b->{offset} } ( $codegen_output->{fixups} // [] )->@* ) {
            next unless $fx->{type} eq 'call_idx';
            push @resolve, $fx;
        }
        if (@resolve) {
            my $out = '';
            my $pos = 0;
            my $at;
            for my $fixup (@resolve) {
                $at = $fixup->{offset};
                die "Wasm write_executable: call fixup out of range in $name" if $at < $pos || $at + 5 > length($body);
                $out .= substr( $body, $pos, $at - $pos );
                $out .= $self->_uleb(0);
                $pos = $at + 5;
            }
            $body = $out . substr( $body, $pos );
        }
        if ( ref $ret_valtype eq 'ARRAY' ) {
            $type_sec = pack( 'C', 0x60 ) . "\x00" . pack( 'C', scalar $ret_valtype->@* ) . pack( 'C*', $ret_valtype->@* );
        }
        elsif ( $ret_valtype eq 'void' ) {
            $type_sec = pack( 'C', 0x60 ) . "\x00\x00";
        }
        else {
            $type_sec = pack( 'C', 0x60 ) . "\x00\x01" . pack( 'C', $ret_valtype );
        }
        $type_sec = pack( 'C', 1 ) . $self->_uleb( length($type_sec) + 1 ) . $self->_uleb(1) . $type_sec;

        # Memory Section (ID 5)
        my $mem_sec = $self->_memory_section;

        # Global Section (ID 6)
        my $global_sec = $self->_global_section;

        # Function Section (ID 3)
        my $func_sec = $self->_uleb(1) . $self->_uleb($type_idx);
        $func_sec = pack( 'C', 3 ) . $self->_uleb( length($func_sec) ) . $func_sec;

        # Export Section (ID 7)
        my $export_sec = $self->_uleb(1) . $self->_uleb( length($name) ) . $name . pack( 'C', 0x00 ) . $self->_uleb($func_idx);
        $export_sec = pack( 'C', 7 ) . $self->_uleb( length($export_sec) ) . $export_sec;

        # Code Section (ID 10)
        my $code_item = $self->_uleb( length($locals) + length($body) ) . $locals . $body;
        my $code_sec  = $self->_uleb(1) . $code_item;
        $code_sec = pack( 'C', 10 ) . $self->_uleb( length($code_sec) ) . $code_sec;
        die 'Wasm code section too large' if length($code_sec) > 268435456;
        sysopen my $fh, $output_file, O_WRONLY | O_CREAT | O_TRUNC or die $!;
        binmode $fh;
        print $fh "\0asm\x01\x00\x00\x00";
        print $fh $type_sec, $func_sec, $mem_sec, $global_sec, $export_sec, $code_sec;
        close $fh;
    }

    # Unsigned LEB128 encoding: emit 7-bit chunks with continuation bit 0x80, MSB last. Used for WASM section sizes,
    # function indices, and memory limits.
    method _uleb ($v) {
        my $out = '';
        do {
            my $byte = $v & 0x7F;
            $v >>= 7;
            $byte |= 0x80 if $v;
            $out .= pack( 'C', $byte );
        } while ($v);
        return $out;
    }

    # Signed LEB128: the same 7-bit groups, but the last one carries the sign, so a value whose top group has bit 0x40
    # set needs an extra group the unsigned form would not spend. `i32.const`/`i64.const` take this encoding.
    method _sleb ($v) {
        my $out = '';
        while (1) {
            my $byte = $v & 0x7F;
            $v >>= 7;
            my $done = ( $v == 0 && !( $byte & 0x40 ) ) || ( $v == -1 && ( $byte & 0x40 ) );
            $byte |= 0x80 unless $done;
            $out .= pack( 'C', $byte );
            last if $done;
        }
        return $out;
    }
} 1;
