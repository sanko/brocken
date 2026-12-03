use v5.42;
use feature qw[class];
no warnings qw[portable experimental::class experimental::builtin];
class Brocken::Jenny::Linker::PE v0.0.1 : isa(Brocken::Jenny::Linker) {
    use Brocken::Katsuro::Platform;
    use Fcntl qw[O_WRONLY O_CREAT O_EXCL O_TRUNC O_RDWR];
    my %X64_UNWIND_REG = ( rax => 0, rcx => 1, rdx => 2, rbx => 3, rsp => 4, rbp => 5, rsi => 6, rdi => 7, map { ( "r$_" => $_ ) } 8 .. 15 );

    # Build one UNWIND_INFO record from a codegen frame descriptor. Frames with no protected regions keep flags at zero,
    # which preserves the SJLJ-era shape-only records used by runtime helpers and hand-built blobs. Native EH frames pass
    # EHANDLER/UHANDLER flags plus the __seh_handler RVA and a BKSH scope table; Windows appends HandlerData directly
    # after the handler RVA word and exposes it to the language handler as DISPATCHER_CONTEXT.HandlerData.
    method _build_x64_unwind ( $frame, $prolog_end, $alloc_end, $alloc_ops = undef, $opts = {} ) {
        my @codes;
        for my $saved ( ( $frame->{saved_regs} // [] )->@* ) {
            my $reg = $X64_UNWIND_REG{ $saved->{reg} };
            next unless defined $reg;
            if ( $saved->{reg} eq 'rbp' && ( $saved->{at} // 0 ) == 1 ) {
                push @codes, [ 1, 0, 5 ];    # UWOP_PUSH_NONVOL rbp
                next;
            }
            my $off = $saved->{stack_offset};
            next unless defined $off && $off >= 0 && $off % 8 == 0;
            my $scaled = int( $off / 8 );
            if ( $scaled < 0x10000 ) {
                push @codes, [ $saved->{at} // 0, 4, $reg, $scaled ];    # UWOP_SAVE_NONVOL
            }
            else {
                push @codes, [ $saved->{at} // 0, 5, $reg, $off & 0xFFFF, ( $off >> 16 ) & 0xFFFF ];
            }
        }
        my @allocs = $alloc_ops ? $alloc_ops->@* : ( [ $alloc_end // $prolog_end, $frame->{frame_size} // 0 ] );
        for my $alloc (@allocs) {
            my ( $offset, $size ) = @$alloc;
            next unless $size > 0;
            if ( $size <= 128 && $size % 8 == 0 ) {
                push @codes, [ $offset, 2, ( $size / 8 ) - 1 ];          # UWOP_ALLOC_SMALL
            }
            elsif ( $size <= 512 * 1024 - 8 ) {
                push @codes, [ $offset, 1, 0, int( $size / 8 ) ];        # UWOP_ALLOC_LARGE, scaled
            }
            else {
                push @codes, [ $offset, 1, 1, $size & 0xFFFF, ( $size >> 16 ) & 0xFFFF ];
            }
        }

        # rbp is pushed and restored, but it is deliberately not declared as a Windows frame register: the generated
        # prologue sets it before allocating the fixed frame, so describing the saves as RSP-relative keeps their
        # offsets aligned with the actual `mov [rsp+off], reg` instructions and avoids the frame-register encoding
        # limit for large frames.
        @codes = sort { $b->[0] <=> $a->[0] || $a->[1] <=> $b->[1] } @codes;
        my @slots;
        for my $c (@codes) {
            push @slots, pack( 'CC', $c->[0], $c->[1] | ( $c->[2] << 4 ) );
            if ( $c->[1] == 4 || $c->[1] == 1 && $c->[2] == 0 ) {
                push @slots, pack( 'v', $c->[3] );
            }
            elsif ( $c->[1] == 5 || $c->[1] == 1 && $c->[2] == 1 ) {
                push @slots, pack( 'v', $c->[3] ), pack( 'v', $c->[4] );
            }
        }
        my $code_slot_count = scalar @slots;
        push @slots, pack( 'v', 0 ) if @slots % 2;
        my $flags  = $opts->{flags} // 0;
        my $record = pack( 'CCCC', 1 | ( $flags << 3 ), $prolog_end, $code_slot_count, 0 ) . join( '', @slots );
        $record .= "\0" x ( ( 4 - length($record) % 4 ) % 4 );
        if ( $flags & 0x03 ) {
            $opts->{handler_patch_offset} = length($record);
            $record .= pack( 'V', $opts->{handler_rva} // 0 );
            $record .= $opts->{handler_data} // '';
        }
        $record .= "\0" x ( ( 4 - length($record) % 4 ) % 4 );
        return $record;
    }

    # Private language-handler data consumed by Brocken::Runtime::__seh_handler. Fields are image RVAs, not absolute
    # addresses, so ASLR does not need base relocations for the table. The 32-byte stride and inner-first region order
    # match the ELF personality's site search.
    method _build_x64_handler_data ( $regions, $fn_rva, $handler_label = undef ) {
        my $sites = '';
        for my $region ( $regions->@* ) {
            my $action = $region->{has_catch} ? 1 : ( $region->{has_finally} ? 2 : 0 );
            next unless $action;
            for my $range ( $region->{ranges}->@* ) {
                $sites .= pack( 'V8',
                    $fn_rva + $range->{start},
                    $fn_rva + $range->{end},
                    $fn_rva + ( $region->{landing} // 0 ),
                    $action,
                    $region->{frame_size} // 0,
                    $region->{cs_base}    // 0,
                    $region->{cs_shift}   // 0,
                    $region->{cs_mask}    // 0 );
            }
        }
        return '' unless length $sites;
        return pack( 'V2', 0x424B5348, length($sites) / 32 ) . $sites;
    }

    method write_executable ( $output_file, $code_data, $platform, $passed_argument = undef, $debug_bytes = undef ) {

        # Ensure $platform is normalized into a platform object if a raw string is passed
        $platform = Brocken::Katsuro::Platform::parse($platform) unless ref $platform;

        # Multi-function support: if $code_data is an arrayref of {name, bytes, fixups}, concatenate all blobs, compute
        # function offsets, and track external fixups.
        my @func_fixups;
        my %func_offsets;
        my $code_bytes;
        if ( ref $code_data eq 'ARRAY' ) {
            my @blobs;
            my $offset = 0;
            for my $fd ( $code_data->@* ) {
                $func_offsets{ $fd->{name} } = $offset;
                push @blobs, $fd->{bytes};
                for my $fixup ( $fd->{fixups}->@* ) {
                    push @func_fixups, { %$fixup, base_offset => $offset };
                }
                $offset += length( $fd->{bytes} );
            }
            $code_bytes = join( '', @blobs );
            for my $name ( $self->exported_funcs->@* ) {
                $self->labels->{"E_$name"} //= $func_offsets{$name};
            }
        }
        else {
            $code_bytes = $code_data;
        }
        my $full_code                = ref $code_bytes eq 'HASH' ? $code_bytes->{binary}                        : $code_bytes;
        my $writable_off             = ref $code_bytes eq 'HASH' ? ( $code_bytes->{writable_data_offset} // 0 ) : 0;
        my $text_raw                 = $writable_off             ? substr( $full_code, 0, $writable_off )       : $full_code;
        my $data_bytes               = $writable_off             ? substr( $full_code, $writable_off )          : '';
        my $text                     = $text_raw;
        my $entry_stub               = '';
        my $entry_last_resort_offset = 0;

        if ( $self->type eq 'exe' ) {
            if ( $platform->is_arm64 ) {
                builtin::load_module 'Brocken::Jenny::Codegen::ARM64::Inst';

                # Windows ARM64 Entry Stub with heap:
                # Layout (36 bytes total):
                #   0:  sub sp, sp, #0x100000   (1 MB heap allocation)
                #   4:  mov x0, sp               (heap base in x0, first param)
                #   8:  stp x29, x30, [sp, #-16]!
                #  12:  mov x29, sp
                #  16:  bl _BROCKEN_ENTRY
                #  20:  ldp x29, x30, [sp], #16  (restore frame)
                #  24:  add sp, sp, #0x100000    (deallocate heap)
                #  28:  uxtb w0, w0              (truncate exit code to 8 bits)
                #  32:  ret
                my $bl = Brocken::Jenny::Codegen::ARM64::Inst::bl( 20 + ( $func_offsets{_BROCKEN_ENTRY} // 0 ) );
                $entry_stub = pack( 'V', 0xD14403FF )                                                   # sub sp, sp, #0x100000
                    . pack( 'V', 0x910003E0 )                                                           # mov x0, sp
                    . pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::stp_pre( 29, 30, 31, -16 ) ) .
                    pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::add_imm( 29, 31, 0 ) ) .
                    pack( 'V', $bl ) .
                    pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::ldp_post( 29, 30, 31, 16 ) ) .
                    pack( 'V', 0x914403FF )                                                             # add sp, sp, #0x100000
                    . pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::uxtb( 0, 0 ) ) . pack 'V', Brocken::Jenny::Codegen::ARM64::Inst::ret();
            }
            else {
                # Windows x86_64 Entry Stub with heap:
                # Layout (35 bytes total, functions start at offset 35):
                #   0:  sub rsp, HEAP_SIZE    (1 MB heap allocation)
                #   7:  mov rcx, rsp           (heap base in rcx, harmless if main takes no args)
                #  10:  sub rsp, 40            (shadow space for main)
                #  14:  call main             (disp32 = 16, i.e. RIP+19+16 = offset 35)
                #  19:  add rsp, 40            (remove shadow space)
                #  23:  add rsp, HEAP_SIZE
                #  30:  movzx eax, al
                #  33:  ret
                #  34:  ret                    (SEH last-resort landing, EAX already set by the handler)
                my $HEAP_SIZE = 1048576;
                $entry_stub = pack( 'C3 V', 0x48, 0x81, 0xEC, $HEAP_SIZE );                          # sub rsp, HEAP_SIZE
                $entry_stub .= pack( 'C3',   0x48, 0x89, 0xE1 );                                     # mov rcx, rsp
                $entry_stub .= pack( 'C4',   0x48, 0x83, 0xEC, 0x28 );                               # sub rsp, 40
                $entry_stub .= pack( 'C V',  0xE8, 16 + ( $func_offsets{_BROCKEN_ENTRY} // 0 ) );    # call main
                $entry_stub .= pack( 'C4',   0x48, 0x83, 0xC4, 0x28 );                               # add rsp, 40
                $entry_stub .= pack( 'C3 V', 0x48, 0x81, 0xC4, $HEAP_SIZE );                         # add rsp, HEAP_SIZE
                $entry_stub .= pack( 'C3',   0x0F, 0xB6, 0xC0 );                                     # movzx eax, al
                $entry_stub .= pack( 'C',    0xC3 );                                                 # ret

                # SEH's last-resort landing: the BKTR handler sets EAX=255 and resumes here with the entry frame unwound.
                $entry_last_resort_offset = length($entry_stub);
                $entry_stub .= pack( 'C', 0xC3 );                                                    # ret
            }
            $text = $entry_stub . $text_raw;
        }

        # Snapshot text before stubs for exports (edata RVA), then compute exports
        my $text_bytes = $text;
        my $text_size  = length($text);
        my $entry_size = $self->type eq 'exe' ? length($entry_stub) : 0;
        if ( ref $code_data eq 'ARRAY' ) {
            my ( @ranges, @lines );
            for my $fd ( $code_data->@* ) {
                my $fstart = $entry_size + $func_offsets{ $fd->{name} };
                my $flen   = length( $fd->{bytes} );
                push @ranges, { name => $fd->{name}, start => $fstart, end => $fstart + $flen };
                for my $loc ( ( $fd->{line_locs} // [] )->@* ) {
                    push @lines, { offset => $fstart + $loc->{offset}, file => $loc->{file}, line => $loc->{line}, col => $loc->{col} };
                }
            }
            $self->set_func_ranges( \@ranges );
            $self->set_line_entries( \@lines );
            $self->set_anchor_offset(
                exists $func_offsets{'Brocken::Runtime::_bt_anchor'} ? $entry_size + $func_offsets{'Brocken::Runtime::_bt_anchor'} : 0 );
        }
        my $has_data       = length($data_bytes) > 0;
        my $has_rodata     = scalar( keys $self->rodata->%* ) > 0;
        my $rodata_bytes   = $has_rodata ? join( '', map { $self->rodata->{$_} } sort keys $self->rodata->%* ) : '';
        my $debug_sections = $self->debug_data;
        my $has_debug   = ( $self->debug_level >= 1 ) && ( ( defined $debug_bytes && length($debug_bytes) > 0 ) || ( keys $debug_sections->%* ) > 0 );
        my $has_reloc   = 1;
        my $has_exports = ( ref $self->exported_funcs eq 'ARRAY' && scalar( @{ $self->exported_funcs } ) > 0 ) ? 1 : 0;
        my $edata_bytes = '';
        my $edata_rva   = 0;
        my @sorted_exports = ();
        my $brk_sym_size   = $self->brk_sym_size()  || 4;
        my $brk_line_size  = $self->brk_line_size() || 16;

        if ($has_exports) {
            my $text_rva = 0x1000;
            my $data_rva = 0x1000 + ( ( length($text_bytes) + 4095 ) & ~4095 );
            $data_rva += ( length($rodata_bytes) + 4095 ) & ~4095 if $has_rodata;
            $data_rva += ( $brk_sym_size + 4095 ) & ~4095;
            $data_rva += ( $brk_line_size + 4095 ) & ~4095;
            $edata_rva = $data_rva;
            $edata_rva += ( ( length($data_bytes) + 4095 ) & ~4095 ) if $has_data;
            $edata_bytes = "\x00" x 40;
            require File::Basename;
            my $dll_name     = File::Basename::basename($output_file);
            my $dll_name_off = length($edata_bytes);
            $edata_bytes .= $dll_name . "\0";
            @sorted_exports = sort @{ $self->exported_funcs };
            my %name_offsets;

            for my $name (@sorted_exports) {
                $name_offsets{$name} = length($edata_bytes);
                $edata_bytes .= $name . "\0";
            }
            my $eat_off = length($edata_bytes);
            for my $name (@sorted_exports) {
                my $label_val = $self->labels->{"E_$name"} // $self->labels->{$name} // 0;
                my $func_rva  = $text_rva + $label_val;
                $edata_bytes .= pack( 'V', $func_rva );
            }
            my $enpt_off = length($edata_bytes);
            for my $name (@sorted_exports) {
                my $name_rva = $edata_rva + $name_offsets{$name};
                $edata_bytes .= pack( 'V', $name_rva );
            }
            my $eot_off = length($edata_bytes);
            my $idx     = 0;
            for my $name (@sorted_exports) {
                $edata_bytes .= pack( 'v', $idx++ );
            }
            $edata_bytes .= "\x00" x 4;
            my $timestamp        = $self->effective_timestamp();
            my $export_dir_table = pack( 'V2 v2 V7',
                0, $timestamp, 0, 0, $edata_rva + $dll_name_off,
                1, scalar(@sorted_exports), scalar(@sorted_exports),
                $edata_rva + $eat_off,
                $edata_rva + $enpt_off,
                $edata_rva + $eot_off );
            substr( $edata_bytes, 0, 40, $export_dir_table );
        }

        # Pre-scan fixups to discover extern functions not defined in compiled code. An Affix library routes a symbol
        # to its DLL; untagged runtime symbols keep the historical name-based routing below.
        my @extern_funcs;
        my %extern_library;
        for my $ff (@func_fixups) {
            next if $ff->{type} eq 'lea_rodata_rel32' || $ff->{type} eq 'lea_rodata_adr';
            next if exists $func_offsets{ $ff->{target} };
            my $name    = $ff->{target};
            my $library = $ff->{library};
            if ( defined $library && exists $extern_library{$name} && $extern_library{$name} ne $library ) {
                die "write_executable: conflicting foreign libraries for '$name'";
            }
            $extern_library{$name} = $library if defined $library;
            push @extern_funcs, $name unless grep { $_ eq $name } @extern_funcs;
        }

        # Generate inline setjmp/longjmp stubs (skip libc import)
        my %sjlj_stubs;
        if ( $platform->is_x64 && grep { $_ eq 'setjmp' || $_ eq 'longjmp' } @extern_funcs ) {
            my $stub_base = length($text);
            if ( grep { $_ eq 'setjmp' } @extern_funcs ) {

                # setjmp(buf): save callee-saved regs, return 0
                # All [rcx+disp8] stores use mod=01 for correct encoding
                # 48 89 59 00       mov [rcx+0x00], rbx
                # 48 89 69 08       mov [rcx+0x08], rbp
                # 48 89 79 10       mov [rcx+0x10], rdi
                # 48 89 71 18       mov [rcx+0x18], rsi
                # 4C 89 61 20       mov [rcx+0x20], r12
                # 4C 89 69 28       mov [rcx+0x28], r13
                # 4C 89 71 30       mov [rcx+0x30], r14
                # 4C 89 79 38       mov [rcx+0x38], r15
                # 48 89 E0          mov rax, rsp
                # 48 89 41 40       mov [rcx+0x40], rax
                # 48 8B 04 24       mov rax, [rsp]
                # 48 89 41 48       mov [rcx+0x48], rax
                # 31 C0             xor eax, eax
                # C3                ret
                $text .= pack( 'C4', 0x48, 0x89, 0x59, 0x00 );
                $text .= pack( 'C4', 0x48, 0x89, 0x69, 0x08 );
                $text .= pack( 'C4', 0x48, 0x89, 0x79, 0x10 );
                $text .= pack( 'C4', 0x48, 0x89, 0x71, 0x18 );
                $text .= pack( 'C4', 0x4C, 0x89, 0x61, 0x20 );
                $text .= pack( 'C4', 0x4C, 0x89, 0x69, 0x28 );
                $text .= pack( 'C4', 0x4C, 0x89, 0x71, 0x30 );
                $text .= pack( 'C4', 0x4C, 0x89, 0x79, 0x38 );
                $text .= pack( 'C3', 0x48, 0x89, 0xE0 );
                $text .= pack( 'C4', 0x48, 0x89, 0x41, 0x40 );
                $text .= pack( 'C4', 0x48, 0x8B, 0x04, 0x24 );
                $text .= pack( 'C4', 0x48, 0x89, 0x41, 0x48 );
                $text .= pack( 'C2', 0x31, 0xC0 );
                $text .= pack( 'C',  0xC3 );
                $sjlj_stubs{setjmp} = $stub_base;
                $stub_base = length($text);
            }
            if ( grep { $_ eq 'longjmp' } @extern_funcs ) {

                # longjmp(buf, val): restore regs, jump to saved ret addr
                # 4C 8B 41 48       mov r8, [rcx+0x48]    (return addr)
                # 48 8B 19          mov rbx, [rcx+0x00]
                # 48 8B 69 08       mov rbp, [rcx+0x08]
                # 48 8B 79 10       mov rdi, [rcx+0x10]
                # 48 8B 71 18       mov rsi, [rcx+0x18]
                # 4C 8B 61 20       mov r12, [rcx+0x20]
                # 4C 8B 69 28       mov r13, [rcx+0x28]
                # 4C 8B 71 30       mov r14, [rcx+0x30]
                # 4C 8B 79 38       mov r15, [rcx+0x38]
                # 48 8B 41 40       mov rax, [rcx+0x40]   (saved rsp)
                # 48 89 C4          mov rsp, rax
                # 48 83 C4 08       add rsp, 8            (skip the consumed return-addr slot,
                #                                          restoring the caller's body rsp)
                # 48 89 D0          mov rax, rdx           (return val)
                # 41 FF E0          jmp r8
                $text .= pack( 'C4', 0x4C, 0x8B, 0x41, 0x48 );
                $text .= pack( 'C3', 0x48, 0x8B, 0x19 );
                $text .= pack( 'C4', 0x48, 0x8B, 0x69, 0x08 );
                $text .= pack( 'C4', 0x48, 0x8B, 0x79, 0x10 );
                $text .= pack( 'C4', 0x48, 0x8B, 0x71, 0x18 );
                $text .= pack( 'C4', 0x4C, 0x8B, 0x61, 0x20 );
                $text .= pack( 'C4', 0x4C, 0x8B, 0x69, 0x28 );
                $text .= pack( 'C4', 0x4C, 0x8B, 0x71, 0x30 );
                $text .= pack( 'C4', 0x4C, 0x8B, 0x79, 0x38 );
                $text .= pack( 'C4', 0x48, 0x8B, 0x41, 0x40 );
                $text .= pack( 'C3', 0x48, 0x89, 0xC4 );
                $text .= pack( 'C4', 0x48, 0x83, 0xC4, 0x08 );
                $text .= pack( 'C3', 0x48, 0x89, 0xD0 );
                $text .= pack( 'C3', 0x41, 0xFF, 0xE0 );
                $sjlj_stubs{longjmp} = $stub_base;
            }

            # Register stub offsets (relative to code start, excluding entry stub)
            for my $name ( keys %sjlj_stubs ) {
                $func_offsets{$name} = $sjlj_stubs{$name} - $entry_size;
            }
            @extern_funcs = grep { $_ ne 'setjmp' && $_ ne 'longjmp' } @extern_funcs;
        }
        elsif ( $platform->is_arm64 && grep { $_ eq 'setjmp' || $_ eq 'longjmp' } @extern_funcs ) {
            builtin::load_module 'Brocken::Jenny::Codegen::ARM64::Inst';
            my $stub_base = length($text);
            if ( grep { $_ eq 'setjmp' } @extern_funcs ) {

                # setjmp(buf): save x19-x30 + SP, return 0
                # x0 = jmp_buf pointer (Windows ARM64 ABI: x0 = first arg)
                for my $i ( 0 .. 11 ) {
                    my $reg = $i < 10 ? 19 + $i : ( $i == 10 ? 29 : 30 );
                    $text .= pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::str_64( $reg, 0, $i * 8 ) );
                }
                $text .= pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::add_imm( 1, 31, 0 ) );    # mov x1, sp
                $text .= pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::str_64( 1, 0, 96 ) );     # str x1, [x0, #96]
                $text .= pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::movz_64( 0, 0 ) );        # mov x0, #0
                $text .= pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::ret() );                  # ret
                $sjlj_stubs{setjmp} = $stub_base;
                $stub_base = length($text);
            }
            if ( grep { $_ eq 'longjmp' } @extern_funcs ) {

                # longjmp(buf, val): restore x19-x30 + SP, jump to saved LR
                # x0 = buf, x1 = return value
                $text .= pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::ldr_64( 2, 0, 96 ) );     # ldr x2, [x0, #96]  (saved SP)
                $text .= pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::add_imm( 31, 2, 0 ) );    # mov sp, x2
                for my $i ( reverse( 0 .. 11 ) ) {
                    my $reg = $i < 10 ? 19 + $i : ( $i == 10 ? 29 : 30 );
                    $text .= pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::ldr_64( $reg, 0, $i * 8 ) );
                }
                $text .= pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::mov_64( 0, 1 ) );         # mov x0, x1  (return val)
                $text .= pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::ret() );                  # ret (jumps to saved LR)
                $sjlj_stubs{longjmp} = $stub_base;
            }

            # Register stub offsets (relative to code start, excluding entry stub)
            for my $name ( keys %sjlj_stubs ) {
                $func_offsets{$name} = $sjlj_stubs{$name} - $entry_size;
            }
            @extern_funcs = grep { $_ ne 'setjmp' && $_ ne 'longjmp' } @extern_funcs;
        }

        # Generate import stubs for undefined external functions
        my @kernel32_imports = qw(CreateThread WaitForSingleObject CloseHandle SetThreadAffinityMask GetExitCodeThread
            GetCurrentThreadId GetCurrentProcessId Sleep VirtualAlloc VirtualFree RaiseException RtlUnwindEx
            AcquireSRWLockExclusive ReleaseSRWLockExclusive AcquireSRWLockShared ReleaseSRWLockShared
            InitializeConditionVariable SleepConditionVariableSRW WakeConditionVariable WakeAllConditionVariable
            InitializeSynchronizationBarrier EnterSynchronizationBarrier);
        my %kernel32_imports = map { $_ => 1 } @kernel32_imports;

        # The IR names a CRT call the way a POSIX linker sees it, and this table spells the few that msvcrt exposes
        # under a leading underscore. The stdio `fopen` family is deliberately absent: msvcrt's unprefixed `fopen`
        # cannot be relied on in every Windows image, so Brocken file handles use the `_open`/`_write`/`_close` fd
        # family instead. The standard C names Brocken also emits -- puts, strlen, sprintf, strcmp, strtod,
        # fflush, exit -- are exported unprefixed and so are absent here. The English name stays the fixup target;
        # only the hint/name entry the loader resolves is rewritten.
        my %msvcrt_import_alias = ( write => '_write', read => '_read', open => '_open', close => '_close' );
        my %import_names;
        my ( %dll_lists, %dll_names );
        my $route_tag = sub ( $name, $library ) {
            if ( defined $library ) {
                return 'kernel32' if $library eq 'kernel32' || $library eq 'kernel32.dll';
                return $library   if $library =~ /\A[A-Za-z0-9_.-]+\.dll\z/i;
                die "write_executable: unsupported foreign library '$library' for PE target" unless $library eq 'libc' || $library eq 'libm';
            }
            return $kernel32_imports{$name} ? 'kernel32' : 'msvcrt';
        };
        my $add_import = sub ( $tag, $dll_name, $fn ) {
            die "write_executable: import symbol '$fn' contains a NUL byte" if $fn =~ /\0/;
            $dll_names{$tag} = $dll_name;
            $dll_lists{$tag} //= {};
            $dll_lists{$tag}{$fn} = 1;
            $import_names{$fn} = 1;
        };
        for my $name (@extern_funcs) {
            my $tag      = $route_tag->( $name, $extern_library{$name} );
            my $dll_name = $tag eq 'kernel32' ? 'kernel32.dll' : $tag eq 'msvcrt' ? 'msvcrt.dll' : $tag;
            $add_import->( $tag, $dll_name, $name );
        }
        my @import_list = sort keys %import_names;
        my @dll_tags    = grep { $dll_lists{$_} && keys %{ $dll_lists{$_} } }
            ( 'kernel32', 'msvcrt', grep { $_ ne 'kernel32' && $_ ne 'msvcrt' } sort keys %dll_lists );
        my @k32_list        = sort keys %{ $dll_lists{kernel32} // {} };
        my @mscrt_list      = sort keys %{ $dll_lists{msvcrt}   // {} };
        my @dll_descriptors = map { [ $_, [ sort keys %{ $dll_lists{$_} } ], $dll_names{$_} . "\0\0" ] } @dll_tags;
        my $has_idata       = scalar @import_list > 0;
        my $idata_bytes     = '';
        my $idata_rva       = 0;

        # Pre-compute idata RVA (text + preceding sections, page-aligned) Account for import stubs that will be appended
        # to .text during fixup resolution
        my $import_stub_overhead = 0;
        if ( $platform->is_arm64 ) {
            $import_stub_overhead = scalar(@import_list) * 12;    # ADRP + LDR + BR (4 bytes each)
        }
        elsif ( $platform->is_x64 ) {
            $import_stub_overhead = scalar(@import_list) * 6;     # JMP [rip+disp32]
        }
        my $final_text_size    = length($text) + $import_stub_overhead;
        my $rdata_rva_fixed    = 0x1000 + ( ( $final_text_size + 4095 ) & ~4095 );
        my $brk_sym_rva_fixed  = $rdata_rva_fixed + ( $has_rodata ? ( ( length($rodata_bytes) + 4095 ) & ~4095 ) : 0 );
        my $brk_line_rva_fixed = $brk_sym_rva_fixed + ( ( $brk_sym_size + 4095 ) & ~4095 );
        $idata_rva = $brk_line_rva_fixed + ( ( $brk_line_size + 4095 ) & ~4095 );
        $idata_rva += ( length($data_bytes) + 4095 ) & ~4095  if length($data_bytes) > 0;
        $idata_rva += ( length($edata_bytes) + 4095 ) & ~4095 if $has_exports;
        my %iat_base_by_tag;    # dll tag => name => IAT RVA entry, so two DLLs may export the same symbol

        if ($has_idata) {
            my $desc_size = 20;
            my $num_idlls = scalar @dll_descriptors;
            my $idir_size = $num_idlls * $desc_size + $desc_size;    # descriptors + null terminator
            my $payload_off = ( $idir_size + 7 ) & ~7;               # 8-align every ILT
            my $payload_base = $idata_rva + $payload_off;
            my $idir      = '';
            my $dll_data  = '';
            my @iat_blobs;
            my @dll_payloads;

            # Pass 1: build DLL payload (ILT + names + hint/name entries) and IAT blobs. The descriptors cannot be built
            # yet: FirstThunk points into the IAT, which sits after every DLL's payload, so its RVA is only known once all
            # payloads have been laid out. Computing it here made a second DLL's IAT overlap the first DLL's hint/name
            # table, which the Windows loader then corrupted while binding imports. Both the ILTs and the IAT must be
            # 8-byte aligned: the ARM64 import stub loads an IAT slot with `ldr x16, [x16, #imm12]`, whose immediate is
            # scaled by 8, so an unaligned table silently reads the wrong address.
            for my $dll (@dll_descriptors) {
                my ( $tag, $list, $dll_name ) = @$dll;
                next unless @$list;
                $dll_data .= "\0" x ( ( 8 - length($dll_data) % 8 ) % 8 );
                my $ilt_off         = length($dll_data);
                my $dll_name_off    = $ilt_off + ( 8 * ( scalar( $list->@* ) + 1 ) );
                my $hnt_off         = $dll_name_off + length($dll_name);
                my $current_hnt_rva = $payload_base + $hnt_off;
                my ( $ilt_bytes, $hnt_bytes, $iat_bytes ) = ( '', '', '' );

                for my $fn ( $list->@* ) {
                    my $imported = $tag eq 'msvcrt' ? ( $msvcrt_import_alias{$fn} // $fn ) : $fn;
                    my $entry    = pack( 'v', 0 ) . $imported . "\0";
                    $entry     .= "\0" if length($entry) % 2;
                    $ilt_bytes .= pack( 'Q<', $current_hnt_rva );
                    $iat_bytes .= pack( 'Q<', $current_hnt_rva );
                    $hnt_bytes .= $entry;
                    $current_hnt_rva += length($entry);
                }
                $ilt_bytes .= pack( 'Q<', 0 );
                $iat_bytes .= pack( 'Q<', 0 );
                my $payload = $ilt_bytes . $dll_name . $hnt_bytes;
                push @dll_payloads,
                    {
                    tag         => $tag,
                    list        => $list,
                    ilt_off     => $ilt_off,
                    name_off    => $dll_name_off,
                    payload     => $payload,
                    iat_bytes   => $iat_bytes,
                    payload_rva => $payload_base
                    };
                $dll_data .= $payload;
            }

            # Pass 2: the IAT starts after all DLL payloads; each DLL gets its own contiguous slice of it.
            my $iat_off = ( $payload_off + length($dll_data) + 7 ) & ~7;
            my $iat_rva = $idata_rva + $iat_off;
            for my $payload (@dll_payloads) {
                my $desc = pack( 'V', $payload->{payload_rva} + $payload->{ilt_off} ) .    # OriginalFirstThunk (ILT)
                    pack( 'V', 0 ) .                                                       # TimeDateStamp
                    pack( 'V', 0 ) .                                                       # ForwarderChain
                    pack( 'V', $payload->{payload_rva} + $payload->{name_off} ) .          # Name
                    pack( 'V', $iat_rva );                                                 # FirstThunk (IAT)
                $idir .= $desc;
                push @iat_blobs, $payload->{iat_bytes};
                for my $i ( 0 .. $#{ $payload->{list} } ) {
                    my $fn  = $payload->{list}[$i];
                    my $rva = $iat_rva + $i * 8;
                    $iat_base_by_tag{ $payload->{tag} }{$fn} = $rva;
                }
                $iat_rva += length( $payload->{iat_bytes} );
            }
            $idir .= "\x00" x $desc_size;    # null terminator
            $idata_bytes = $idir . ( "\x00" x ( $payload_off - $idir_size ) ) . $dll_data
                . ( "\x00" x ( $iat_off - $payload_off - length($dll_data) ) ) . join( '', @iat_blobs );
        }

        # Resolve cross-function call fixups at link time, with import stubs
        my $stubs_rva_start;
        for my $ff (@func_fixups) {
            my $src_pos = $entry_size + $ff->{base_offset} + $ff->{offset};
            die "fixup offset $src_pos out of bounds" if $src_pos + 4 > length($text);

            # rodata-relocated fixups are resolved first (no function target needed)
            if ( $ff->{type} eq 'lea_rodata_rel32' || $ff->{type} eq 'lea_rodata_adr' ) {
                my $target_rva;
                if ( $ff->{target} eq '__brk_sym_table' ) {
                    $target_rva = $brk_sym_rva_fixed;
                }
                elsif ( $ff->{target} eq '__brk_line_table' ) {
                    $target_rva = $brk_line_rva_fixed;
                }
                else {
                    my $label_off = 0;
                    for my $key ( sort keys $self->rodata->%* ) {
                        last if $key eq $ff->{target};
                        $label_off += length( $self->rodata->{$key} );
                    }
                    $target_rva = $rdata_rva_fixed + $label_off;
                }
                my $src_rva = 0x1000 + $src_pos;
                if ( $ff->{type} eq 'lea_rodata_rel32' ) {
                    my $rel = $target_rva - ( $src_rva + 4 );
                    substr( $text, $src_pos, 4, pack( 'V', $rel & 0xFFFFFFFF ) );
                }
                else {
                    my $rel  = $target_rva - $src_rva;
                    my $word = unpack( 'V', substr( $text, $src_pos, 4 ) );
                    my $rd   = $word & 0x1F;
                    my $lo   = $rel & 3;
                    my $hi   = ( $rel >> 2 ) & 0x7FFFF;
                    $word = 0x10000000 | ( $lo << 29 ) | ( $hi << 5 ) | $rd;
                    substr( $text, $src_pos, 4, pack( 'V', $word ) );
                }
                next;
            }
            my $target_off = $func_offsets{ $ff->{target} };
            my $imp_tag    = $route_tag->( $ff->{target}, $ff->{library} );
            if ( !defined $target_off && exists $iat_base_by_tag{$imp_tag}{ $ff->{target} } ) {
                my $stub_ofs      = length($text);
                my $text_rva      = 0x1000;
                my $iat_entry_rva = $iat_base_by_tag{$imp_tag}{ $ff->{target} };
                $stubs_rva_start //= $text_rva + $stub_ofs;
                if ( $platform->is_x64 ) {
                    my $disp32 = $iat_entry_rva - ( $text_rva + $stub_ofs + 6 );
                    $text .= pack( 'CC l<', 0xFF, 0x25, $disp32 );
                }
                elsif ( $platform->is_arm64 ) {
                    builtin::load_module 'Brocken::Jenny::Codegen::ARM64::Inst';
                    $text .= pack(
                        'V3',
                        Brocken::Jenny::Codegen::ARM64::Inst::adrp(
                            Brocken::Jenny::Codegen::ARM64::Inst::X16(),
                            $iat_entry_rva, $text_rva + $stub_ofs
                        ),
                        Brocken::Jenny::Codegen::ARM64::Inst::ldr_64(
                            Brocken::Jenny::Codegen::ARM64::Inst::X16(),
                            Brocken::Jenny::Codegen::ARM64::Inst::X16(),
                            $iat_entry_rva & 0xFFF
                        ),
                        Brocken::Jenny::Codegen::ARM64::Inst::br( Brocken::Jenny::Codegen::ARM64::Inst::X16() )
                    );
                }
                $func_offsets{ $ff->{target} } = $stub_ofs - $entry_size;
                $target_off = $stub_ofs - $entry_size;
            }
            die "write_executable: undefined function '$ff->{target}'" unless defined $target_off;
            if ( $ff->{type} eq 'call_rel32' ) {
                my $rel = ( $entry_size + $target_off ) - ( $src_pos + 5 );
                substr( $text, $src_pos + 1, 4, pack( 'V', $rel & 0xFFFFFFFF ) );
            }
            elsif ( $ff->{type} eq 'jmp_func_rel32' ) {
                my $rel = ( $entry_size + $target_off ) - ( $src_pos + 5 );
                substr( $text, $src_pos + 1, 4, pack( 'V', $rel & 0xFFFFFFFF ) );
            }
            elsif ( $ff->{type} eq 'lea_rel32' ) {
                my $rel = ( $entry_size + $target_off ) - ( $src_pos + 4 );
                substr( $text, $src_pos, 4, pack( 'V', $rel & 0xFFFFFFFF ) );
            }
            elsif ( $ff->{type} eq 'call_bl' ) {
                my $rel  = ( $entry_size + $target_off ) - $src_pos;
                my $word = unpack( 'V', substr( $text, $src_pos, 4 ) );
                $word = ( $word & 0xFC000000 ) | ( ( $rel >> 2 ) & 0x3FFFFFF );
                substr( $text, $src_pos, 4, pack( 'V', $word ) );
            }
            elsif ( $ff->{type} eq 'call_jal' ) {
                my $rel  = ( $entry_size + $target_off ) - $src_pos;
                my $half = $rel >> 1;
                my $enc
                    = ( ( $half >> 19 ) & 1 ) << 31 | ( ( $half & 0x3FF ) << 21 ) | ( ( $half >> 10 ) & 1 ) << 20 | ( ( $half >> 11 ) & 0xFF ) << 12;
                my $word = unpack( 'V', substr( $text, $src_pos, 4 ) );
                $word = ( $word & 0x00000FFF ) | $enc;
                substr( $text, $src_pos, 4, pack( 'V', $word ) );
            }
            elsif ( $ff->{type} eq 'adr' ) {
                my $rel  = ( $entry_size + $target_off ) - $src_pos;
                my $word = unpack( 'V', substr( $text, $src_pos, 4 ) );
                my $rd   = $word & 0x1F;
                my $lo   = $rel & 3;
                my $hi   = ( $rel >> 2 ) & 0x7FFFF;
                $word = 0x10000000 | ( $lo << 29 ) | ( $hi << 5 ) | $rd;
                substr( $text, $src_pos, 4, pack( 'V', $word ) );
            }
            elsif ( $ff->{type} eq 'auipc_pcrel' ) {
                my $rel   = ( $entry_size + $target_off ) - $src_pos;
                my $auipc = unpack( 'V', substr( $text, $src_pos, 4 ) );
                my $rd    = ( $auipc >> 7 ) & 0x1F;
                my $hi    = ( ( $rel + 0x800 ) >> 12 ) & 0xFFFFF;
                $auipc = ( $hi << 12 ) | ( $rd << 7 ) | 0x17;
                substr( $text, $src_pos, 4, pack( 'V', $auipc ) );
                my $lo   = $rel & 0xFFF;
                my $addi = ( $lo << 20 ) | ( $rd << 15 ) | ( 0 << 12 ) | ( $rd << 7 ) | 0x13;
                substr( $text, $src_pos + 4, 4, pack( 'V', $addi ) );
            }
        }
        $text_bytes = $text;

        # .pdata section for ARM64 exception/unwind data (required on ARM64 Windows)
        my $pdata_bytes = '';
        my $has_pdata   = 0;
        if ( $platform->is_arm64 && !$ENV{BROCKEN_SKIP_PDATA} ) {
            my @pdata_entries;

            # Entry stub at RVA 0x1000 (stp x29,x30,[sp,#-16]! / mov x29,sp / bl / ldp / uxtb / ret)
            push @pdata_entries, { rva => 0x1000, size => length($entry_stub), frame_size => 16, num_saved_int => 0, is_entry => 1 }
                if $self->type eq 'exe' && length($entry_stub) > 0;
            if ( ref $code_data eq 'ARRAY' ) {
                for my $fd ( $code_data->@* ) {
                    next unless length( $fd->{bytes} ) > 0;
                    my $rva = 0x1000 + $entry_size + ( $func_offsets{ $fd->{name} } // 0 );
                    my $uw  = $fd->{unwind} // {};
                    push @pdata_entries,
                        {
                        rva           => $rva,
                        size          => length( $fd->{bytes} ),
                        frame_size    => $uw->{frame_size}    // 0,
                        num_saved_int => $uw->{num_saved_int} // 0,
                        is_entry      => 0
                        };
                }
            }
            elsif ( length($text_raw) > 0 ) {
                push @pdata_entries, { rva => 0x1000 + $entry_size, size => length($text_raw), frame_size => 0, num_saved_int => 0, is_entry => 0 };
            }
            if ( defined $stubs_rva_start ) {
                my $stubs_size = length($text_bytes) - ( $stubs_rva_start - 0x1000 );
                push @pdata_entries, { rva => $stubs_rva_start, size => $stubs_size, frame_size => 0, num_saved_int => 0, is_entry => 0 }
                    if $stubs_size > 0;
            }

            # Windows ARM64 PE requires .pdata to be strictly sorted by function start RVA
            @pdata_entries = sort { $a->{rva} <=> $b->{rva} } grep { $_->{size} > 0 } @pdata_entries;
            for my $e (@pdata_entries) {
                my $func_len = int( $e->{size} / 4 );      # Function length in 4-byte instructions
                $func_len = 0x7FF if $func_len > 0x7FF;    # 11-bit cap (8KB)
                my $frame_sz = int( ( $e->{frame_size} // 0 ) / 16 );
                $frame_sz = 0x1FF if $frame_sz > 0x1FF;    # 9-bit cap
                my $regi = $e->{num_saved_int} // 0;       # Non-volatile x19-x28 saved
                $regi = 0xF if $regi > 0xF;

                # CR: 3 = Chained frame (<x29, lr> saved), 0 = leaf unchained
                my $cr = ( $e->{is_entry} || ( $e->{frame_size} // 0 ) > 0 ) ? 3 : 0;

                # Official Microsoft ARM64 Packed Unwind Data Layout:
                #   Bits  0-1:  Flag = 1 (Packed Unwind Data)
                #   Bits  2-12: FunctionLength (11 bits)
                #   Bits 13-15: RegF = 0 (3 bits, d8-d15 saved)
                #   Bits 16-19: RegI (4 bits, x19-x28 saved)
                #   Bit     20: H = 0 (1 bit, homed parameters)
                #   Bits 21-22: CR (2 bits: 3=chained frame)
                #   Bits 23-31: FrameSize (9 bits, frame / 16)
                my $packed = ( 1 & 0x3 ) | ( ( $func_len & 0x7FF ) << 2 ) | ( ( 0 & 0x7 ) << 13 ) | ( ( $regi & 0xF ) << 16 ) | ( ( 0 & 0x1 ) << 20 )
                    | ( ( $cr & 0x3 ) << 21 ) | ( ( $frame_sz & 0x1FF ) << 23 );
                $pdata_bytes .= pack( 'V V', $e->{rva}, $packed );
            }
            $has_pdata = length($pdata_bytes) > 0;
        }

        # x64 uses 12-byte RUNTIME_FUNCTION entries that point at separate UNWIND_INFO records. The records are built
        # from the same frame descriptors that feed .eh_frame, so the two unwind formats cannot drift apart silently.
        my @x64_unwind_records;
        my @x64_pdata_entries;
        my @x64_record_offsets;
        my $xdata_bytes    = '';
        my $xdata_rva_base = 0;
        my $has_xdata      = 0;
        if ( $platform->is_x64 && !$ENV{BROCKEN_SKIP_PDATA} ) {
            my $native_seh      = $platform->format eq 'pe';
            my $handler_offset  = $func_offsets{'Brocken::Runtime::__seh_handler'};
            my $seh_handler_rva = defined($handler_offset) ? 0x1000 + $entry_size + $handler_offset : 0;
            if ( $self->type eq 'exe' && $entry_size > 0 ) {
                push @x64_pdata_entries, { rva => 0x1000, end => 0x1000 + $entry_size, record => scalar @x64_unwind_records };
                my $entry_opts = {};
                if ( $native_seh && $seh_handler_rva && $entry_last_resort_offset ) {
                    $entry_opts = {
                        flags        => 0x03,
                        handler_rva  => $seh_handler_rva,
                        handler_data => pack( 'V3', 0x424B5452, 0x1000 + $entry_last_resort_offset, 1048576 + 40 )
                    };
                }
                push @x64_unwind_records, $self->_build_x64_unwind( {}, 14, undef, [ [ 7, 1048576 ], [ 14, 40 ] ], $entry_opts );
            }
            if ( ref $code_data eq 'ARRAY' ) {
                for my $fd ( $code_data->@* ) {
                    next unless length( $fd->{bytes} ) > 0;
                    my $unwind = $fd->{unwind}    // {};
                    my $frame  = $unwind->{frame} // {};
                    my $fn_rva = 0x1000 + $entry_size + ( $func_offsets{ $fd->{name} } // 0 );
                    push @x64_pdata_entries, { rva => $fn_rva, end => $fn_rva + length( $fd->{bytes} ), record => scalar @x64_unwind_records };
                    my $opts    = {};
                    my $regions = $unwind->{regions} // [];
                    if ( $native_seh && @$regions ) {
                        die "PE/x64 native EH needs Brocken::Runtime::__seh_handler" unless $seh_handler_rva;
                        $opts
                            = { flags => 0x03, handler_rva => $seh_handler_rva, handler_data => $self->_build_x64_handler_data( $regions, $fn_rva ) };
                    }
                    push @x64_unwind_records, $self->_build_x64_unwind( $frame, $frame->{prolog_end} // 0, $frame->{alloc_end}, undef, $opts );
                }
            }
            @x64_pdata_entries = sort { $a->{rva} <=> $b->{rva} } @x64_pdata_entries;
            my $cursor = 0;
            for my $record (@x64_unwind_records) {
                push @x64_record_offsets, $cursor;
                $cursor += length($record);
            }
            $xdata_bytes = join( '', @x64_unwind_records );
            $has_pdata   = length($xdata_bytes) > 0 && @x64_pdata_entries > 0;
            $has_xdata   = $has_pdata;
        }

        # Layout sections
        my $has_brk_sym        = 1;
        my $has_brk_line       = 1;
        my $num_debug_sections = 0;
        my @debug_sec_names;
        my %debug_sec_data;
        if ($has_debug) {
            if ( keys $debug_sections->%* ) {
                @debug_sec_names    = sort keys $debug_sections->%*;
                $num_debug_sections = scalar @debug_sec_names;
                for my $name (@debug_sec_names) {
                    $debug_sec_data{$name} = $debug_sections->{$name};
                }
            }
            elsif ( defined $debug_bytes ) {
                $num_debug_sections         = 1;
                @debug_sec_names            = ('.debug_l');
                $debug_sec_data{'.debug_l'} = $debug_bytes;
            }
        }
        my $num_sections
            = 1 + ( $has_brk_sym ? 1 : 0 )
            + ( $has_brk_line ? 1 : 0 )
            + ( $has_rodata   ? 1 : 0 )
            + ( $has_data     ? 1 : 0 )
            + ( $has_exports  ? 1 : 0 )
            + ( $has_idata    ? 1 : 0 )
            + $has_reloc
            + $has_pdata
            + $has_xdata
            + $num_debug_sections;
        sysopen my $fh, $output_file, O_WRONLY | O_CREAT | O_TRUNC or die "Cannot open $output_file for writing: $!";
        binmode $fh;

        # DOS MZ Header (Exactly 64 bytes: a2=magic, v29=29 WORDS, V=e_lfanew) We explicitly use v29 and count-matched
        # repetition to avoid pack argument shifts.
        my $dos_header = pack( 'a2 v29 V',
            'MZ',   0x0090, 0x0003, 0x0000,          0x0004, 0x0000,      0xffff, 0x0000, 0x0100, 0x0000,
            0x0000, 0x0000, 0x0040, 0x0000, (0) x 4, 0,      0, (0) x 10, 0x00000080 );
        my $dos_stub     = ( "\x00" x 64 );
        my $pe_signature = "PE\x00\x00";

        # COFF File Header (Exactly 20 bytes)
        # Machine types: IMAGE_FILE_MACHINE_AMD64=0x8664, IMAGE_FILE_MACHINE_ARM64=0xAA64
        my $machine         = $platform->is_arm64 ? 0xAA64 : 0x8664;
        my $timestamp       = $self->effective_timestamp();
        my $section_table   = '';
        my $size_of_headers = ( 392 + ( $num_sections * 40 ) + 511 ) & ~511;
        my $sec_raw_ptr     = $size_of_headers;
        my $sec_rva         = 0x1000;

        # Section characteristics flags:
        #   0x60000020 = IMAGE_SCN_CNT_CODE | IMAGE_SCN_MEM_EXECUTE | IMAGE_SCN_MEM_READ
        #   0x40000040 = IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ
        #   0xC0000040 = IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ | IMAGE_SCN_MEM_WRITE
        #   0x42000040 = IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_DISCARDABLE | IMAGE_SCN_MEM_READ
        # .text section (Code)
        my $sec_raw_code_size = ( length($text_bytes) + 511 ) & ~511;
        $section_table .= pack( 'a8 V2 V2 V2 v2 V', ".text\x00\x00\x00", length($text_bytes), $sec_rva, $sec_raw_code_size, $sec_raw_ptr, 0, 0, 0, 0,
            0x60000020 );
        $sec_rva     += ( length($text_bytes) + 4095 ) & ~4095;
        $sec_raw_ptr += $sec_raw_code_size;

        # .rdata section (Read-only data)
        my $sec_raw_rodata_size = 0;
        if ($has_rodata) {
            $sec_raw_rodata_size = ( length($rodata_bytes) + 511 ) & ~511;
            $section_table .= pack( 'a8 V2 V2 V2 v2 V',
                ".rdata\x00\x00\x00", length($rodata_bytes), $sec_rva, $sec_raw_rodata_size, $sec_raw_ptr, 0, 0, 0, 0, 0x40000040 );
            $sec_rva     += ( length($rodata_bytes) + 4095 ) & ~4095;
            $sec_raw_ptr += $sec_raw_rodata_size;
        }

        # .brk_sym section (Native Backtrace Info)
        my $sec_raw_brk_sym_size = 0;
        if ($has_brk_sym) {
            $sec_raw_brk_sym_size = ( $brk_sym_size + 511 ) & ~511;
            $section_table
                .= pack( 'a8 V2 V2 V2 v2 V', ".brk_sym", $brk_sym_size, $sec_rva, $sec_raw_brk_sym_size, $sec_raw_ptr, 0, 0, 0, 0, 0x40000040 );
            $sec_rva     += ( $brk_sym_size + 4095 ) & ~4095;
            $sec_raw_ptr += $sec_raw_brk_sym_size;
        }

        # .brkline section (Native Backtrace Line Table)
        my $sec_raw_brk_line_size = 0;
        if ($has_brk_line) {
            $sec_raw_brk_line_size = ( $brk_line_size + 511 ) & ~511;
            $section_table
                .= pack( 'a8 V2 V2 V2 v2 V', ".brkline", $brk_line_size, $sec_rva, $sec_raw_brk_line_size, $sec_raw_ptr, 0, 0, 0, 0, 0x40000040 );
            $sec_rva     += ( $brk_line_size + 4095 ) & ~4095;
            $sec_raw_ptr += $sec_raw_brk_line_size;
        }

        # .data section (Initialized Data)
        my $sec_raw_data_size = 0;
        if ($has_data) {
            $sec_raw_data_size = ( length($data_bytes) + 511 ) & ~511;
            $section_table .= pack( 'a8 V2 V2 V2 v2 V',
                ".data\x00\x00\x00", length($data_bytes), $sec_rva, $sec_raw_data_size, $sec_raw_ptr, 0, 0, 0, 0, 0xC0000040 );
            $sec_rva     += ( length($data_bytes) + 4095 ) & ~4095;
            $sec_raw_ptr += $sec_raw_data_size;
        }

        # .edata section
        my $sec_raw_edata_size = 0;
        if ($has_exports) {
            $sec_raw_edata_size = ( length($edata_bytes) + 511 ) & ~511;
            $section_table .= pack( 'a8 V2 V2 V2 v2 V',
                ".edata\x00\x00", length($edata_bytes), $sec_rva, $sec_raw_edata_size, $sec_raw_ptr, 0, 0, 0, 0, 0x40000040 );
            $sec_rva     += ( length($edata_bytes) + 4095 ) & ~4095;
            $sec_raw_ptr += $sec_raw_edata_size;
        }

        # .idata section (Import Directory Table)
        my $idata_rva_final    = $sec_rva;
        my $sec_raw_idata_size = 0;
        if ($has_idata) {
            $sec_raw_idata_size = ( length($idata_bytes) + 511 ) & ~511;
            $section_table .= pack( 'a8 V2 V2 V2 v2 V',
                ".idata\x00\x00", length($idata_bytes), $sec_rva, $sec_raw_idata_size, $sec_raw_ptr, 0, 0, 0, 0, 0xC0000040 );
            $sec_rva     += ( length($idata_bytes) + 4095 ) & ~4095;
            $sec_raw_ptr += $sec_raw_idata_size;
        }

        # .reloc section (Base Relocations, required for ASLR)
        my $reloc_bytes        = pack( 'V V v v', 0x1000, 12, 0, 0 );
        my $reloc_rva          = $sec_rva;
        my $sec_raw_reloc_size = ( length($reloc_bytes) + 511 ) & ~511;
        $section_table .= pack( 'a8 V2 V2 V2 v2 V', ".reloc\x00\x00", length($reloc_bytes), $sec_rva, $sec_raw_reloc_size, $sec_raw_ptr, 0, 0, 0, 0,
            0x42000040 );
        $sec_rva     += ( length($reloc_bytes) + 4095 ) & ~4095;
        $sec_raw_ptr += $sec_raw_reloc_size;
        my $pdata_vaddr        = 0;
        my $sec_raw_pdata_size = 0;
        my $xdata_vaddr        = 0;
        my $sec_raw_xdata_size = 0;

        if ( $platform->is_x64 && $has_pdata ) {
            $xdata_rva_base = $sec_rva + ( ( 12 * @x64_pdata_entries + 4095 ) & ~4095 );
            $pdata_bytes    = join '',
                map { pack( 'V V V', $_->{rva}, $_->{end}, $xdata_rva_base + ( $x64_record_offsets[ $_->{record} ] // 0 ) ) } @x64_pdata_entries;
        }
        if ($has_pdata) {
            $pdata_vaddr        = $sec_rva;
            $sec_raw_pdata_size = ( length($pdata_bytes) + 511 ) & ~511;
            $section_table .= pack( 'a8 V2 V2 V2 v2 V',
                ".pdata\x00\x00", length($pdata_bytes), $sec_rva, $sec_raw_pdata_size, $sec_raw_ptr, 0, 0, 0, 0, 0x40000040 );
            $sec_rva     += ( length($pdata_bytes) + 4095 ) & ~4095;
            $sec_raw_ptr += $sec_raw_pdata_size;
        }
        if ($has_xdata) {
            $xdata_vaddr        = $sec_rva;
            $sec_raw_xdata_size = ( length($xdata_bytes) + 511 ) & ~511;
            $section_table .= pack( 'a8 V2 V2 V2 v2 V',
                ".xdata\x00\x00", length($xdata_bytes), $sec_rva, $sec_raw_xdata_size, $sec_raw_ptr, 0, 0, 0, 0, 0x40000040 );
            $sec_rva     += ( length($xdata_bytes) + 4095 ) & ~4095;
            $sec_raw_ptr += $sec_raw_xdata_size;
        }

        # Collect function names from code_data for COFF symbols
        my @func_names;
        if ( ref $code_data eq 'ARRAY' ) {
            push @func_names, $_->{name} for $code_data->@*;
        }

        # Build combined string table: long section names + long function names
        my %strtab_offsets;
        my $strtab_data = '';
        for my $name ( @debug_sec_names, @func_names ) {
            next unless length($name) > 8;
            next if exists $strtab_offsets{$name};
            $strtab_offsets{$name} = 4 + length($strtab_data);
            $strtab_data .= $name . "\0";
        }
        my $has_strtab         = length($strtab_data) > 0;
        my $strtab_payload     = $has_strtab ? pack( 'V', 4 + length($strtab_data) ) . $strtab_data : '';
        my $has_long_sec_names = scalar( grep { length($_) > 8 } @debug_sec_names ) > 0;

        # Build section table with long-name support via string table offsets
        my %debug_raw_sizes;
        for my $name (@debug_sec_names) {
            my $data     = $debug_sec_data{$name};
            my $raw_size = ( length($data) + 511 ) & ~511;
            $debug_raw_sizes{$name} = $raw_size;
            my $name_field;
            if ( exists $strtab_offsets{$name} ) {
                $name_field = sprintf( "/%d\x00\x00\x00\x00\x00", $strtab_offsets{$name} );
                $name_field = substr( $name_field . ( "\x00" x 8 ), 0, 8 );
            }
            else {
                $name_field = pack( 'a8', $name );
            }
            $section_table .= pack( 'a8 V2 V2 V2 v2 V', $name_field, length($data), $sec_rva, $raw_size, $sec_raw_ptr, 0, 0, 0, 0, 0x42000040 );
            $sec_rva     += ( length($data) + 4095 ) & ~4095;
            $sec_raw_ptr += $raw_size;
        }

        # COFF symbol table (only at debug_level >= 5 for GDB breakpoint support)
        my $coff_symtab             = '';
        my $num_coff_symbols        = 0;
        my $pointer_to_symbol_table = 0;
        if ( $self->debug_level >= 5 && ( @func_names || $has_strtab ) ) {
            $pointer_to_symbol_table = $sec_raw_ptr;

            # .text section symbol (1 aux entry = 2 symbol-table entries)
            my $sec_name_field = pack( 'a8', '.text' );
            $coff_symtab .= pack( 'a8 V v v C2', $sec_name_field, 0, 1, 0, 0x68, 1 );
            $coff_symtab .= pack( 'V v v V v C C3', $sec_raw_code_size, 0, 0, 0, 1, 0, 0, 0, 0 );
            $num_coff_symbols += 2;

            # One symbol per function (no aux entries)
            for my $name (@func_names) {
                my $name_field;
                if ( length($name) <= 8 ) {
                    $name_field = pack( 'a8', $name );
                }
                else {
                    $name_field = pack( 'V V', 0, $strtab_offsets{$name} );
                }
                my $rva = 0x1000 + $entry_size + ( $func_offsets{$name} // 0 );
                $coff_symtab .= pack( 'a8 V v v C2', $name_field, $rva, 1, 0x20, 2, 0 );
                $num_coff_symbols++;
            }
        }

        # COFF characteristics: 0x0022 = IMAGE_FILE_EXECUTABLE_IMAGE | IMAGE_FILE_LARGE_ADDRESS_AWARE
        my $file_header = pack( 'v2 V3 v2', $machine, $num_sections, $timestamp, $pointer_to_symbol_table, $num_coff_symbols, 240, 0x0022 );

        # PE32+ Optional Header (Magic=0x020b): fields include entry, image base 0x140000000, section alignment 0x1000,
        # file alignment 0x200, subsystem=3 (CONSOLE), DLL characteristics=0x8160 (NX compatible + TSA aware +
        # DYNAMIC_BASE), the stack reserve/commit the linker was built with (4 MiB / 2 MiB by default; the commit
        # covers the 1 MiB entry-stub heap), heap reserve 0x100000, heap commit 0x1000
        my $init_debug_size = 0;
        $init_debug_size += $_ for values %debug_raw_sizes;
        my $size_of_image = $sec_rva;
        my $size_of_code  = $sec_raw_code_size;
        my $init_data_size
            = $sec_raw_data_size
            + $sec_raw_edata_size
            + $sec_raw_reloc_size
            + $init_debug_size
            + $sec_raw_brk_sym_size
            + $sec_raw_brk_line_size
            + $sec_raw_rodata_size
            + $sec_raw_idata_size
            + $sec_raw_pdata_size
            + $sec_raw_xdata_size;
        my $os_ver = 6;

        # A DLL may have no entry point. Leaving the first exported function as DllMain would call it with the loader's
        # (module, reason, reserved) arguments and treat its return value as initialization success, which is wrong for
        # ordinary exported helpers. Executables still start at .text.
        my $entry_rva  = $self->type eq 'shared' ? 0      : 0x1000;
        my $dll_chars  = $self->debug_level >= 5 ? 0x8140 : 0x8160;    # Clear DYNAMIC_BASE at debug >= 5
        my $opt_header = pack( 'v C2 V3 V2 Q< V2 v4 v2 V V V V v2 Q<4 V2',
            0x020b,         14, 10, $size_of_code, $init_data_size, 0, $entry_rva, 0x1000, 0x140000000, 4096, 512, $os_ver, 0, 0, 0, $os_ver, 0, 0,
            $size_of_image, $size_of_headers, 0, 3, $dll_chars, $self->stack_reserve, $self->stack_commit, 0x100000, 0x1000, 0, 16 );

        # Data directories (128 bytes = 16 entries x 8 bytes each):
        #   [0]=export, [1]=import, [3]=pdata, [5]=reloc
        my $data_dirs = "\x00" x 128;
        if ($has_idata) {
            substr $data_dirs, 8, 4, pack( 'V', $idata_rva );
            my $num_desc = ( @k32_list ? 1 : 0 ) + ( @mscrt_list ? 1 : 0 );
            substr $data_dirs, 12, 4, pack( 'V', $num_desc * 20 + 20 );    # descriptors + null terminator
            my $k32_iat_entries   = scalar(@k32_list) > 0   ? scalar(@k32_list) + 1   : 0;
            my $mscrt_iat_entries = scalar(@mscrt_list) > 0 ? scalar(@mscrt_list) + 1 : 0;
            my $total_iat_entries = $k32_iat_entries + $mscrt_iat_entries;
            my $iat_rva           = $idata_rva + length($idata_bytes) - ( 8 * $total_iat_entries );
            my $iat_size          = 8 * $total_iat_entries;
            substr $data_dirs, 96,  4, pack( 'V', $iat_rva );
            substr $data_dirs, 100, 4, pack( 'V', $iat_size );
        }
        if ($has_exports) {
            substr $data_dirs, 0, 4, pack( 'V', $edata_rva );
            substr $data_dirs, 4, 4, pack( 'V', length($edata_bytes) );
        }
        substr $data_dirs, 40, 4, pack( 'V', $reloc_rva );
        substr $data_dirs, 44, 4, pack( 'V', length($reloc_bytes) );
        if ($has_pdata) {
            substr $data_dirs, 24, 4, pack( 'V', $pdata_vaddr );
            substr $data_dirs, 28, 4, pack( 'V', length($pdata_bytes) );
        }
        $opt_header .= $data_dirs;
        print $fh $dos_header, $dos_stub, $pe_signature, $file_header, $opt_header, $section_table;
        my $headers_len
            = length($dos_header) + length($dos_stub) + length($pe_signature) + length($file_header) + length($opt_header) + length($section_table);
        print $fh ( "\x00" x ( $size_of_headers - $headers_len ) );

        # Write section payloads
        print $fh $text_bytes;
        print $fh ( "\x00" x ( $sec_raw_code_size - length($text_bytes) ) );
        if ($has_rodata) {
            print $fh $rodata_bytes;
            print $fh ( "\x00" x ( $sec_raw_rodata_size - length($rodata_bytes) ) );
        }
        if ($has_brk_sym) {
            my $brk_sym_bytes = $self->build_brk_sym() || ( "\0" x 4 );
            print $fh $brk_sym_bytes;
            print $fh ( "\x00" x ( $sec_raw_brk_sym_size - length($brk_sym_bytes) ) );
        }
        if ($has_brk_line) {
            my $brk_line_bytes = $self->build_brk_line() || ( "\0" x 16 );
            print $fh $brk_line_bytes;
            print $fh ( "\x00" x ( $sec_raw_brk_line_size - length($brk_line_bytes) ) );
        }
        if ($has_data) {
            print $fh $data_bytes;
            print $fh ( "\x00" x ( $sec_raw_data_size - length($data_bytes) ) );
        }
        if ($has_exports) {
            print $fh $edata_bytes;
            print $fh ( "\x00" x ( $sec_raw_edata_size - length($edata_bytes) ) );
        }
        if ($has_idata) {
            print $fh $idata_bytes;
            print $fh ( "\x00" x ( $sec_raw_idata_size - length($idata_bytes) ) );
        }
        if ($has_reloc) {
            print $fh $reloc_bytes;
            print $fh ( "\x00" x ( $sec_raw_reloc_size - length($reloc_bytes) ) );
        }
        if ($has_pdata) {
            print $fh $pdata_bytes;
            print $fh ( "\x00" x ( $sec_raw_pdata_size - length($pdata_bytes) ) );
        }
        if ($has_xdata) {
            print $fh $xdata_bytes;
            print $fh ( "\x00" x ( $sec_raw_xdata_size - length($xdata_bytes) ) );
        }
        if ($has_debug) {
            for my $name (@debug_sec_names) {
                my $data = $debug_sec_data{$name};
                print $fh $data;
                print $fh ( "\x00" x ( $debug_raw_sizes{$name} - length($data) ) );
            }
        }
        if ( $pointer_to_symbol_table > 0 || $has_strtab ) {
            print $fh $coff_symtab;
            print $fh $strtab_payload;
        }
        close $fh;
        chmod 0755, $output_file;
    }

    method write_shared_library ( $output_file, $code_bytes, $platform, $debug_bytes = undef ) {
        my $p = ref($platform) ? $platform : Brocken::Katsuro::Platform::parse($platform);
        $self->write_executable( $output_file, $code_bytes, $p, undef, $debug_bytes );
        sysopen my $fh, $output_file, O_RDWR or die $!;
        binmode $fh;
        seek $fh, 0x96, 0;                # Offset to COFF Characteristics
        print $fh pack( 'v', 0x2022 );    # EXECUTABLE_IMAGE | LARGE_ADDRESS_AWARE | IMAGE_FILE_DLL
        close $fh;
    }
    }
    #
    1;
