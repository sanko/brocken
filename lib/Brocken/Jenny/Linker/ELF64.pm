use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
#
class Brocken::Jenny::Linker::ELF64 v0.0.1 : isa(Brocken::Jenny::Linker) {
    use Brocken::Katsuro::Platform;
    use Brocken::ICB ();
    use Fcntl        qw[O_WRONLY O_CREAT O_EXCL O_TRUNC O_RDWR];
    field $_extern_got_offsets : reader = {};

    # Structurally compliant segment layout grouping all read-only sections in the RX segment, and keeping only writable
    # sections in the RW segment.
    method _setup_layout( $layout, $text_size, $data_size, $arch, $os, $dbg = 0 ) {

        # Flags: 1=alloc, 2=write, 4=execute
        $layout->add_section( '.text', $text_size, 5 );    # RX (Alloc + Execute)

        # Runtime unwind tables have to live in a mapped read-only segment: PT_GNU_EH_FRAME exposes their virtual
        # addresses to the unwinder, so placing them beside the non-alloc debug tables left that pointer unmapped.
        # Single-blob callers pass raw bytes with no frame descriptors, so advertise the tables only when they exist.
        my $dd = $self->debug_data;
        if ( length( $dd->{'.eh_frame'} // '' ) ) {
            $layout->add_section( '.eh_frame',     length( $dd->{'.eh_frame'} ),     2 );
            $layout->add_section( '.eh_frame_hdr', length( $dd->{'.eh_frame_hdr'} ), 2 );
            if ( length( $dd->{'.gcc_except_table'} // '' ) ) {
                $layout->add_section( '.gcc_except_table', length( $dd->{'.gcc_except_table'} ), 2 );
            }
        }
        $layout->add_section( '.init', 16, 5 ) if $os eq 'dragonflybsd';
        $layout->add_section( '.fini', 16, 5 ) if $os eq 'dragonflybsd';
        my $rodata_size = length( join( '', map { $self->rodata->{$_} } sort keys $self->rodata->%* ) );
        $layout->add_section( '.rodata', $rodata_size || 1, 2 );
        my $brk_sym_size = $self->brk_sym_size();
        $layout->add_section( '.brk_sym', $brk_sym_size || 4, 2 );
        my $brk_line_size = $self->brk_line_size();
        $layout->add_section( '.brk_line', $brk_line_size || 16, 2 );

        # Read-only metadata sections (strictly mapped to RX segment)
        $layout->add_section( '.interp',   512,  2 ) if $self->type eq 'exe';
        $layout->add_section( '.dynstr',   4096, 2 );
        $layout->add_section( '.dynsym',   4096, 2 );
        $layout->add_section( '.rela.dyn', 4096, 2 );
        $layout->add_section( '.hash',     4096, 2 );
        $layout->add_section( '.gnu.hash', 4096, 2 ) if $os eq 'dragonflybsd';

        # Writable data and dynamic linking tables (mapped to RW segment)
        $layout->add_section( '.dynamic', 4096,       3 );    # RW (Alloc + Write)
        $layout->add_section( '.data',    $data_size, 6 );    # RW (Alloc + Write + Unknown flag 4)
        $layout->add_section( '.got',     512,        6 );    # RW

        # Non-alloc symbol and string tables for static linking/debugging (nm)
        $layout->add_section( '.symtab', 4096, 0 );
        $layout->add_section( '.strtab', 4096, 0 );
        #
        # Dynamic debug section sizing: compute actual size from debug_data, with a 256-byte margin to accommodate minor
        # payload growth (alignment padding, etc.).
        if ( $dbg >= 1 ) { $layout->add_section( '.debug_line', ( length( $dd->{'.debug_line'} // '' ) + 256 ) || 16384, 0 ); }
        if ( $dbg >= 2 ) {
            $layout->add_section( '.debug_info',   ( length( $dd->{'.debug_info'}   // '' ) + 256 ) || 16384, 0 );
            $layout->add_section( '.debug_abbrev', ( length( $dd->{'.debug_abbrev'} // '' ) + 256 ) || 4096,  0 );
        }
        if ( $dbg >= 3 ) {
            $layout->add_section( '.debug_frame',   ( length( $dd->{'.debug_frame'}   // '' ) + 256 ) || 16384, 0 );
            $layout->add_section( '.debug_aranges', ( length( $dd->{'.debug_aranges'} // '' ) + 256 ) || 4096,  0 );
        }
        if ( $dbg >= 4 ) {
            $layout->add_section( '.debug_names', ( length( $dd->{'.debug_names'} // '' ) + 256 ) || 4096, 0 );
            $layout->add_section( '.debug_str',   ( length( $dd->{'.debug_str'}   // '' ) + 256 ) || 4096, 0 );
        }
    }

    # Emit .eh_frame from the frame descriptors attached to emitted code blobs. The same routine is called twice: once
    # with a placeholder base so _setup_layout can reserve enough space, then again once the real section addresses
    # are known so the pcrel FDE fields and the header's pcrel/datarel pointers are correct.
    method _generate_unwind_sections(
        $code_data, $func_offsets, $platform, $entry_stub_len, $text_base, $eh_frame_base,
        $eh_frame_hdr_base = 0,
        $gcc_except_table_base = 0
    ) {
        # Only the x86-64 codegen currently emits the frame descriptors this builder consumes. Other targets would fall
        # through to DWARF's legacy guessed CFI, which is worse than omitting the table during the metadata phase.
        return unless $platform->is_x64;
        return unless ref $code_data eq 'ARRAY' && @$code_data;
        my @ranges;
        for my $fd ( $code_data->@* ) {
            my $len = length( $fd->{bytes} );
            next unless $len;
            push @ranges,
                {
                name   => $fd->{name},
                start  => $entry_stub_len + ( $func_offsets->{ $fd->{name} } // 0 ),
                end    => $entry_stub_len + ( $func_offsets->{ $fd->{name} } // 0 ) + $len,
                unwind => $fd->{unwind} // {}
                };
        }
        return unless @ranges;
        require Brocken::Jenny::Linker::DWARF;
        my $personality_addr
            = exists $func_offsets->{'Brocken::Runtime::__eh_personality'} ?
            $text_base + $entry_stub_len + $func_offsets->{'Brocken::Runtime::__eh_personality'} :
            0;
        my $dwarf = Brocken::Jenny::Linker::DWARF->new(
            source_locs           => [],
            func_ranges           => \@ranges,
            text_base             => $text_base,
            eh_frame_base         => $eh_frame_base || 1,
            eh_frame_hdr_base     => $eh_frame_hdr_base,
            gcc_except_table_base => $gcc_except_table_base || 1,
            personality_addr      => $personality_addr,
            platform              => $platform,
            arch                  => $platform->arch,
            debug                 => 0
        );
        my ( $lsda,     $lsda_offsets ) = $dwarf->build_gcc_except_table;
        my ( $eh_frame, $fde_offsets )  = $dwarf->build_eh_frame($lsda_offsets);
        return unless length $eh_frame;
        my %sections = ( '.eh_frame' => $eh_frame, '.eh_frame_hdr' => $dwarf->build_eh_frame_hdr($fde_offsets) );
        $sections{'.gcc_except_table'} = $lsda if length $lsda;
        return \%sections;
    }

    method _build_entry_stub(
        $platform, $func_offsets, $text_rva, $got_exit, $got_init_tls = undef, $got_rtld_call_init = undef,
        $eh_rva = undef, $got_register = undef
    ) {
        if ( $platform->is_arm64 ) {
            require Brocken::Jenny::Codegen::ARM64::Inst;
            my $add_imm = \&Brocken::Jenny::Codegen::ARM64::Inst::add_imm;
            my $ldr_64  = \&Brocken::Jenny::Codegen::ARM64::Inst::ldr_64;
            my $str_64  = \&Brocken::Jenny::Codegen::ARM64::Inst::str_64;
            my $save_sp = $add_imm->( 19, 31, 0 );                                         # mov x19, sp
            my $sub     = 0xD1000000 | ( 1 << 22 ) | ( 0x100 << 10 ) | ( 31 << 5 ) | 31;
            my $add     = $add_imm->( 3, 31, 0 );                                          # mov x3, sp -- ICB base
            my $argc    = $ldr_64->( 1, 19, 0 );                                           # ldr x1, [x19]
            my $argv    = $add_imm->( 2, 19, 8 );                                          # add x2, x19, #8
            my $st_argc = $str_64->( 1,  3, Brocken::ICB::PROCESS_ARGC() );
            my $st_argv = $str_64->( 2,  3, Brocken::ICB::PROCESS_ARGV() );
            my $st_envc = $str_64->( 31, 3, Brocken::ICB::PROCESS_ENVC() );
            my $st_envp = $str_64->( 31, 3, Brocken::ICB::PROCESS_ENVP() );
            my $heap    = $add_imm->( 0, 3, 0 );                                           # mov x0, x3

            # The instructions after the call are unchanged, so the branch displacement from the call to the entry is
            # still the original 20 bytes past the entry offset. The ADRP page, however, is now at byte 44.
            my $bl_main = Brocken::Jenny::Codegen::ARM64::Inst::bl( 20 + ( $func_offsets->{_BROCKEN_ENTRY} // 0 ) );
            my $adrp    = Brocken::Jenny::Codegen::ARM64::Inst::adrp( 8, $got_exit, $text_rva + 44 );
            my $ldr     = Brocken::Jenny::Codegen::ARM64::Inst::ldr_64( 8, 8, $got_exit & 0xFFF );
            my $blr     = Brocken::Jenny::Codegen::ARM64::Inst::blr(8);
            my $brk     = Brocken::Jenny::Codegen::ARM64::Inst::brk(0);
            return pack 'V15', $save_sp, $sub, $add, $argc, $argv, $st_argc, $st_argv, $st_envc, $st_envp, $heap, $bl_main, $adrp, $ldr, $blr, $brk;
        }
        if ( $platform->is_riscv64 ) {
            my $auipc_pc = $text_rva + 48;
            my $diff     = $got_exit - $auipc_pc;
            my $hi20     = ( $diff + 0x800 ) >> 12;
            my $lo12     = $diff & 0xFFF;
            my $sd       = sub ( $rs2, $rs1, $imm ) {
                return ( ( ( $imm >> 5 ) & 0x7F ) << 25 ) | ( $rs2 << 20 ) | ( $rs1 << 15 ) | ( 3 << 12 ) | ( ( $imm & 0x1F ) << 7 ) | 0x23;
            };
            my $save_sp = ( 2 << 15 ) | ( 8 << 7 ) | 0x13;                                               # mv s0, sp
            my $lui     = ( 256 << 12 ) | ( 5 << 7 ) | 0x37;
            my $sub     = 0x40510133;
            my $heap    = ( 2 << 15 ) | ( 13 << 7 ) | 0x13;                                              # addi a3, sp, 0
            my $argc    = ( 8 << 15 ) | ( 3 << 12 ) | ( 5 << 7 ) | 0x03;                                 # ld t0, 0(s0)
            my $argv    = ( 8 << 20 ) | ( 8 << 15 ) | ( 6 << 7 ) | 0x13;                                 # addi t1, s0, 8
            my $st_argc = $sd->( 5, 13, Brocken::ICB::PROCESS_ARGC() );
            my $st_argv = $sd->( 6, 13, Brocken::ICB::PROCESS_ARGV() );
            my $st_envc = $sd->( 0, 13, Brocken::ICB::PROCESS_ENVC() );
            my $st_envp = $sd->( 0, 13, Brocken::ICB::PROCESS_ENVP() );
            my $mv      = ( 13 << 15 ) | ( 10 << 7 ) | 0x13;                                             # mv a0, a3
            my $auipc   = ( ( $hi20 & 0xFFFFF ) << 12 ) | ( 5 << 7 ) | 0x17;
            my $ld      = ( ( $lo12 & 0xFFF ) << 20 ) | ( 5 << 15 ) | ( 3 << 12 ) | ( 5 << 7 ) | 0x03;
            my $jalr    = ( 0 << 20 ) | ( 5 << 15 ) | ( 0 << 12 ) | ( 0 << 7 ) | 0x67;

            # Four words still follow the call, so the original 20-byte displacement remains correct.
            my $jal_ofs = 20 + ( $func_offsets->{_BROCKEN_ENTRY} // 0 );
            my $half    = $jal_ofs >> 1;
            my $jal_imm
                = ( ( $half >> 19 ) & 1 ) << 31 | ( ( $half & 0x3FF ) << 21 ) | ( ( $half >> 10 ) & 1 ) << 20 | ( ( $half >> 11 ) & 0xFF ) << 12;
            my $jal  = $jal_imm | ( 1 << 7 ) | 0x6F;
            my $ebrk = 0x00100073;
            return pack 'V16', $save_sp, $lui, $sub, $heap, $argc, $argv, $st_argc, $st_argv, $st_envc, $st_envp, $mv, $jal, $auipc, $ld, $jalr,
                $ebrk;
        }
        # FreeBSD, MidnightBSD and DragonFly share the FreeBSD rtld, which does not restore rsp to the initial stack before
        # jumping to the entry point. It passes the original argv block (argc at [rdi], argv at [rdi+8]) in rdi instead.
        # NetBSD and OpenBSD restore rsp, and Linux leaves argc at the top of the stack. Pick the register that actually
        # holds the process stack for each target.
        #
        # Haiku is different again: its runtime_loader invokes the entry point as a C function with
        # `(arg_count, args, env)`, so argc arrives as an int in edi and argv/env as pointers in rsi/rdx. Capture all
        # three now because the heap setup below overwrites rdi. env must be passed explicitly here: Haiku keeps its
        # environment in a separate array, so the POSIX trick of scanning past argv's NULL terminator would read
        # unrelated memory.
        my $rtld_block_in_rdi = $platform->is_freebsd || $platform->is_midnightbsd || $platform->is_dragonflybsd;
        my $haiku_c_args      = $platform->is_haiku;
        my $capture =
            $haiku_c_args
            ? pack 'C3 C3 C3', 0x41, 0x89, 0xFC,    # mov r12d, edi -- argc is a C int argument
                                0x49, 0x89, 0xF5,   # mov r13, rsi  -- argv pointer
                                0x49, 0x89, 0xD6    # mov r14, rdx  -- env pointer
            : $rtld_block_in_rdi
            ? pack 'C3', 0x49, 0x89, 0xFC           # mov r12, rdi -- BSD rtld hands the initial argv block over in rdi
            : pack 'C3', 0x49, 0x89, 0xE4;          # mov r12, rsp -- the kernel leaves argc at the stack top
        my $HEAP_SIZE = 1048576;
        my $stub      = $capture . pack 'C4 C3 V C3',    #
            0x48, 0x83, 0xE4, 0xF0,              # and rsp, -16
            0x48, 0x81, 0xEC, $HEAP_SIZE,        # sub rsp, HEAP_SIZE
            0x48, 0x89, 0xE7;                    # mov rdi, rsp

        # DragonFly: call _init_tls and _rtld_call_init before main for TLS setup
        my $pre_main = '';
        if ( defined $got_init_tls ) {

            # SysV requires rsp%16 == 0 at a call site (callees expect rsp%16 == 8 at entry). `push rdi` alone leaves
            # rsp%16 == 8, so dip the stack 8 bytes before the push and raise it again after the pop.
            $pre_main .= pack 'C4', 0x48, 0x83, 0xEC, 0x08;                        # sub rsp, 8
            $pre_main .= pack 'C', 0x57;                                           # push rdi (save heap_base)
            my $rir1 = $text_rva + length($stub) + length($pre_main) + 6;
            $pre_main .= pack 'C2 l<', 0xFF, 0x15, $got_init_tls - $rir1;          # call [rip + init_tls]
            my $rir2 = $text_rva + length($stub) + length($pre_main) + 6;
            $pre_main .= pack 'C2 l<', 0xFF, 0x15, $got_rtld_call_init - $rir2;    # call [rip + rtld_call_init]
            $pre_main .= pack 'C',     0x5F;                                       # pop rdi (restore heap_base)
            $pre_main .= pack 'C4',    0x48, 0x83, 0xC4, 0x08;                     # add rsp, 8
        }
        $stub .= $pre_main;

        # r12/r13/r14 or r12 now name the initial process state. Store argc and argv; `envc=0` selects the runtime's
        # NULL-terminated env scan for the POSIX targets. Haiku supplied env explicitly, so store that pointer too.
        if ($haiku_c_args) {
            $stub .= pack 'C3 V', 0x4C, 0x89, 0xA7, Brocken::ICB::PROCESS_ARGC();    # mov [rdi+argc], r12
            $stub .= pack 'C3 V', 0x4C, 0x89, 0xAF, Brocken::ICB::PROCESS_ARGV();    # mov [rdi+argv], r13
            $stub .= pack 'C3 V V', 0x48, 0xC7, 0x87, Brocken::ICB::PROCESS_ENVC(), 0;
            $stub .= pack 'C3 V', 0x4C, 0x89, 0xB7, Brocken::ICB::PROCESS_ENVP();    # mov [rdi+envp], r14
        }
        else {
            $stub .= pack 'C4',     0x49, 0x8B, 0x04, 0x24;                            # mov rax, [r12]
            $stub .= pack 'C5',     0x49, 0x8D, 0x54, 0x24, 0x08;                      # lea rdx, [r12+8]
            $stub .= pack 'C3 V',   0x48, 0x89, 0x87, Brocken::ICB::PROCESS_ARGC();    # mov [rdi+argc], rax
            $stub .= pack 'C3 V',   0x48, 0x89, 0x97, Brocken::ICB::PROCESS_ARGV();    # mov [rdi+argv], rdx
            $stub .= pack 'C3 V V', 0x48, 0xC7, 0x87, Brocken::ICB::PROCESS_ENVC(), 0;
            $stub .= pack 'C3 V V', 0x48, 0xC7, 0x87, Brocken::ICB::PROCESS_ENVP(), 0;
        }

        # NetBSD and Haiku build libgcc without the dl_iterate_phdr PT_GNU_EH_FRAME lookup, so the unwinder only finds
        # frames that crtbegin registered at startup. This entry stub bypasses libc's startup path, so register the
        # image's .eh_frame itself. Emit a fixed 19-byte block for these targets whether or not .eh_frame exists: without
        # one the block jumps over the registration, which keeps every function offset stable for the frame descriptors.
        if ( $platform->is_netbsd || $platform->is_haiku ) {
            if ( defined $eh_rva && defined $got_register ) {
                $stub .= pack 'C3', 0x49, 0x89, 0xFC;                        # mov r12, rdi -- keep the ICB pointer
                my $lea_end   = length($stub) + 7;
                my $lea_disp  = $eh_rva - ( $text_rva + $lea_end );
                $stub .= pack 'C3 l<', 0x48, 0x8D, 0x3D, $lea_disp;         # lea rdi, [rip + .eh_frame]
                my $call_end  = length($stub) + 6;
                my $call_disp = $got_register - ( $text_rva + $call_end );
                $stub .= pack 'C2 l<', 0xFF, 0x15, $call_disp;              # call [rip + __register_frame]
                $stub .= pack 'C3', 0x4C, 0x89, 0xE7;                        # mov rdi, r12
            }
            else {
                $stub .= pack 'C2', 0xEB, 17;                                # jmp over the registration block
                $stub .= "\x90" x 17;                                        # fixed size keeps frame offsets stable
            }
        }

        # Calculate dynamic call target offset (call main)
        my $tail_len       = length($pre_main) + 5 + 3 + 6 + 2;                                  # pre_main + call(5) + mov(3) + call exit(6) + ud2(2)
        my $final_len      = length($stub) + 5 + 3 + 6 + 2;
        my $main_target    = $text_rva + $final_len + ( $func_offsets->{_BROCKEN_ENTRY} // 0 );
        my $rip_after_call = $text_rva + length($stub) + 5;
        my $main_rel       = $main_target - $rip_after_call;
        $stub .= pack 'C l<', 0xE8, $main_rel;                                                   # call main
        $stub .= pack 'C3', 0x48, 0x89, 0xC7;                                                    # mov rdi, rax

        # Calculate dynamic exit call offset
        my $exit_rip = $text_rva + length($stub) + 6;
        my $exit_rel = $got_exit - $exit_rip;
        $stub .= pack 'C2 l<', 0xFF, 0x15, $exit_rel;                                            # call [rip + exit]
        $stub .= pack 'C2', 0x0F, 0x0B;                                                          # ud2
        return $stub;
    }

    method entry_stub_len($platform) {
        return 0 unless $self->type eq 'exe';
        my ( $got_init_tls, $got_rtld_call_init );
        if ( $platform->is_dragonflybsd ) {
            $got_init_tls       = 0;
            $got_rtld_call_init = 8;
        }
        return length( $self->_build_entry_stub( $platform, {}, 0, 0, $got_init_tls, $got_rtld_call_init ) );
    }

    method import_rva($name) {

        # GOT slot offsets for dynamic linker imports:
        #   dlopen               = +24  (offset 3,  index 3)
        #   dlsym                = +32  (offset 4,  index 4)
        #   pthread_create       = +40  (offset 5,  index 5)
        #   exit / _exit         = +48  (offset 6,  index 6)
        #   pthread_join         = +56  (offset 7,  index 7)
        #   sched_setaffinity    = +64  (offset 8,  index 8)
        #   pthread_mutex_lock   = +72  (offset 9,  index 9)
        #   pthread_mutex_unlock = +80  (offset 10, index 10)
        #   pthread_cond_wait    = +88  (offset 11, index 11)
        #   pthread_cond_signal  = +96  (offset 12, index 12)
        #   pthread_cond_broadcast = +104 (offset 13, index 13)
        #   _init_tls            = +112 (offset 14, index 14)
        #   _rtld_call_init      = +120 (offset 15, index 15)
        #   pthread_detach       = +128 (offset 16, index 16)
        #   pthread_self         = +136 (offset 17, index 17)
        # Slot 0-2 reserved (0, DYNAMIC, LINK_MAP).
        # Dynamically registered extern functions get slots starting at +144.
        my $fixed_imports = {
            dlopen                 => 24,
            dlsym                  => 32,
            pthread_create         => 40,
            exit                   => 48,
            _exit                  => 48,
            pthread_join           => 56,
            sched_setaffinity      => 64,
            pthread_mutex_lock     => 72,
            pthread_mutex_unlock   => 80,
            pthread_cond_wait      => 88,
            pthread_cond_signal    => 96,
            pthread_cond_broadcast => 104,
            _init_tls              => 112,
            _rtld_call_init        => 120,
            pthread_detach         => 128,
            pthread_self           => 136
        };
        my $got_base = $self->layout->get('.got')->{rva};
        return $got_base + $fixed_imports->{$name}       if exists $fixed_imports->{$name};
        return $got_base + $_extern_got_offsets->{$name} if exists $_extern_got_offsets->{$name};
        die 'Unknown ELF import: ' . $name;
    }

    # Standard Linux x86_64 static image base; PIE/BSD use base 0 for ASLR.
    method image_base () { return $self->type eq 'shared' ? 0 : 0x400000; }

    # Asks a compiler where it keeps $lib and returns the path it prints, or
    # undef when there is no such compiler, or it says nothing.
    #
    # This used to be backticks with a `2>/dev/null` redirect.
    #
    # The compiler is resolved before the pipe is opened: a bare name that is not on PATH makes open's child fail to
    # exec and print `Can't exec "...": No such file or directory` to the inherited STDERR, which is noise in every link
    # on a host that lacks one of the probe compilers (the RISC-V lane has no clang). A path is used as given so the
    # caller can still point at a stub or an out-of-tree toolchain.
    sub _cc_print_file_name ( $cc, $lib ) {
        my $exe = $cc;
        if ( $cc !~ m{[\\/]} && !-e $cc ) {
            require IPC::Cmd;
            $exe = IPC::Cmd::can_run($cc) or return undef;
        }
        my $fh;
        my $pid = eval { open( $fh, '-|', $exe, '-pthread', "-print-file-name=$lib" ) };
        return undef if $@ || !$pid;
        my $got = do { local $/ = undef; <$fh> };
        close $fh;
        return undef if $@ || !defined $got;
        $got =~ s/\s+\z//;
        return length $got ? $got : undef;
    }

    # Given an ELF shared library path, returns its DT_SONAME (or undef).
    sub _elf_soname ($path) {
        open my $fh, '<:raw', $path or return undef;
        read( $fh, my $ehdr, 64 ) == 64 or do { close $fh; return undef };
        return undef unless substr( $ehdr, 0, 4 ) eq "\x7FELF";
        my $class  = ord substr $ehdr, 4, 1;    # 1=32, 2=64
        my $endian = ord( substr $ehdr, 5, 1 ) == 1 ? '<' : '>';
        my ( $e_phoff, $e_phentsize, $e_phnum );
        if ( $class == 2 ) {
            $e_phoff     = unpack "Q$endian", substr $ehdr, 32, 8;
            $e_phentsize = unpack 'v',        substr $ehdr, 54, 2;
            $e_phnum     = unpack 'v',        substr $ehdr, 56, 2;
        }
        else {
            $e_phoff     = unpack "L$endian", substr $ehdr, 28, 4;
            $e_phentsize = unpack 'v',        substr $ehdr, 42, 2;
            $e_phnum     = unpack 'v',        substr $ehdr, 44, 2;
        }
        my @loads;
        my ( $dyn_vaddr, $dyn_size );
        for my $i ( 0 .. $e_phnum - 1 ) {
            seek $fh, $e_phoff + $i * $e_phentsize, 0;
            read $fh, my $phdr, $e_phentsize or next;
            my $p_type = unpack "L$endian", substr $phdr, 0, 4;
            if ( $p_type == 2 ) {    # PT_DYNAMIC
                if ( $class == 2 ) {
                    $dyn_vaddr = unpack "Q$endian", substr $phdr, 16, 8;
                    $dyn_size  = unpack "Q$endian", substr $phdr, 32, 8;
                }
                else {
                    $dyn_vaddr = unpack "L$endian", substr $phdr, 8,  4;
                    $dyn_size  = unpack "L$endian", substr $phdr, 20, 4;
                }
            }
            elsif ( $p_type == 1 ) {    # PT_LOAD
                my ( $p_vaddr, $p_offset, $p_filesz );
                if ( $class == 2 ) {
                    $p_offset = unpack "Q$endian", substr $phdr, 8,  8;
                    $p_vaddr  = unpack "Q$endian", substr $phdr, 16, 8;
                    $p_filesz = unpack "Q$endian", substr $phdr, 32, 8;
                }
                else {
                    $p_offset = unpack "L$endian", substr $phdr, 4,  4;
                    $p_vaddr  = unpack "L$endian", substr $phdr, 8,  4;
                    $p_filesz = unpack "L$endian", substr $phdr, 16, 4;
                }
                push @loads, [ $p_vaddr, $p_offset, $p_filesz ];
            }
        }
        return undef unless defined $dyn_vaddr && @loads;
        my $dyn_foff;
        for my $l (@loads) {
            my ( $vaddr, $foff, $fsize ) = @$l;
            if ( $dyn_vaddr >= $vaddr && $dyn_vaddr < $vaddr + $fsize ) {
                $dyn_foff = $foff + ( $dyn_vaddr - $vaddr );
                last;
            }
        }
        return undef unless defined $dyn_foff;
        my ( $soname_off, $strtab_vaddr, $strtab_size );
        my $dyn_entsize = $class == 2 ? 16 : 8;
        for ( my $j = 0; $j * $dyn_entsize < $dyn_size; $j++ ) {
            seek $fh, $dyn_foff + $j * $dyn_entsize, 0;
            read $fh, my $dyn, $dyn_entsize or last;
            my $d_tag;
            my $d_val;
            if ( $class == 2 ) {
                $d_tag = unpack "q$endian", substr $dyn, 0, 8;
                $d_val = unpack "Q$endian", substr $dyn, 8, 8;
            }
            else {
                $d_tag = unpack "l$endian", substr $dyn, 0, 4;
                $d_val = unpack "L$endian", substr $dyn, 4, 4;
            }
            last if $d_tag == 0;                                 # DT_NULL
            if    ( $d_tag == 14 ) { $soname_off   = $d_val }    # DT_SONAME
            elsif ( $d_tag == 5 )  { $strtab_vaddr = $d_val }    # DT_STRTAB
            elsif ( $d_tag == 10 ) { $strtab_size  = $d_val }    # DT_STRSZ
        }
        return undef unless defined $soname_off && defined $strtab_vaddr;
        my $strtab_foff;
        for my $l (@loads) {
            my ( $vaddr, $foff, $fsize ) = @$l;
            if ( $strtab_vaddr >= $vaddr && $strtab_vaddr < $vaddr + $fsize ) {
                $strtab_foff = $foff + ( $strtab_vaddr - $vaddr );
                last;
            }
        }
        return undef unless defined $strtab_foff;
        seek $fh, $strtab_foff + $soname_off, 0;
        read $fh, my $soname, $strtab_size ? $strtab_size - $soname_off : 256;
        $soname =~ s/\0.*$//;
        return $soname;
    }

    method write_executable ( $output_file, $code_data, $platform, $shared = false, $debug_bytes = undef ) {
        $platform = Brocken::Katsuro::Platform::parse($platform) unless ref $platform;

        # Every image has its own GOT, import stubs, and relocations. The offsets below are assigned from a fresh base
        # each build, so a linker reused across compilations must forget the previous image's dynamically discovered
        # externs first. Leaving them behind left stale names holding slots that the new image then reassigned (for
        # example fflush kept slot 18, free was moved onto it, and write was left with a slot no relocation filled),
        # which crashed the first call through the unrelocated slot.
        $_extern_got_offsets = {};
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
        my $entry_stub_len = $self->entry_stub_len($platform);
        if ( ref $code_data eq 'ARRAY' ) {
            my ( @ranges, @lines );
            for my $fd ( $code_data->@* ) {
                my $fstart = $entry_stub_len + $func_offsets{ $fd->{name} };
                my $flen   = length( $fd->{bytes} );
                push @ranges, { name => $fd->{name}, start => $fstart, end => $fstart + $flen };
                for my $loc ( ( $fd->{line_locs} // [] )->@* ) {
                    push @lines, { offset => $fstart + $loc->{offset}, file => $loc->{file}, line => $loc->{line}, col => $loc->{col} };
                }
            }
            $self->set_func_ranges( \@ranges );
            $self->set_line_entries( \@lines );
            $self->set_anchor_offset(
                exists $func_offsets{'Brocken::Runtime::_bt_anchor'} ? $entry_stub_len + $func_offsets{'Brocken::Runtime::_bt_anchor'} : 0 );
        }
        my $is_pie = $platform->is_haiku && !$shared;
        my $base   = $is_pie ? 0 : $self->image_base;

        # Reserve .eh_frame space from a placeholder build before layout; its byte length does not depend on the base,
        # only the pcrel values do. The real pointers are filled in once the section addresses are known below.
        my $unwind_sections = $self->_generate_unwind_sections( $code_data, \%func_offsets, $platform, $entry_stub_len, 0, 1, 0, 1 );
        if ($unwind_sections) {
            my %debug_data = %{ $self->debug_data };
            @debug_data{ keys $unwind_sections->%* } = values $unwind_sections->%*;
            $self->set_debug_data( \%debug_data );
        }
        my $extra_data = $platform->is_bsd ? 32 : ( $platform->is_haiku ? 8 : 0 );
        my $text_len   = length($code_bytes) + $entry_stub_len;
        if ( !defined $self->layout ) {
            $self->pre_layout( $text_len, $extra_data, $platform, $self->debug_level );
        }
        else {
            my $dd = $self->debug_data;

            # A reused linker must rebuild the layout whenever this image's unwind-section set differs from the one
            # the layout was built for. Checking only for .eh_frame is not enough: a later image can introduce
            # .gcc_except_table when it gains its first landing pad. A section that is not in the layout is never
            # written to the file, so every FDE still names an LSDA and the unwinder faults on the first throw.
            my @unwind_names = qw[.eh_frame .eh_frame_hdr .gcc_except_table];
            my $want_unwind  = join ',', grep { length( $dd->{$_} // '' ) } @unwind_names;
            my $have_unwind  = join ',', grep { $self->layout->get($_) } @unwind_names;
            if ( $want_unwind ne $have_unwind ) {
                $self->clear_layout;
                $self->pre_layout( $text_len, $extra_data, $platform, $self->debug_level );
            }
            else {
                # Update text size and recalculate layout so all subsequent RVA lookups (e.g. import_rva, got_rva)
                # reflect the current code size.
                $self->layout->get('.text')->{size} = $text_len;

                # Update .rodata size to match current rodata content.  Without this, stale size=0 from a prior
                # empty-rodata compilation causes .calculate() to place .interp (and other sections) at the same
                # offset as .rodata. The section-output loop then writes .rodata payload first, then .interp
                # overwrites it, making string constants read as the dynamic linker path.
                my $_rd = $self->layout->get('.rodata');
                if ($_rd) {
                    my $_rodata_size = length( join( '', map { $self->rodata->{$_} } sort keys $self->rodata->%* ) );
                    $_rd->{size} = $_rodata_size || 1;
                }
                if ( my $_bs = $self->layout->get('.brk_sym') )  { $_bs->{size} = $self->brk_sym_size()  || 4; }
                if ( my $_bl = $self->layout->get('.brk_line') ) { $_bl->{size} = $self->brk_line_size() || 16; }

                # The unwind tables are regenerated from the current image's frame descriptors on every write, so a
                # linker reused across compilations must not keep the size reserved for the first image. A later
                # image with more functions would otherwise die writing its own .eh_frame payload.
                for my $name ( '.eh_frame', '.eh_frame_hdr', '.gcc_except_table' ) {
                    my $sec = $self->layout->get($name);
                    next unless $sec;
                    $sec->{size} = length( $dd->{$name} // '' ) || 1;
                }
                $self->layout->calculate( $self->layout->section_align );
            }
        }
        my $l          = $self->layout;
        my $elf_type   = $shared ? 3 : ( $is_pie ? 3 : 2 );    # ET_DYN (3) for PIE, ET_EXEC (2) for static
        my $text_rva   = $self->layout->get('.text')->{rva};
        my $got_rva    = $self->layout->get('.got')->{rva};
        my $page_align = $self->layout->section_align;
        my $text       = $code_bytes;
        my $entry_stub = '';

        my ( $eh_rva, $got_register );
        if ($unwind_sections) {
            my $eh_sec   = $l->get('.eh_frame');
            my $hdr_sec  = $l->get('.eh_frame_hdr');
            my $lsda_sec = $l->get('.gcc_except_table');
            my $real     = $self->_generate_unwind_sections(
                $code_data, \%func_offsets, $platform, $entry_stub_len,
                $base + $text_rva,
                $base + $eh_sec->{rva},
                $base + $hdr_sec->{rva},
                $lsda_sec ? $base + $lsda_sec->{rva} : 0
            );
            if ($real) {
                my %debug_data = %{ $self->debug_data };
                @debug_data{ keys $real->%* } = values $real->%*;
                $self->set_debug_data( \%debug_data );
            }

            # NetBSD and Haiku have no working PT_GNU_EH_FRAME lookup in libgcc, so their unwinder relies on
            # __register_frame having been called (normally from crtbegin). The entry stub registers the image's frame
            # table itself, so reserve slot 144 for the call before the stub is built. Slot 144 is where the dynamic
            # extern region starts; the GOT allocator below starts after whatever is already reserved.
            if ( $self->type eq 'exe' && ( $platform->is_netbsd || $platform->is_haiku ) ) {
                $eh_rva                     = $eh_sec->{rva};
                $_extern_got_offsets->{'__register_frame'} = 144;
                $got_register               = $self->import_rva('__register_frame');
            }
        }
        if ( $self->type eq 'exe' ) {
            my $got_exit = $self->import_rva('exit');
            my ( $got_init_tls, $got_rtld_call_init );
            if ( $platform->is_dragonflybsd ) {
                $got_init_tls       = $self->import_rva('_init_tls');
                $got_rtld_call_init = $self->import_rva('_rtld_call_init');
            }
            $entry_stub = $self->_build_entry_stub(
                $platform, \%func_offsets, $text_rva, $got_exit, $got_init_tls, $got_rtld_call_init, $eh_rva, $got_register );
            $text       = $entry_stub . $code_bytes;
            $self->layout->get('.text')->{size} = length($text);
        }

        # Pre-scan fixups to discover extern functions not defined in compiled code. An Affix declaration records its
        # library on the fixup, so libm symbols can get their own DT_NEEDED entry instead of relying on libc to export
        # them. ELF's flat symbol namespace needs no per-import routing beyond that.
        my %extern_seen;
        my %extern_library;
        for my $ff (@func_fixups) {
            next if $ff->{type} eq 'lea_rodata_rel32' || $ff->{type} eq 'lea_rodata_adr';
            next if exists $func_offsets{ $ff->{target} };
            my $name    = $ff->{target};
            my $library = $ff->{library};
            if ( defined $library && $library ne 'libc' && $library ne 'libm' && $library !~ /\.so(?:\.\d+)*\z/ ) {
                die "write_executable: unsupported foreign library '$library' for ELF target";
            }
            if ( defined $library && exists $extern_library{$name} && $extern_library{$name} ne $library ) {
                die "write_executable: conflicting foreign libraries for '$name'";
            }
            $extern_library{$name} = $library if defined $library;
            $extern_seen{$name}    = 1;
        }

        # Generate inline setjmp/longjmp stubs (skip libc import)
        my $entry_size = $self->type eq 'exe' ? length($entry_stub) : 0;
        my %sjlj_stubs;
        if ( grep { $_ eq 'setjmp' || $_ eq 'longjmp' } keys %extern_seen ) {
            my $stub_base = length($text);
            if ( $platform->is_x64 ) {

                # x64 System V ABI: rdi = buf, rsi = val (longjmp)
                # Callee-saved: rbx, rbp, r12-r15; save rsp and the return address too. rsi is deliberately left
                # alone: longjmp returns its second argument in rax, so restoring a saved rsi here would make
                # setjmp come back with the caller's stale rsi (usually 0) and the handler would never dispatch.
                if ( grep { $_ eq 'setjmp' } keys %extern_seen ) {

                    # setjmp(buf): save callee-saved + rsp + ret addr, return 0
                    $text .= pack( 'C3', 0x48, 0x89, 0x3F );          # mov [rdi], rbx
                    $text .= pack( 'C4', 0x48, 0x89, 0x6F, 0x08 );    # mov [rdi+0x08], rbp
                    $text .= pack( 'C4', 0x4C, 0x89, 0x67, 0x18 );    # mov [rdi+0x18], r12
                    $text .= pack( 'C4', 0x4C, 0x89, 0x6F, 0x20 );    # mov [rdi+0x20], r13
                    $text .= pack( 'C4', 0x4C, 0x89, 0x77, 0x28 );    # mov [rdi+0x28], r14
                    $text .= pack( 'C4', 0x4C, 0x89, 0x7F, 0x30 );    # mov [rdi+0x30], r15
                    $text .= pack( 'C3', 0x48, 0x89, 0xE0 );          # mov rax, rsp
                    $text .= pack( 'C4', 0x48, 0x89, 0x47, 0x38 );    # mov [rdi+0x38], rax
                    $text .= pack( 'C4', 0x48, 0x8B, 0x04, 0x24 );    # mov rax, [rsp]
                    $text .= pack( 'C4', 0x48, 0x89, 0x47, 0x40 );    # mov [rdi+0x40], rax
                    $text .= pack( 'C2', 0x31, 0xC0 );                # xor eax, eax
                    $text .= pack( 'C',  0xC3 );                      # ret
                    $sjlj_stubs{setjmp} = $stub_base;
                    $stub_base = length($text);
                }
                if ( grep { $_ eq 'longjmp' } keys %extern_seen ) {

                    # longjmp(buf, val): restore regs, jump to saved ret addr
                    $text .= pack( 'C4', 0x4C, 0x8B, 0x47, 0x40 );    # mov r8, [rdi+0x40]  (return addr)
                    $text .= pack( 'C3', 0x48, 0x8B, 0x1F );          # mov rbx, [rdi]
                    $text .= pack( 'C4', 0x48, 0x8B, 0x6F, 0x08 );    # mov rbp, [rdi+0x08]
                    $text .= pack( 'C4', 0x4C, 0x8B, 0x67, 0x18 );    # mov r12, [rdi+0x18]
                    $text .= pack( 'C4', 0x4C, 0x8B, 0x6F, 0x20 );    # mov r13, [rdi+0x20]
                    $text .= pack( 'C4', 0x4C, 0x8B, 0x77, 0x28 );    # mov r14, [rdi+0x28]
                    $text .= pack( 'C4', 0x4C, 0x8B, 0x7F, 0x30 );    # mov r15, [rdi+0x30]
                    $text .= pack( 'C4', 0x48, 0x8B, 0x47, 0x38 );    # mov rax, [rdi+0x38] (saved rsp)
                    $text .= pack( 'C3', 0x48, 0x89, 0xC4 );          # mov rsp, rax
                    $text .= pack( 'C4', 0x48, 0x83, 0xC4, 0x08 );    # add rsp, 8 (skip consumed ret-addr slot, restore body rsp)
                    $text .= pack( 'C3', 0x48, 0x89, 0xF0 );          # mov rax, rsi        (return val)
                    $text .= pack( 'C3', 0x41, 0xFF, 0xE0 );          # jmp r8
                    $sjlj_stubs{longjmp} = $stub_base;
                }
            }
            elsif ( $platform->is_arm64 ) {
                require Brocken::Jenny::Codegen::ARM64::Inst;
                if ( grep { $_ eq 'setjmp' } keys %extern_seen ) {

                    # setjmp(buf): save x19-x30 + SP, return 0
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
                if ( grep { $_ eq 'longjmp' } keys %extern_seen ) {

                    # longjmp(buf, val): restore x19-x30 + SP, return via saved LR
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
            }
            elsif ( $platform->is_riscv64 ) {

                # Helper subs for RISC-V64 instruction encoding
                my $rv_sd = sub ( $rs2, $rs1, $imm ) {
                    ( ( ( $imm >> 5 ) & 0x7F ) << 25 ) | ( $rs2 << 20 ) | ( $rs1 << 15 ) | ( 3 << 12 ) | ( ( $imm & 0x1F ) << 7 ) | 0x23;
                };
                my $rv_ld = sub ( $rd, $rs1, $imm ) {
                    ( ( $imm & 0xFFF ) << 20 ) | ( $rs1 << 15 ) | ( 3 << 12 ) | ( $rd << 7 ) | 0x03;
                };
                my $rv_addi = sub ( $rd, $rs1, $imm ) {
                    ( ( $imm & 0xFFF ) << 20 ) | ( $rs1 << 15 ) | ( 0 << 12 ) | ( $rd << 7 ) | 0x13;
                };
                my $rv_jalr = sub ( $rd, $rs1, $imm ) {
                    ( ( $imm & 0xFFF ) << 20 ) | ( $rs1 << 15 ) | ( 0 << 12 ) | ( $rd << 7 ) | 0x67;
                };
                if ( grep { $_ eq 'setjmp' } keys %extern_seen ) {

                    # setjmp(buf): a0=buf, save s0-s11, ra, sp, return 0
                    my @callee_saved = ( 8, 9, 18 .. 27 );    # s0-s11
                    for my $i ( 0 .. $#callee_saved ) {
                        $text .= pack 'V', $rv_sd->( $callee_saved[$i], 10, $i * 8 );
                    }
                    $text .= pack 'V4',                       #
                        $rv_sd->( 1, 10, 12 * 8 ),            # sd ra, 96(a0)
                        $rv_sd->( 2, 10, 13 * 8 ),            # sd sp, 104(a0)
                        $rv_addi->( 10, 0, 0 ),               # li a0, 0
                        $rv_jalr->( 0, 1, 0 );                # ret
                    $sjlj_stubs{setjmp} = $stub_base;
                    $stub_base = length($text);
                }
                if ( grep { $_ eq 'longjmp' } keys %extern_seen ) {

                    # longjmp(buf, val): a0=buf, a1=val, restore s0-s11, ra, sp
                    my @callee_saved = ( 8, 9, 18 .. 27 );    # s0-s11
                    for my $i ( 0 .. $#callee_saved ) {
                        $text .= pack( 'V', $rv_ld->( $callee_saved[$i], 10, $i * 8 ) );
                    }
                    $text .= pack 'V4',                       #
                        $rv_ld->( 1, 10, 12 * 8 ),            # ld ra, 96(a0)
                        $rv_ld->( 2, 10, 13 * 8 ),            # ld sp, 104(a0)
                        $rv_addi->( 10, 11, 0 ),              # mv a0, a1
                        $rv_jalr->( 0, 1, 0 );                # jr ra
                    $sjlj_stubs{longjmp} = $stub_base;
                }
            }

            # Register stub offsets and remove from extern list
            for my $name ( keys %sjlj_stubs ) {
                $func_offsets{$name} = $sjlj_stubs{$name} - $entry_size;
            }
            delete $extern_seen{$_} for grep { $_ eq 'setjmp' || $_ eq 'longjmp' } keys %extern_seen;
        }

        # Allocate GOT slots for extern functions after the fixed imports (slot 18+, +144). The two shared-memory
        # thread imports above occupy the first two slots past the old dynamic-extern region. A registration slot may
        # already be reserved at +144 for NetBSD/Haiku, so start after the highest preassigned slot.
        my $next_got_offset = 144;
        for my $off ( values %$_extern_got_offsets ) {
            $next_got_offset = $off + 8 if $off >= $next_got_offset;
        }
        for my $name ( sort keys %extern_seen ) {
            next if exists $_extern_got_offsets->{$name};
            $_extern_got_offsets->{$name} = $next_got_offset;
            $next_got_offset += 8;
        }

        # Generate import stubs for undefined external functions
        my @import_patches;
        for my $ff (@func_fixups) {
            next if exists $func_offsets{ $ff->{target} };
            my $got_rva;
            eval { $got_rva = $self->import_rva( $ff->{target} ) };
            next if $@;
            my $stub_ofs = length($text);
            my $stub_bytes;
            if ( $platform->is_x64 ) {
                my $disp32 = $got_rva - ( $text_rva + $stub_ofs + 6 );
                $stub_bytes = pack( 'CC l<', 0xFF, 0x25, $disp32 );
            }
            elsif ( $platform->is_arm64 ) {
                require Brocken::Jenny::Codegen::ARM64::Inst;
                $stub_bytes = pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::adrp( 16, $got_rva, $text_rva + $stub_ofs ) );
                $stub_bytes .= pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::ldr_64( 16, 16, $got_rva & 0xFFF ) );
                $stub_bytes .= pack( 'V', 0xD61F0000 | ( 16 << 5 ) );
            }
            elsif ( $platform->is_riscv64 ) {
                my $diff  = $got_rva - ( $text_rva + $stub_ofs );
                my $hi20  = ( $diff + 0x800 ) >> 12;
                my $lo12  = $diff & 0xFFF;
                my $auipc = ( ( $hi20 & 0xFFFFF ) << 12 ) | ( 5 << 7 ) | 0x17;
                my $ld    = ( ( $lo12 & 0xFFF ) << 20 ) | ( 5 << 15 ) | ( 3 << 12 ) | ( 5 << 7 ) | 0x03;
                my $jalr  = ( 0 << 20 ) | ( 5 << 15 ) | ( 0 << 12 ) | ( 0 << 7 ) | 0x67;
                $stub_bytes = pack( 'V3', $auipc, $ld, $jalr );
            }
            next unless length($stub_bytes);
            $text .= $stub_bytes;
            push @import_patches, { ofs => $stub_ofs, name => $ff->{target} };
            $func_offsets{ $ff->{target} } = $stub_ofs - $entry_size;
        }
        $self->layout->get('.text')->{size} = length($text);

        # The entry stub and import stubs have grown .text since the layout was first calculated. Recalculate through the
        # layout rather than assigning RVAs by hand: on x86-64 the mapped .eh_frame sections sit between .text and .rodata,
        # and a hand-rolled "rodata immediately after text" address made every lea_rodata fixup point into .eh_frame.
        $self->layout->calculate($page_align);

        # Resolve cross-function call fixups at link time
        for my $ff (@func_fixups) {
            my $src_pos = $entry_size + $ff->{base_offset} + $ff->{offset};
            die "fixup offset $src_pos out of bounds" if $src_pos + 4 > length($text);

            # rodata-relocated fixups are resolved first (no function target needed)
            if ( $ff->{type} eq 'lea_rodata_rel32' || $ff->{type} eq 'lea_rodata_adr' ) {
                my $target_rva;
                if ( $ff->{target} eq '__brk_sym_table' ) {
                    $target_rva = $self->layout->get('.brk_sym')->{rva};
                }
                elsif ( $ff->{target} eq '__brk_line_table' ) {
                    $target_rva = $self->layout->get('.brk_line')->{rva};
                }
                else {
                    my $rodata_sec = $self->layout->get('.rodata') or die "no .rodata section for $ff->{type}";
                    my $label_off  = 0;
                    for my $key ( sort keys $self->rodata->%* ) {
                        last if $key eq $ff->{target};
                        $label_off += length( $self->rodata->{$key} );
                    }
                    $target_rva = $rodata_sec->{rva} + $label_off;
                }
                my $text_rva = $self->layout->get('.text')->{rva};
                if ( $ff->{type} eq 'lea_rodata_rel32' ) {
                    my $rel = $target_rva - ( $text_rva + $src_pos + 4 );
                    substr( $text, $src_pos, 4, pack( 'V', $rel & 0xFFFFFFFF ) );
                }
                else {
                    my $src_rva = $text_rva + $src_pos;
                    my $rel     = $target_rva - $src_rva;
                    if ( $platform->is_arm64 ) {
                        my $word = unpack( 'V', substr( $text, $src_pos, 4 ) );
                        my $rd   = $word & 0x1F;
                        my $lo   = $rel & 3;
                        my $hi   = ( $rel >> 2 ) & 0x7FFFF;
                        $word = 0x10000000 | ( $lo << 29 ) | ( $hi << 5 ) | $rd;
                        substr( $text, $src_pos, 4, pack( 'V', $word ) );
                    }
                    elsif ( $platform->is_riscv64 ) {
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
                next;
            }
            my $target_off = $func_offsets{ $ff->{target} };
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

        # Deterministic OSABI and ABI notes explicitly defined per platform.
        # OSABI constants: 0=ELFOSABI_NONE, 2=ELFOSABI_NETBSD, 9=ELFOSABI_FREEBSD
        # Note format: namesz, descsz, type=NT_VERSION(1), name, desc (OS version integer)
        my $osabi        = 0;
        my $note_data    = '';
        my $has_pintable = 0;
        if ( $platform->is_freebsd ) {
            $osabi     = 9;
            $note_data = pack 'L<3 a8 L<', 8, 4, 1, "FreeBSD\0", 1400097;
        }
        elsif ( $platform->is_midnightbsd ) {
            $osabi     = 9;
            $note_data = pack 'L<3 a12 L<', 12, 4, 1, "MidnightBSD\0", 300000;
        }
        elsif ( $platform->is_netbsd ) {
            $osabi     = 2;
            $note_data = pack 'L<3 a8 L< L<3 a4 L<',    #
                7, 4, 1, "NetBSD\0\0", 1099000000,      #
                4, 4, 3, "PaX\0",      0x0a;
        }
        elsif ( $platform->is_openbsd ) {
            $osabi        = 0;
            $note_data    = pack 'L<3 a8 L<', 8, 4, 1, "OpenBSD\0", 0;
            $has_pintable = 1;
        }
        elsif ( $platform->is_dragonflybsd ) {
            $osabi     = 0;
            $note_data = pack 'L<3 a12 L< L<3 a12 L<',    #
                10, 4, 1,  "DragonFly\0\0\0", 600401,     #
                10, 4, 32, "DragonFly\0\0\0", 1;          # DF_FEATURE_PTHREAD
        }
        my $pintable_data = '';
        if ( $has_pintable && $platform->is_openbsd ) {
            my $pos             = 0;
            my $text_rva_actual = $self->layout->get('.text')->{rva};
            my $exit_sys        = $platform->syscall('exit') // 1;
            if ( $platform->is_x64 ) {
                while ( ( my $idx = index( $text, "\x0F\x05", $pos ) ) != -1 ) {
                    my $vaddr = $base + $text_rva_actual + $idx;
                    $pintable_data .= pack( 'Q< L< x4', $vaddr, $exit_sys );
                    $pos = $idx + 2;
                }
            }
            else {
                while ( ( my $idx = index( $text, "\x01\x00\x00\xd4", $pos ) ) != -1 ) {
                    my $vaddr = $base + $text_rva_actual + $idx;
                    $pintable_data .= pack( 'Q< L< x4', $vaddr, $exit_sys );
                    $pos = $idx + 4;
                }
            }
        }
        my $interp     = '';
        my $has_interp = 0;
        if ( $self->type eq 'exe' ) {
            my $ipath = $platform->interpreter;
            if ( defined $ipath && length $ipath ) {
                $interp                               = $ipath . "\0";
                $self->layout->get('.interp')->{size} = length($interp);
                $has_interp                           = 1;
            }
        }
        my @exports = @{ $self->exported_funcs // [] };
        my @imports = (
            'dlopen',               'dlsym',             'pthread_create',      'pthread_join',
            'pthread_detach',       'pthread_self',      $platform->exit_name,  'pthread_mutex_lock',
            'pthread_mutex_unlock', 'pthread_cond_wait', 'pthread_cond_signal', 'pthread_cond_broadcast'
        );
        push @imports, 'sched_setaffinity' if $platform->needs_sched_setaffinity;
        push @imports, '_init_tls', '_rtld_call_init' if $platform->is_dragonflybsd;

        # mmap/munmap are deliberately not in the fixed set above: only isolate code calls them, so they travel through
        # the dynamic-extern merge below. Declaring them unconditionally made every ELF link resolve an import its
        # fixups never referenced, which broke the linker unit tests that build images without isolate ops.
        # Merge dynamically discovered extern functions into @imports
        for my $name ( sort keys %$_extern_got_offsets ) {
            next if grep { $_ eq $name } @imports;
            push @imports, $name;
        }
        my $libc = $platform->libc_name;

        # Probe the exact dynamic libc.so name on the host filesystem when running natively
        if ( $platform->is_native ) {
            my @search_paths = (
                '/usr/lib', '/lib', '/lib64', '/usr/lib64',
                '/usr/lib/x86_64-linux-gnu', '/usr/lib/aarch64-linux-gnu', '/usr/lib/riscv64-linux-gnu'
            );
            my @found;
            for my $dir (@search_paths) {
                next unless -d $dir;
                if ( opendir my $dh, $dir ) {
                    push @found, map {"$dir/$_"} grep { /^libc\.so(?:\.\d+)*/ && !/_p\.so/ } readdir $dh;
                    closedir $dh;
                }
            }
            if (@found) {

                # Prefer files with actual SONAMEs
                my $best_soname;
                for my $f ( sort { length($a) <=> length($b) } @found ) {
                    my $soname = _elf_soname($f);
                    if ($soname) {
                        $best_soname = $soname;
                        last;
                    }
                }
                if ($best_soname) {
                    $libc = $best_soname;
                }
                else {
                    # Fallback to the most-versioned filename
                    my $best = (
                        sort {
                            my @av  = $a =~ /\.(\d+)/g;
                            my @bv  = $b =~ /\.(\d+)/g;
                            my $cmp = 0;
                            for ( my $i = 0; $i < @av || $i < @bv; $i++ ) {
                                $cmp = ( $av[$i] // 0 ) <=> ( $bv[$i] // 0 );
                                last if $cmp;
                            }
                            $cmp;
                        } @found
                    )[-1];
                    if ($best) {
                        require File::Basename;
                        $libc = File::Basename::basename($best);
                    }
                }
            }
        }
        my @libs;
        my $libpthread = $platform->libpthread_name;
        if ( defined $libpthread ) {

            # Try compiler query to find the actual pthread library. The query goes through a pipe rather than backticks
            # because the `2>/dev/null` redirect it used to carry is a POSIX-ism that cmd.exe rejects: on Windows the
            # redirect failed, the compiler was never actually consulted, and every link printed three "The system
            # cannot find the path specified." lines. Now a host with no compiler for the target just falls through to
            # the platform default.
            my $fallback = $libpthread;
            for my $cc (qw[clang gcc cc]) {
                my @libs_to_ask = 'libpthread.so';
                push @libs_to_ask, 'libthread_xu.so' if $platform->is_dragonflybsd;
                for my $ask (@libs_to_ask) {

                    # A compiler echoes the bare file name back when it has no
                    # such library, which is the "not found" answer.
                    my $out = _cc_print_file_name( $cc, $ask );
                    next if !$out || $out eq $ask || !-e $out;
                    my $soname = _elf_soname($out);
                    next unless $soname;
                    $libpthread = $soname;
                    last;
                }
                last if $libpthread ne $fallback;
            }

            # The threading library must be loaded before libc.so so it can properly intercept weak internal symbols and
            # initialize Thread Local Storage (TLS).
            push @libs, $libpthread;
        }
        push @libs, $libc;

        # Math imports are the one foreign library ELF needs to name explicitly. The loader resolves symbols by name
        # once libm is loaded, so no separate relocation table is required for them.
        if ( grep { ( $extern_library{$_} // '' ) eq 'libm' } keys %extern_seen ) {
            my $libm = $platform->libm_name;
            push @libs, $libm if defined $libm && length $libm && !grep { $_ eq $libm } @libs;
        }

        # A shared runtime is named directly by an ABI-DCE fixup. ELF resolves its symbols by flat name, so a DT_NEEDED
        # entry is all the routing this import needs; arbitrary non-ELF library names are still rejected above.
        for my $name ( sort keys %extern_library ) {
            my $library = $extern_library{$name};
            next unless defined $library && $library ne 'libc' && $library ne 'libm';
            push @libs, $library unless grep { $_ eq $library } @libs;
        }

        # Native EH links the unwinder even for programs with no landing pads: the runtime helpers that call _Unwind_*
        # are emitted with every native-EH image, so an otherwise valid program without .gcc_except_table still needs
        # the unwind library at load time. Most ELF platforms get GCC's runtime; OpenBSD has no libgcc and names
        # libc++abi (which embeds libunwind) instead.
        if (    length( $self->debug_data->{'.gcc_except_table'} // '' )
            || scalar( grep {/^_Unwind_/} @imports )
            || exists $_extern_got_offsets->{'__register_frame'} )
        {
            my $unwind = $platform->unwind_library_name;
            push @libs, $unwind if defined $unwind && length $unwind && !grep { $_ eq $unwind } @libs;
        }
        my $dynstr = "\0";
        my %str_off;
        for my $s ( @libs, @imports, @exports ) {
            next if exists $str_off{$s};
            $str_off{$s} = length($dynstr);
            $dynstr .= $s . "\0";
        }

        # Map BSD internal symbols
        if ( $platform->is_bsd && $self->type eq 'exe' ) {
            $str_off{'__progname'} = length($dynstr);
            $dynstr .= '__progname' . "\0";
            $str_off{'environ'} = length($dynstr);
            $dynstr .= 'environ' . "\0";
        }
        if ( $platform->is_haiku ) {
            $str_off{'_gSharedObjectHaikuABI'} = length($dynstr);
            $dynstr .= "_gSharedObjectHaikuABI\0";
            $str_off{'_gSharedObjectHaikuVersion'} = length($dynstr);
            $dynstr .= "_gSharedObjectHaikuVersion\0";
        }

        # Add function names to string table for .symtab entries
        for my $name ( sort keys %func_offsets ) {
            next if exists $str_off{$name};
            $str_off{$name} = length($dynstr);
            $dynstr .= $name . "\0";
        }
        $self->layout->get('.dynstr')->{size} = length($dynstr);
        my $dynsym  = pack 'L< C C S< Q< Q<', 0, 0, 0, 0, 0, 0;
        my $sym_idx = 1;

        # Data symbols whose value depends on the `.data` RVA are emitted with a provisional RVA and patched once the
        # layout has settled (see the patch after the final calculate()). `.text` still grows after this point (the
        # inline setjmp/longjmp stubs and the import stubs extend it) and `.dynsym` crosses a page boundary as it grows,
        # so both move every later section -- including `.data` -- by whole pages. A symbol left at its provisional RVA
        # points into the `.hash` table instead of `.data`, and the libc reads of `environ`/`__progname` then fault.
        my %dynsym_value_fixups;

        # Add function symbols to .symtab (STB_GLOBAL | STT_FUNC = 0x12)
        for my $name ( sort keys %func_offsets ) {
            $sym_idx++;
            my $rva = $self->layout->get('.text')->{rva} + $entry_size + $func_offsets{$name};
            $dynsym .= pack 'L< C C S< Q< Q<', $str_off{$name}, 0x12, 0, 1, $base + $rva, 0;
        }
        my %sym_indices;
        for my $name (@imports) {
            $sym_indices{$name} = $sym_idx++;

            # STB_GLOBAL|STT_FUNC = 0x12; STB_WEAK|STT_FUNC = 0x22 sched_setaffinity is absent on DragonFly BSD (it uses
            # pthread_setaffinity_np); emit it as a weak symbol so RTLD doesn't abort if the symbol is missing.
            my $st_info = ( $name eq 'sched_setaffinity' && $platform->is_dragonflybsd ) ? 0x22 : 0x12;
            $dynsym .= pack 'L< C C S< Q< Q<', $str_off{$name}, $st_info, 0, 0, 0, 0;
        }
        if ( $self->type eq 'shared' ) {
            for my $name (@exports) {
                my $rva = $self->layout->get('.text')->{rva} + ( $self->labels->{"E_$name"} // 0 );
                $sym_indices{$name} = $sym_idx++;
                $dynsym .= pack 'L< C C S< Q< Q<', $str_off{$name}, 0x12, 0, 1, $base + $rva, 0;
            }
        }
        if ( $platform->is_bsd && $self->type eq 'exe' ) {
            my $progname_off = $str_off{'__progname'};
            if ( defined $progname_off ) {
                $sym_indices{'__progname'} = $sym_idx++;
                my $data_sec_idx;
                my $sec_i = 1;
                for my $s ( $self->layout->sections ) {
                    if ( $s->{name} eq '.data' ) {
                        $data_sec_idx = $sec_i;
                        last;
                    }
                    $sec_i++;
                }
                my $data_sec = $self->layout->get('.data');
                $dynsym .= pack 'L< C C S< Q< Q<', $progname_off, 0x11, 0, $data_sec_idx // 0, $base + $data_sec->{rva} + 16, 8;
                $dynsym_value_fixups{'__progname'} = { off => length($dynsym) - 16, delta => 16 };
            }
        }
        if ( $platform->is_bsd && $self->type eq 'exe' ) {
            my $environ_off = $str_off{'environ'};
            if ( defined $environ_off ) {
                $sym_indices{'environ'} = $sym_idx++;
                my $data_sec_idx;
                my $sec_i = 1;
                for my $s ( $self->layout->sections ) {
                    if ( $s->{name} eq '.data' ) {
                        $data_sec_idx = $sec_i;
                        last;
                    }
                    $sec_i++;
                }
                my $data_sec = $self->layout->get('.data');
                $dynsym .= pack 'L< C C S< Q< Q<', $environ_off, 0x11, 0, $data_sec_idx // 0, $base + $data_sec->{rva} + 8, 8;
                $dynsym_value_fixups{'environ'} = { off => length($dynsym) - 16, delta => 8 };
            }
        }
        if ( $platform->is_haiku ) {
            my $abi_off = $str_off{'_gSharedObjectHaikuABI'};
            my $ver_off = $str_off{'_gSharedObjectHaikuVersion'};
            my $data_sec_idx;
            my $sec_i = 1;
            for my $s ( $self->layout->sections ) {
                if ( $s->{name} eq '.data' ) {
                    $data_sec_idx = $sec_i;
                    last;
                }
                $sec_i++;
            }
            my $data_sec = $self->layout->get('.data');
            $dynsym .= pack( 'L< C C S< Q< Q<', $abi_off, 0x11, 0, $data_sec_idx // 0, $base + $data_sec->{rva}, 4 );
            $sym_indices{'_gSharedObjectHaikuABI'}         = $sym_idx++;
            $dynsym_value_fixups{'_gSharedObjectHaikuABI'} = { off => length($dynsym) - 16, delta => 0 };
            $dynsym .= pack 'L< C C S< Q< Q<', $ver_off, 0x11, 0, $data_sec_idx // 0, $base + $data_sec->{rva} + 4, 4;
            $dynsym_value_fixups{'_gSharedObjectHaikuVersion'} = { off => length($dynsym) - 16, delta => 4 };
        }
        $self->layout->get('.dynsym')->{size} = length($dynsym);

        # Relocation type per architecture:
        #   ARM64:   R_AARCH64_GLOB_DAT   = 1025
        #   RISC-V:  R_RISCV_64           = 2
        #   x86_64:  R_X86_64_GLOB_DAT    = 6
        my $rel_type = $platform->is_arm64 ? 1025 : ( $platform->is_riscv64 ? 2 : 6 );
        my @rela_entries;
        push @rela_entries, [ 'dlopen',         $sym_indices{'dlopen'} ];
        push @rela_entries, [ 'dlsym',          $sym_indices{'dlsym'} ];
        push @rela_entries, [ 'pthread_create', $sym_indices{'pthread_create'} ];
        push @rela_entries, [ 'exit',           $sym_indices{ $platform->exit_name } ];
        push @rela_entries, [ 'pthread_join',   $sym_indices{'pthread_join'} ];

        if ( $platform->is_linux || $platform->is_freebsd || $platform->is_dragonflybsd ) {
            push @rela_entries, [ 'sched_setaffinity', $sym_indices{'sched_setaffinity'} ];
        }
        push @rela_entries, [ 'pthread_mutex_lock',     $sym_indices{'pthread_mutex_lock'} ];
        push @rela_entries, [ 'pthread_mutex_unlock',   $sym_indices{'pthread_mutex_unlock'} ];
        push @rela_entries, [ 'pthread_cond_wait',      $sym_indices{'pthread_cond_wait'} ];
        push @rela_entries, [ 'pthread_cond_signal',    $sym_indices{'pthread_cond_signal'} ];
        push @rela_entries, [ 'pthread_cond_broadcast', $sym_indices{'pthread_cond_broadcast'} ];

        # Shared-memory thread runtime calls use the same GOT/PLT path as pthread_create/pthread_join.
        push @rela_entries, [ 'pthread_detach', $sym_indices{'pthread_detach'} ];
        push @rela_entries, [ 'pthread_self',   $sym_indices{'pthread_self'} ];
        if ( $platform->is_dragonflybsd ) {
            push @rela_entries, [ '_init_tls',       $sym_indices{'_init_tls'} ];
            push @rela_entries, [ '_rtld_call_init', $sym_indices{'_rtld_call_init'} ];
        }

        # Relocation entries for dynamically discovered extern functions.  A name above shares a slot with one of the
        # fixed imports when it is that import (exit and _exit both use slot 6), so it must not get a second entry:
        # illumos ld.so.1 applies R_AMD64_GLOB_DAT by adding to the slot rather than storing, so a duplicate doubles
        # the resolved address and the first call through the slot jumps into unmapped memory.
        my %relocated_slot;
        $relocated_slot{ $self->import_rva( $_->[0] ) } = 1 for @rela_entries;
        for my $name ( sort keys %$_extern_got_offsets ) {
            next if $relocated_slot{ $self->import_rva($name) }++;
            if ( !exists $sym_indices{$name} ) {
                $sym_indices{$name} = $sym_idx++;
                $dynsym .= pack 'L< C C S< Q< Q<', $str_off{$name}, 0x12, 0, 0, 0, 0;
            }
            push @rela_entries, [ $name, $sym_indices{$name} ];
        }

        # The GOT slot addresses are not known until the layout is final (the entry stub and import stubs grow .text
        # after this point), so record the entries now and materialise the table once the layout has settled.  The
        # size is fixed by the entry count, which lets .rela.dyn hold its place while .got is still moving.
        $self->layout->get('.rela.dyn')->{size} = @rela_entries * 24;
        my $build_rela_dyn = sub {
            my $out = '';
            for my $entry (@rela_entries) {
                my ( $name, $sym_idx ) = @$entry;
                $out .= pack 'Q< Q< q<', $base + $self->import_rva($name), ( $sym_idx << 32 ) | $rel_type, 0;
            }
            return $out;
        };
        my $rela_dyn = $build_rela_dyn->();

        # GOT layout: [0]=reserved, [1]=DT_DEBUG, [2]=LINK_MAP, [3]=dlopen, [4]=dlsym, [5]=pthread_create, [6]=exit,
        # [7]=pthread_join, [8]=sched_setaffinity, [9]=pthread_mutex_lock, [10]=pthread_mutex_unlock,
        # [11]=pthread_cond_wait, [12]=pthread_cond_signal, [13]=pthread_cond_broadcast, [14]=_init_tls,
        # [15]=_rtld_call_init, [16]=pthread_detach, [17]=pthread_self, [18+]=dynamic extern functions
        # Compute total GOT slots needed: 3 reserved + max slot index from all imports
        my $max_got_offset = 0;
        for my $name (@imports) {
            my $off = $self->import_rva($name);
            $max_got_offset = $off if $off > $max_got_offset;
        }
        my $got_slots = int( $max_got_offset / 8 ) + 1;
        $got_slots = 64 if $got_slots < 64;    # minimum 512 bytes
        my $got = pack( 'Q<*', (0) x $got_slots );
        $self->layout->get('.got')->{size} = length($got);
        my $elf_hash = sub {
            my $name = shift;
            my $h    = 0;
            for my $c ( split //, $name ) {
                $h = ( $h << 4 ) + ord($c);
                $h &= 0xffffffff;
                my $g = $h & 0xf0000000;
                if ($g) { $h ^= ( $g >> 24 ); }
                $h &= 0x0fffffff;
            }
            return $h;
        };
        my $nbucket = 3;
        my $nchain  = $sym_idx;
        my @buckets = (0) x $nbucket;
        my @chains  = (0) x $nchain;
        for my $name ( sort keys %sym_indices ) {
            my $idx = $sym_indices{$name};
            my $h   = $elf_hash->($name);
            my $b   = $h % $nbucket;
            $chains[$idx] = $buckets[$b];
            $buckets[$b]  = $idx;
        }
        my $hash = pack 'L<*', $nbucket, $nchain, @buckets, @chains;
        $self->layout->get('.hash')->{size} = length($hash);
        my $gnu_hash_rva = 0;
        my $gnu_hash     = '';
        if ( $platform->is_dragonflybsd ) {

            # GNU hash table (DT_GNU_HASH / .gnu.hash) -- DragonFly ld-elf.so.2 requires it for TLS initialization (SYSV
            # .hash alone is insufficient).
            my $dl_new_hash = sub {
                my $name = shift;
                my $h    = 5381;
                for my $c ( split //, $name ) {
                    $h = ( ( $h << 5 ) + $h ) + ord($c);
                    $h &= 0xffffffff;
                }
                return $h;
            };
            my $gnu_nbucket   = 3;
            my $gnu_symndx    = 1;
            my $gnu_maskwords = 1;
            my $gnu_shift2    = 3;
            my $bloom         = 0;
            my @gnu_buckets   = (0) x $gnu_nbucket;
            my @gnu_chains    = (0) x ( $sym_idx - $gnu_symndx );
            {
                my %by_bucket;
                for my $name ( keys %sym_indices ) {
                    my $idx = $sym_indices{$name};
                    next if $idx < $gnu_symndx;
                    my $h = $dl_new_hash->($name);
                    push @{ $by_bucket{ $h % $gnu_nbucket } }, { idx => $idx, hash => $h };
                }
                for my $bucket ( keys %by_bucket ) {
                    my @syms = sort { $a->{idx} <=> $b->{idx} } @{ $by_bucket{$bucket} };
                    $gnu_buckets[$bucket] = $syms[0]->{idx};
                    for my $i ( 0 .. $#syms ) {
                        my $sym = $syms[$i];
                        my $val = $sym->{hash} & ~1;
                        $val |= 1 if $i == $#syms;
                        $gnu_chains[ $sym->{idx} - $gnu_symndx ] = $val;
                        $bloom |= ( 1 << ( $sym->{hash} % 64 ) ) | ( 1 << ( ( $sym->{hash} >> $gnu_shift2 ) % 64 ) );
                    }
                }
            }
            my $gnu_hash = pack 'L< L< L< L<', $gnu_nbucket, $gnu_symndx, $gnu_maskwords, $gnu_shift2;
            $gnu_hash .= pack 'Q<', $bloom;
            $gnu_hash .= pack 'L<*', @gnu_buckets, @gnu_chains;
            $self->layout->get('.gnu.hash')->{size} = length($gnu_hash);
            $gnu_hash_rva = $self->layout->get('.gnu.hash')->{rva};
        }
        $self->layout->get('.symtab')->{size} = length($dynsym);
        $self->layout->get('.strtab')->{size} = length($dynstr);
        $self->layout->calculate($page_align);
        my $dyn_rva  = $self->layout->get('.dynamic')->{rva};
        my $str_rva  = $self->layout->get('.dynstr')->{rva};
        my $sym_rva  = $self->layout->get('.dynsym')->{rva};
        my $hash_rva = $self->layout->get('.hash')->{rva};
        $gnu_hash_rva = $platform->is_dragonflybsd ? $self->layout->get('.gnu.hash')->{rva} : 0;
        my $rela_rva       = $self->layout->get('.rela.dyn')->{rva};
        my $got_rva_actual = $self->layout->get('.got')->{rva};

        # The entrance stub at the head of .text and the import stubs at its tail were baked with the layout that
        # existed before the inline setjmp/longjmp stubs and the import stubs themselves grew .text and moved .got.
        # Rebuild them now, once the layout above is final, so every baked GOT displacement points at a real slot.
        if ( $self->type eq 'exe' ) {
            my $got_exit = $self->import_rva('exit');
            my ( $got_init_tls, $got_rtld_call_init );
            if ( $platform->is_dragonflybsd ) {
                $got_init_tls       = $self->import_rva('_init_tls');
                $got_rtld_call_init = $self->import_rva('_rtld_call_init');
            }
            my ( $final_eh_rva, $final_got_register );
            if ( ( $platform->is_netbsd || $platform->is_haiku ) && exists $_extern_got_offsets->{'__register_frame'} ) {
                my $eh_sec = $self->layout->get('.eh_frame');
                if ($eh_sec) {
                    $final_eh_rva       = $eh_sec->{rva};
                    $final_got_register = $self->import_rva('__register_frame');
                }
            }
            my $stub = $self->_build_entry_stub( $platform, \%func_offsets, $self->layout->get('.text')->{rva},
                $got_exit, $got_init_tls, $got_rtld_call_init, $final_eh_rva, $final_got_register );
            substr( $text, 0, length($stub), $stub );
        }
        for my $pad (@import_patches) {
            my $text_rva_final = $self->layout->get('.text')->{rva};

            # Each stub must point at its own GOT slot, not the table base: the slot offsets are assigned per-import
            # when the stubs are generated, and .got has since moved, so re-resolve through the same map.
            my $got_slot = $self->import_rva( $pad->{name} );
            if ( $platform->is_x64 ) {
                my $disp32 = $got_slot - ( $text_rva_final + $pad->{ofs} + 6 );
                substr( $text, $pad->{ofs} + 2, 4, pack( 'l<', $disp32 ) );
            }
            elsif ( $platform->is_arm64 ) {
                require Brocken::Jenny::Codegen::ARM64::Inst;
                substr( $text, $pad->{ofs}, 4,
                    pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::adrp( 16, $got_slot, $text_rva_final + $pad->{ofs} ) ) );
                substr( $text, $pad->{ofs} + 4, 4, pack( 'V', Brocken::Jenny::Codegen::ARM64::Inst::ldr_64( 16, 16, $got_slot & 0xFFF ) ) );
            }
            elsif ( $platform->is_riscv64 ) {
                my $stub_rva = $text_rva_final + $pad->{ofs};
                my $diff     = $got_slot - $stub_rva;
                my $hi20     = ( $diff + 0x800 ) >> 12;
                my $lo12     = $diff & 0xFFF;
                my $auipc    = ( ( $hi20 & 0xFFFFF ) << 12 ) | ( 5 << 7 ) | 0x17;
                my $ld       = ( ( $lo12 & 0xFFF ) << 20 ) | ( 5 << 15 ) | ( 3 << 12 ) | ( 5 << 7 ) | 0x03;
                substr( $text, $pad->{ofs},     4, pack( 'V', $auipc ) );
                substr( $text, $pad->{ofs} + 4, 4, pack( 'V', $ld ) );
            }
        }

        # .got is pinned now (the entry stub and import patches above were baked against the settled layout), so
        # materialise the relocation table with the final slot addresses.
        $rela_dyn = $build_rela_dyn->();
        my $dynamic = '';

        # Dynamic section entries (d_tag, d_val/d_ptr):
        #   DT_NEEDED=1, DT_PLTGOT=3, DT_HASH=4, DT_STRTAB=5, DT_SYMTAB=6,
        #   DT_RELA=7, DT_RELASZ=8, DT_RELAENT=9, DT_STRSZ=10, DT_SYMENT=11
        for my $lib (@libs) {
            $dynamic .= pack( 'Q< Q<', 1, $str_off{$lib} );    # DT_NEEDED
        }
        $dynamic .= pack( 'Q< Q<', 4,          $base + $hash_rva );                                     # DT_HASH
        $dynamic .= pack( 'Q< Q<', 0x6ffffef5, $base + $gnu_hash_rva ) if $platform->is_dragonflybsd;
        $dynamic .= pack( 'Q< Q<', 5,          $base + $str_rva );                                      # DT_STRTAB
        $dynamic .= pack( 'Q< Q<', 6,          $base + $sym_rva );                                      # DT_SYMTAB
        $dynamic .= pack( 'Q< Q<', 10,         length($dynstr) );                                       # DT_STRSZ
        $dynamic .= pack( 'Q< Q<', 11,         24 );                                                    # DT_SYMENT (sizeof(Elf64_Sym))
        $dynamic .= pack( 'Q< Q<', 7,          $base + $rela_rva );                                     # DT_RELA
        $dynamic .= pack( 'Q< Q<', 8,          length($rela_dyn) );                                     # DT_RELASZ
        $dynamic .= pack( 'Q< Q<', 9,          24 );                                                    # DT_RELAENT (sizeof(Elf64_Rela))
        $dynamic .= pack( 'Q< Q<', 3,          $base + $got_rva_actual );                               # DT_PLTGOT

        # DT_DEBUG=0x15: inform dynamic linker to maintain r_debug pointer.
        # Value 0 means the linker initializes it at a platform-default slot.
        if ( $platform->is_dragonflybsd ) {
            $dynamic .= pack( 'Q< Q<', 0x15, 0 );
            my $init_sec = $self->layout->get('.init');
            my $fini_sec = $self->layout->get('.fini');
            $dynamic .= pack( 'Q< Q<', 12, $base + $init_sec->{rva} ) if $init_sec;
            $dynamic .= pack( 'Q< Q<', 13, $base + $fini_sec->{rva} ) if $fini_sec;
        }
        if ($is_pie) {

            # DT_GNU_PRELINKED=0x6ffffffb: flags=0x08000000 (DF_1_PIE)
            $dynamic .= pack( 'Q< Q<', 0x6ffffffb, 0x08000000 );
        }
        $dynamic .= pack( 'Q< Q<', 0, 0 );
        $self->layout->get('.dynamic')->{size} = length($dynamic);
        $self->layout->calculate($page_align);

        # Building the dynamic table can grow .dynstr/.dynsym and move .eh_frame after the earlier metadata pass. The
        # unwind pcrel fields must be baked against the final section addresses, so regenerate them once more now; their
        # byte lengths are base-independent and layout no longer changes after this point.
        if ($unwind_sections) {
            my $final_text   = $self->layout->get('.text');
            my $final_eh     = $self->layout->get('.eh_frame');
            my $final_hdr    = $self->layout->get('.eh_frame_hdr');
            my $final_lsda   = $self->layout->get('.gcc_except_table');
            my $final_unwind = $self->_generate_unwind_sections(
                $code_data, \%func_offsets, $platform, $entry_stub_len,
                $base + $final_text->{rva},
                $base + $final_eh->{rva},
                $base + $final_hdr->{rva},
                $final_lsda ? $base + $final_lsda->{rva} : 0
            );
            if ($final_unwind) {
                my %debug_data = %{ $self->debug_data };
                @debug_data{ keys $final_unwind->%* } = values $final_unwind->%*;
                $self->set_debug_data( \%debug_data );
            }
        }

        # The layout is final now, so the data symbols that carry a `.data` address can be given their real values. The
        # `.data` payload itself is written from the same final RVA further down, so the symbol and the pointer it holds
        # agree.
        if (%dynsym_value_fixups) {
            my $data_rva = $self->layout->get('.data')->{rva};
            for my $name ( sort keys %dynsym_value_fixups ) {
                my $fix = $dynsym_value_fixups{$name};
                substr( $dynsym, $fix->{off}, 8, pack( 'Q<', $base + $data_rva + $fix->{delta} ) );
            }
        }
        my $shstrtab = "\0";
        my %sh_name_off;
        for my $s ( $self->layout->sections ) {
            $sh_name_off{ $s->{name} } = length($shstrtab);
            $shstrtab .= $s->{name} . "\0";
        }
        $sh_name_off{'.shstrtab'} = length($shstrtab);
        $shstrtab .= ".shstrtab\0";
        $sh_name_off{'.note.GNU-stack'} = length($shstrtab);
        $shstrtab .= ".note.GNU-stack\0";
        my $sec_idx = 1;
        my %sec_indices;
        for my $s ( $self->layout->sections ) { $sec_indices{ $s->{name} } = $sec_idx++; }
        sysopen my $fh, $output_file, O_WRONLY | O_CREAT | O_TRUNC or die $!;
        binmode $fh;

        for my $s ( $self->layout->sections ) {
            my $payload = "\0" x $s->{size};
            if ( $s->{name} eq '.text' ) {
                $payload = $text;
            }
            elsif ( $s->{name} eq '.init' || $s->{name} eq '.fini' ) {
                $payload = "\xc3";
            }
            elsif ( $s->{name} eq '.rodata' ) {
                $payload = join( '', map { $self->rodata->{$_} } sort keys $self->rodata->%* );
                $s->{size} = length($payload);
            }
            elsif ( $s->{name} eq '.brk_sym' ) {
                $payload = $self->build_brk_sym() || ( "\0" x 4 );
            }
            elsif ( $s->{name} eq '.brk_line' ) {
                $payload = $self->build_brk_line() || ( "\0" x 16 );
            }
            elsif ( $s->{name} eq '.interp' ) {
                $payload = $interp;
            }
            elsif ( $s->{name} eq '.dynstr' ) {
                $payload = $dynstr;
            }
            elsif ( $s->{name} eq '.dynsym' || $s->{name} eq '.symtab' ) {
                $payload = $dynsym;
            }
            elsif ( $s->{name} eq '.strtab' ) {
                $payload = $dynstr;
            }
            elsif ( $s->{name} eq '.rela.dyn' ) {
                $payload = $rela_dyn;
            }
            elsif ( $s->{name} eq '.hash' ) {
                $payload = $hash;
            }
            elsif ( $s->{name} eq '.gnu.hash' ) {
                $payload = $gnu_hash;
            }
            elsif ( $s->{name} eq '.dynamic' ) {
                $payload = $dynamic;
            }
            elsif ( $s->{name} eq '.got' ) {
                $payload = $got;
            }
            elsif ( $s->{name} eq '.data' ) {
                if ( $platform->is_bsd && $s->{size} >= 32 ) {
                    my $empty_env_addr = $base + $s->{rva};
                    my $empty_str_addr = $base + $s->{rva} + 24;
                    $payload = pack( 'Q< Q< Q<', 0, $empty_env_addr, $empty_str_addr );
                }
                elsif ( $platform->is_haiku && $s->{size} >= 8 ) {
                    $payload = pack( 'L< L<', 4, 0 );
                }
            }
            elsif ( $s->{name} =~ /^\.(debug|eh_frame|gcc_except_table)/ ) {
                $payload = $self->debug_section( $s->{name} ) || "\0";
            }
            if ( length($payload) > $s->{size} ) {
                die sprintf "Internal error: %s payload (%d B) exceeds section size (%d B)", $s->{name}, length($payload), $s->{size};
            }
            my $actual_len = length($payload);
            $payload .= ( "\0" x ( $s->{size} - length($payload) ) ) if length($payload) < $s->{size};
            seek( $fh, $s->{off}, 0 );
            print $fh $payload;
            $s->{size} = $actual_len if $s->{name} =~ /^\.(debug|eh_frame|gcc_except_table)/;
        }
        my $shstrtab_off = tell($fh);
        print $fh $shstrtab;
        my $shoff = tell($fh);
        if ( my $align = 64 - ( $shoff % 64 ) ) {
            print $fh "\0" x $align;
            $shoff += $align;
        }
        my @shdrs = ();
        push @shdrs, pack( 'L< L< Q< Q< Q< Q< L< L< Q< Q<', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 );
        for my $s ( $self->layout->sections ) {
            my $type       = 1;
            my $flags      = 0;
            my $sh_link    = 0;
            my $sh_info    = 0;
            my $sh_entsize = 0;
            if ( $s->{name} eq '.text' ) {
                $flags = 6;
            }
            elsif ( $s->{name} eq '.init' || $s->{name} eq '.fini' ) {
                $flags = 6;
            }
            elsif ( $s->{name} eq '.rodata' ) {
                $type  = 1;
                $flags = 2;
            }
            elsif ( $s->{name} eq '.brk_sym' || $s->{name} eq '.brk_line' ) {
                $type  = 1;
                $flags = 2;
            }
            elsif ( $s->{name} eq '.data' ) {
                $flags = 3;
            }
            elsif ( $s->{name} eq '.interp' ) {
                $type  = 1;
                $flags = 2;
            }
            elsif ( $s->{name} eq '.dynstr' ) {
                $type  = 3;
                $flags = 2;
            }
            elsif ( $s->{name} eq '.dynsym' ) {
                $type       = 11;
                $flags      = 2;
                $sh_link    = $sec_indices{'.dynstr'} // 0;
                $sh_info    = 1;
                $sh_entsize = 24;
            }
            elsif ( $s->{name} eq '.symtab' ) {
                $type       = 2;
                $flags      = 0;
                $sh_link    = $sec_indices{'.strtab'} // 0;
                $sh_info    = 1;
                $sh_entsize = 24;
            }
            elsif ( $s->{name} eq '.strtab' ) {
                $type  = 3;
                $flags = 0;
            }
            elsif ( $s->{name} eq '.rela.dyn' ) {
                $type       = 4;
                $flags      = 2;
                $sh_link    = $sec_indices{'.dynsym'} // 0;
                $sh_entsize = 24;
            }
            elsif ( $s->{name} eq '.hash' ) {
                $type       = 5;
                $flags      = 2;
                $sh_link    = $sec_indices{'.dynsym'} // 0;
                $sh_entsize = 4;
            }
            elsif ( $s->{name} eq '.gnu.hash' ) {
                $type       = 0x6ffffff6;                     # SHT_GNU_HASH
                $flags      = 2;
                $sh_link    = $sec_indices{'.dynsym'} // 0;
                $sh_entsize = 0;
            }
            elsif ( $s->{name} eq '.dynamic' ) {
                $type       = 6;
                $flags      = ( $platform->is_dragonflybsd ) ? 2 : 3;
                $sh_link    = $sec_indices{'.dynstr'} // 0;
                $sh_entsize = 16;
            }
            elsif ( $s->{name} eq '.got' ) {
                $type       = 1;
                $flags      = 3;
                $sh_entsize = 8;
            }
            elsif ( $s->{name} =~ /^\.eh_frame/ || $s->{name} eq '.gcc_except_table' ) {
                $flags = 2;
            }
            elsif ( $s->{name} =~ /^\.debug/ ) {
                $flags = 0;
            }
            push @shdrs,
                pack(
                'L< L< Q< Q< Q< Q< L< L< Q< Q<',
                $sh_name_off{ $s->{name} },
                $type,     $flags, ( $flags & 2 ? $base + $s->{rva} : 0 ),
                $s->{off}, $s->{size}, $sh_link, $sh_info, 1, $sh_entsize
                );
        }
        my $shstrtab_idx = scalar(@shdrs);
        push @shdrs, pack( 'L< L< Q< Q< Q< Q< L< L< Q< Q<', $sh_name_off{'.shstrtab'}, 3, 0, 0, $shstrtab_off, length($shstrtab), 0, 0, 1, 0 );
        push @shdrs, pack( 'L< L< Q< Q< Q< Q< L< L< Q< Q<', $sh_name_off{'.note.GNU-stack'}, 1, 0, 0, 0, 0, 0, 1, 0 );
        seek( $fh, $shoff, 0 );
        print $fh $_ for @shdrs;
        my $separate_rodata = $platform->is_openbsd;
        my $num_ph          = $separate_rodata ? 6 : 5;
        $num_ph++ if $has_interp;
        $num_ph++ if $note_data;
        $num_ph++ if $pintable_data;
        $num_ph++ if $is_pie;
        my $eh_frame_hdr_sec = $self->layout->get('.eh_frame_hdr');
        $num_ph++ if $eh_frame_hdr_sec;
        $num_ph++ if $platform->is_freebsd;
        my @phdrs;
        my $extra_off = 64 + ( $num_ph * 56 );

        # PT_PHDR=6: program header table self-reference
        push @phdrs, pack 'L< L< Q< Q< Q< Q< Q< Q<', 6, 4, 64, $base + 64, $base + 64, $num_ph * 56, $num_ph * 56, 8;
        if ($has_interp) {
            my $interp_sec = $self->layout->get('.interp');

            # PT_INTERP=3
            push @phdrs, pack 'L< L< Q< Q< Q< Q< Q< Q<', 3, 4, $interp_sec->{off}, $base + $interp_sec->{rva}, $base + $interp_sec->{rva},
                $interp_sec->{size}, $interp_sec->{size}, 1;
        }
        my $dyn_sec = $self->layout->get('.dynamic');
        my $got_sec = $self->layout->get('.got');
        if ($separate_rodata) {
            my $rodata_sec = $self->layout->get('.rodata');

            # OpenBSD: separate R segment so .rodata is not mapped with PF_X
            my $text_p_off  = 0;
            my $text_p_size = $rodata_sec->{off};
            push @phdrs, pack 'L< L< Q< Q< Q< Q< Q< Q<', 1, 5, $text_p_off, $base, $base, $text_p_size, $text_p_size, $page_align;

            # PT_LOAD=1, flags=R(4): maps .rodata through .hash (read-only data)
            my $ro_p_off  = $rodata_sec->{off};
            my $ro_p_size = $dyn_sec->{off} - $ro_p_off;
            push @phdrs, pack 'L< L< Q< Q< Q< Q< Q< Q<', 1, 4, $ro_p_off, $base + $rodata_sec->{rva}, $base + $rodata_sec->{rva}, $ro_p_size,
                $ro_p_size, $page_align;
        }
        else {
            # Traditional 2 PT_LOAD segments (RX and RW) required by NetBSD ld.elf_so (nsegs == 2)
            my $rx_p_off  = 0;
            my $rx_p_size = $dyn_sec->{off};
            push @phdrs, pack 'L< L< Q< Q< Q< Q< Q< Q<', 1, 5, $rx_p_off, $base, $base, $rx_p_size, $rx_p_size, $page_align;
        }
        #
        my $rw_p_off = $dyn_sec->{off};
        my $rw_size  = ( $got_sec->{off} + $got_sec->{size} ) - $rw_p_off;

        # PT_LOAD=1, flags=RW(6): maps .dynamic through .got (GCC-style overlapping LOAD)
        push @phdrs,
            pack( 'L< L< Q< Q< Q< Q< Q< Q<', 1, 6, $rw_p_off, $base + $dyn_sec->{rva}, $base + $dyn_sec->{rva}, $rw_size, $rw_size, $page_align );

        # PT_DYNAMIC=2: points to .dynamic section
        push @phdrs,
            pack(
            'L< L< Q< Q< Q< Q< Q< Q<',
            2, 6, $dyn_sec->{off},
            $base + $dyn_sec->{rva},
            $base + $dyn_sec->{rva},
            $dyn_sec->{size}, $dyn_sec->{size}, 8
            );
        if ($is_pie) {

            # PT_GNU_RELRO=0x6474e552: make .dynamic read-only after relocation
            my $relro_start = $dyn_sec->{off} & ~( $page_align - 1 );
            my $relro_size  = ( $dyn_sec->{off} + $dyn_sec->{size} - $relro_start + $page_align - 1 ) & ~( $page_align - 1 );
            push @phdrs,
                pack(
                'L< L< Q< Q< Q< Q< Q< Q<',
                0x6474e552, 4, $relro_start,
                $base + ( $dyn_sec->{rva} & ~( $page_align - 1 ) ),
                $base + ( $dyn_sec->{rva} & ~( $page_align - 1 ) ),
                $relro_size, $relro_size, 1
                );
        }
        if ($note_data) {

            # PT_NOTE=4: ABI note
            push @phdrs,
                pack( 'L< L< Q< Q< Q< Q< Q< Q<', 4, 4, $extra_off, $base + $extra_off, $base + $extra_off, length($note_data), length($note_data),
                4 );
            $extra_off += length($note_data);
        }
        if ($pintable_data) {

            # PT_OPENBSD_PINTABLE=0x65a3dbe9: system call pinning table
            push @phdrs, pack 'L< L< Q< Q< Q< Q< Q< Q<', 0x65a3dbe9, 4, $extra_off, $base + $extra_off, $base + $extra_off, length($pintable_data),
                length($pintable_data), 4;
            $extra_off += length($pintable_data);
        }
        if ($eh_frame_hdr_sec) {

            # PT_GNU_EH_FRAME=0x6474e550: points to .eh_frame_hdr index for binary FDE lookup
            push @phdrs, pack 'L< L< Q< Q< Q< Q< Q< Q<', 0x6474e550, 4, $eh_frame_hdr_sec->{off}, $base + $eh_frame_hdr_sec->{rva},
                $base + $eh_frame_hdr_sec->{rva}, $eh_frame_hdr_sec->{size}, $eh_frame_hdr_sec->{size}, 4;
        }
        if ( $platform->is_freebsd ) {

            # PT_TLS=7: Creates a minimal thread-local storage segment.
            # Required on FreeBSD to trigger rtld TLS initialization.
            # On DragonFly this actually HARM: the kernel sets FS.base to an 8-byte zero-filled area from our PT_TLS,
            # but libc's sigblockall expects a full TCB there. Without PT_TLS the kernel leaves FS.base alone and rtld
            # manages it correctly (matching GCC's behavior).
            my $data_sec  = $self->layout->get('.data');
            my $tls_vaddr = $data_sec ? $base + $data_sec->{rva} : $base;
            my $tls_off   = $data_sec ? $data_sec->{off}         : 0;
            push @phdrs, pack 'L< L< Q< Q< Q< Q< Q< Q<', 7, 6, $tls_off, $tls_vaddr, $tls_vaddr, 0, 8, 8;
        }

        # PT_GNU_STACK=0x6474e551: flags=6 (RW, no exec) for non-executable stack
        push @phdrs, pack( 'L< L< Q< Q< Q< Q< Q< Q<', 0x6474e551, 6, 0, 0, 0, 0, 0, 0x10 );
        my $entry_point = $self->type eq 'shared' ? 0 : $base + $self->layout->get('.text')->{rva};

        # ELF64 header (e_ident + e_type/e_machine/e_version + e_entry/e_phoff/e_shoff + e_flags +
        # e_ehsize/e_phentsize/e_phnum/e_shentsize/e_shnum/e_shstrndx)
        # e_machine: EM_AARCH64=183, EM_RISCV=243, EM_X86_64=62
        # e_flags: RISC-V EF_RISCV_RVC=0x0004 (compressed insns), else 0
        my $ehdr = pack 'A4 C C C C C x7 S< S< L< Q< Q< Q< L< S< S< S< S< S< S<', "\x7fELF", 2, 1, 1, $osabi, 0, $elf_type,
            ( $platform->is_arm64 ? 183 : ( $platform->is_riscv64 ? 243 : 62 ) ), 1, $entry_point, 64, $shoff,
            ( $platform->is_riscv64 ? 0x0004 : 0 ), 64, 56, $num_ph, 64, scalar(@shdrs), $shstrtab_idx;
        seek $fh, 0, 0;
        print $fh $ehdr, @phdrs, $note_data, $pintable_data;
        close $fh;
        chmod 0755, $output_file;
        return $output_file;
    }
};
#
1;
