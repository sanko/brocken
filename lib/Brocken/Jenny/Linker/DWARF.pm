use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
#
class Brocken::Jenny::Linker::DWARF v0.0.1 : isa(Brocken::Jenny::Linker) {
    field $source_locs           : param : reader;
    field $text_base             : param : reader;
    field $source_file           : param : reader //= 'source.brocken';
    field $source_files          : param : reader = undef;
    field $func_ranges           : param : reader = [];
    field $context_size          : param : reader = 64;
    field $class_info            : param : reader = {};
    field $debug                 : param : reader = 0;
    field $eh_frame_base         : param : reader = 0;
    field $eh_frame_hdr_base     : param : reader = 0;
    field $gcc_except_table_base : param : reader = 0;
    field $personality_addr      : param : reader = 0;
    field $arch                  : param : reader = 'x64';
    field $preserved_regs        : param : reader = [];
    field $platform              : param : reader = undef;    # Optional target Platform
    field @pubnames;

    # Unified DWARF register number resolver delegating to Katsuro::Platform::ABI
    method dwarf_reg_num($name) {
        if ( defined $platform ) {
            return $platform->abi->dwarf_reg_num($name);
        }

        # Fallback for older constructor calls: dynamically parse the platform from $arch
        my $parsed_platform = Brocken::Katsuro::Platform::parse($arch);
        return $parsed_platform->abi->dwarf_reg_num($name);
    }

    method build_all () {
        @$func_ranges    = @$func_ranges[ 0 .. 999 ]   if @$func_ranges > 1000;
        @$preserved_regs = @$preserved_regs[ 0 .. 63 ] if @$preserved_regs > 64;
        my $sections = {};
        if ( $self->debug >= 1 ) {
            $sections->{'.debug_line'} = $self->build_debug_line;
        }
        if ( $self->debug >= 2 ) {
            $sections->{'.debug_info'}   = $self->build_debug_info;
            $sections->{'.debug_abbrev'} = $self->build_debug_abbrev;
        }
        if ( $self->debug >= 3 && @$func_ranges ) {
            $sections->{'.debug_frame'}   = $self->build_debug_frame;
            $sections->{'.debug_aranges'} = $self->build_debug_aranges;
            if ( $self->eh_frame_base ) {
                my ( $lsda, $lsda_offsets )    = $self->build_gcc_except_table;
                my ( $eh_frame, $fde_offsets ) = $self->build_eh_frame($lsda_offsets);
                $sections->{'.eh_frame'}         = $eh_frame;
                $sections->{'.eh_frame_hdr'}     = $self->build_eh_frame_hdr($fde_offsets);
                $sections->{'.gcc_except_table'} = $lsda if length $lsda;
            }
        }
        if ( $self->debug >= 4 ) {
            my ( $names, $str ) = $self->build_debug_names;
            if ($names) {
                $sections->{'.debug_names'} = $names;
                $sections->{'.debug_str'}   = $str;
            }
        }
        return $sections;
    }

    # Generates the line number program.
    # Uses standard DWARF opcodes: - 0x02: Set Address (Extended) - 0x03: Advance Line (Signed) - 0x01: Copy (Append row
    # to matrix)
    method build_debug_line () {
        my @entries   = sort { $a->{offset} <=> $b->{offset} } @$source_locs;
        my $program   = '';
        my $prev_line = 1;
        my $prev_addr = $text_base;
        my $sf        = $self->source_files // [$source_file];
        my %file_idx  = map { $sf->[$_] => $_ + 1 } 0 .. $#$sf;
        my $prev_file = '';
        for my $e (@entries) {
            my $addr = $text_base + $e->{offset};
            my $line = $e->{line};
            my $file = $e->{file}       // $source_file;
            my $fidx = $file_idx{$file} // 1;

            # Emit DW_LNS_set_file when file changes
            if ( $file ne $prev_file ) {
                $program .= "\x04" . $self->_uleb($fidx);
                $prev_file = $file;
            }

            # Set Address (Opcode 0x02)
            $program .= "\x00" . $self->_uleb(9) . "\x02" . pack( 'Q<', $addr );

            # Advance Line (Opcode 0x03)
            $program .= "\x03" . $self->_sleb( $line - $prev_line );

            # Copy row (Opcode 0x01)
            $program .= "\x01";
            $prev_line = $line;
        }

        # End of sequence
        my $max_offset = 0;
        for my $fn (@$func_ranges) { $max_offset = $fn->{end} if ( $fn->{end} // 0 ) > $max_offset; }
        $program .= "\x00" . $self->_uleb(9) . "\x02" . pack( 'Q<', $text_base + $max_offset );
        $program .= "\x00" . $self->_uleb(1) . "\x01";

        # DWARF 5 Line Number Program Header
        my $header   = pack( 'C', 8 ) . pack( 'C', 0 );    # address_size=8, segment_selector_size=0
        my $prologue = pack( 'C', 1 ) . pack( 'C', 1 ) . pack( 'C', 1 ) . pack( 'c', -5 ) . pack( 'C', 14 ) . pack( 'C', 13 );
        $prologue .= pack( 'C*', 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1 );

        # Directory entry format count = 1 (DW_LNCT_path = 1, DW_FORM_string = 0x08)
        $prologue .= pack( 'C', 1 ) . $self->_uleb(1) . $self->_uleb(0x08);
        $prologue .= $self->_uleb(1) . ".\0";

        # File entry format count = 2 (DW_LNCT_path=1/string, DW_LNCT_directory_index=2/udata)
        $sf = $self->source_files // [$source_file];
        $prologue .= pack( 'C', 2 );
        $prologue .= $self->_uleb(1) . $self->_uleb(0x08);
        $prologue .= $self->_uleb(2) . $self->_uleb(0x0F);
        $prologue .= $self->_uleb( scalar @$sf );
        for my $f (@$sf) {
            $prologue .= "$f\0" . pack( 'C', 0 );
        }
        $prologue = pack( 'L<', length($prologue) ) . $prologue;
        my $total_len = length($header) + length($prologue) + length($program);
        return pack( 'L<', $total_len + 2 ) . pack( 'S<', 5 ) . $header . $prologue . $program;    # Version 5
    }

    # Defines abbreviations used in .debug_info to reduce redundant tags.
    method build_debug_abbrev () {
        my $abbrev = '';

        # Abbrev 1: DW_TAG_compile_unit (0x11)
        $abbrev .= $self->_uleb(1) . $self->_uleb(0x11) . $self->_uleb(1);
        $abbrev .= $self->_uleb(0x10) . $self->_uleb(0x17);                                        # DW_AT_stmt_list -> sec_offset
        $abbrev .= $self->_uleb(0x03) . $self->_uleb(0x08);                                        # DW_AT_name -> string
        $abbrev .= $self->_uleb(0x13) . $self->_uleb(0x0B);                                        # DW_AT_language -> data1
        $abbrev .= $self->_uleb(0x11) . $self->_uleb(0x01);                                        # DW_AT_low_pc -> addr
        $abbrev .= $self->_uleb(0x12) . $self->_uleb(0x01);                                        # DW_AT_high_pc -> addr
        $abbrev .= $self->_uleb(0x25) . $self->_uleb(0x08);                                        # DW_AT_producer -> string
        $abbrev .= $self->_uleb(0x1B) . $self->_uleb(0x08);                                        # DW_AT_comp_dir -> string
        $abbrev .= pack( 'CC', 0, 0 );

        # Abbrev 2: DW_TAG_base_type (0x24)
        $abbrev .= $self->_uleb(2) . $self->_uleb(0x24) . $self->_uleb(0);
        $abbrev .= $self->_uleb(0x03) . $self->_uleb(0x08);                                        # DW_AT_name -> string
        $abbrev .= $self->_uleb(0x0B) . $self->_uleb(0x0B);                                        # DW_AT_byte_size -> data1
        $abbrev .= $self->_uleb(0x3E) . $self->_uleb(0x0B);                                        # DW_AT_encoding -> data1
        $abbrev .= pack( 'CC', 0, 0 );

        # Abbrev 3: DW_TAG_subprogram (0x2E)
        $abbrev .= $self->_uleb(3) . $self->_uleb(0x2E) . $self->_uleb(1);                         # has_children = 1
        $abbrev .= $self->_uleb(0x03) . $self->_uleb(0x08);                                        # DW_AT_name
        $abbrev .= $self->_uleb(0x11) . $self->_uleb(0x01);                                        # low_pc
        $abbrev .= $self->_uleb(0x12) . $self->_uleb(0x01);                                        # high_pc
        $abbrev .= $self->_uleb(0x40) . $self->_uleb(0x18);                                        # DW_AT_frame_base -> exprloc
        $abbrev .= $self->_uleb(0x38) . $self->_uleb(0x0B);                                        # DW_AT_decl_file -> data1
        $abbrev .= $self->_uleb(0x6E) . $self->_uleb(0x08);                                        # DW_AT_linkage_name -> string
        $abbrev .= pack( 'CC', 0, 0 );

        # Abbrev 4: DW_TAG_formal_parameter (0x05) / Abbrev 5: DW_TAG_variable (0x34)
        for ( 4 .. 5 ) {
            $abbrev .= $self->_uleb($_) . $self->_uleb( $_ == 4 ? 0x05 : 0x34 ) . $self->_uleb(0);
            $abbrev .= $self->_uleb(0x03) . $self->_uleb(0x08);                                      # name -> string
            $abbrev .= $self->_uleb(0x02) . $self->_uleb(0x18);                                      # location -> exprloc
            $abbrev .= $self->_uleb(0x49) . $self->_uleb(0x13);                                      # type -> ref4
            $abbrev .= $self->_uleb(0x38) . $self->_uleb(0x0B);                                      # DW_AT_decl_file -> data1
            $abbrev .= $self->_uleb(0x39) . $self->_uleb(0x05);                                      # DW_AT_decl_line -> data2
            $abbrev .= $self->_uleb(0x3D) . $self->_uleb(0x0B);                                      # DW_AT_decl_column -> data1
            $abbrev .= $self->_uleb(0x34) . $self->_uleb(0x0B);                                      # DW_AT_artificial -> data1
            $abbrev .= pack( 'CC', 0, 0 );
        }

        # Abbrev 6: DW_TAG_structure_type (0x13) with children
        $abbrev .= $self->_uleb(6) . $self->_uleb(0x13) . $self->_uleb(1);
        $abbrev .= $self->_uleb(0x03) . $self->_uleb(0x08);                  # DW_AT_name -> string
        $abbrev .= $self->_uleb(0x0B) . $self->_uleb(0x0B);                  # DW_AT_byte_size -> data1
        $abbrev .= pack( 'CC', 0, 0 );

        # Abbrev 7: DW_TAG_member (0x0D) no children
        $abbrev .= $self->_uleb(7) . $self->_uleb(0x0D) . $self->_uleb(0);
        $abbrev .= $self->_uleb(0x03) . $self->_uleb(0x08);                  # DW_AT_name -> string
        $abbrev .= $self->_uleb(0x49) . $self->_uleb(0x13);                  # DW_AT_type -> ref4
        $abbrev .= $self->_uleb(0x38) . $self->_uleb(0x0B);                  # DW_AT_data_member_location -> data1
        $abbrev .= pack( 'CC', 0, 0 );
        $abbrev .= "\x00";
        return $abbrev;
    }

    method build_debug_info () {
        my $max_pc = 0;
        for my $fn (@$func_ranges) { $max_pc = $fn->{end} if ( $fn->{end} // 0 ) > $max_pc; }
        my $cu_body = '';
        $cu_body
            .= $self->_uleb(1) . pack( 'L<', 0 ) . "$source_file\0" . pack( 'C', 2 ) . pack( 'Q<', $text_base ) . pack( 'Q<', $text_base + $max_pc );
        $cu_body .= "Brocken v0.1\0";                                        # DW_AT_producer
        $cu_body .= ".\0";                                                   # DW_AT_comp_dir
        my $CU_HEADER_SIZE = 12;
        my $type_off       = {};

        for my $t (
            [ 'Int',          5 ],
            [ 'Bool',         2 ],
            [ 'String',       1 ],
            [ 'Any',          1 ],
            [ 'chan',         1 ],
            [ 'thread',       1 ],
            [ 'shared',       1 ],
            [ 'mutex',        1 ],
            [ 'condvar',      1 ],
            [ 'rwlock',       1 ],
            [ 'barrier',      1 ],
            [ 'ptr',          1 ],
            [ 'Array',        1 ],
            [ 'Atomic<i64>',  1 ],
            [ 'Atomic<u64>',  1 ],
            [ 'Atomic<bool>', 1 ],
            [ 'Atomic<ptr>',  1 ]
        ) {
            $type_off->{ $t->[0] } = $CU_HEADER_SIZE + length($cu_body);
            $cu_body .= $self->_uleb(2) . "$t->[0]\0" . pack( 'CC', 8, $t->[1] );
        }

        # Emit DW_TAG_structure_type DIEs for each class in class_info (level >= 4)
        if ( $self->debug >= 4 ) {
            for my $cn ( sort keys %$class_info ) {
                my $cd = $class_info->{$cn};
                next unless ref $cd eq 'HASH' && exists $cd->{fields};
                $type_off->{$cn} = $CU_HEADER_SIZE + length($cu_body);
                $cu_body .= $self->_uleb(6);                        # abbrev 6: structure_type
                $cu_body .= "$cn\0";
                $cu_body .= pack( 'C', $cd->{total_size} // 8 );    # DW_AT_byte_size
                for my $fd ( $cd->{fields}->@* ) {
                    my $ftype = $type_off->{ $fd->{type} } // $type_off->{Any};
                    $cu_body .= $self->_uleb(7);                     # abbrev 7: member
                    $cu_body .= "$fd->{name}\0";
                    $cu_body .= pack( 'L<', $ftype );                # DW_AT_type -> ref4
                    $cu_body .= pack( 'C',  $fd->{offset} // 0 );    # DW_AT_data_member_location
                }
                $cu_body .= "\x00";                                  # end children
            }
        }
        my $sf       = $self->source_files // [$source_file];
        my %file_idx = map { $sf->[$_] => $_ + 1 } 0 .. $#$sf;
        for my $fn ( sort { $a->{start} <=> $b->{start} } @$func_ranges ) {
            my $die_off = $CU_HEADER_SIZE + length($cu_body);
            push @pubnames, { offset => $die_off, name => ( $fn->{name} =~ s/^M_//r ) };
            $cu_body .= $self->_uleb(3);
            $cu_body .= "$fn->{name}\0";
            $cu_body .= pack( 'Q<', $text_base + $fn->{start} );
            $cu_body .= pack( 'Q<', $text_base + ( $fn->{end} // $fn->{start} ) );

            # frame_base (DW_AT_frame_base: RBP on x64, X29 on ARM64, S0/FP on RISCV64)
            my $fb = pack( 'C', 0x70 + ( $arch =~ /aarch64|arm64/i ? 29 : ( $arch =~ /riscv/i ? 8 : 6 ) ) ) . "\x00";
            $cu_body .= $self->_uleb( length($fb) ) . $fb;

            # DW_AT_decl_file
            my $f_idx = $file_idx{ $fn->{source_file} // $source_file } // 1;
            $cu_body .= pack( 'C', $f_idx );

            # DW_AT_linkage_name
            $cu_body .= "$fn->{name}\0";

            # Parameter and Local Variable DIEs
            for my $v ( @{ $fn->{params} // [] }, @{ $fn->{locals} // [] } ) {
                $cu_body .= $self->_uleb( exists $v->{slot} ? 5 : 4 );
                ( my $n = $v->{name} ) =~ s/^\$//;
                $cu_body .= "$n\0";

                # Variable Location (DW_OP_fbreg + sleb128 offset)
                my $loc = "\x91" . $self->_sleb( -$v->{slot} );
                $cu_body .= $self->_uleb( length($loc) ) . $loc;
                $cu_body .= pack( 'L<', $type_off->{ $v->{type} } // $type_off->{Any} );
                $cu_body .= pack( 'C',  $f_idx );                                          # DW_AT_decl_file
                $cu_body .= pack( 'S<', $v->{line}       // 0 );                           # DW_AT_decl_line
                $cu_body .= pack( 'C',  $v->{col}        // 0 );                           # DW_AT_decl_column
                $cu_body .= pack( 'C',  $v->{artificial} // 0 );                           # DW_AT_artificial
            }
            $cu_body .= "\x00";                                                            # end subprogram
        }
        $cu_body .= "\x00";

        # DWARF 5 Info Header: length(4), version=5(2), unit_type=1(1), addr_size=8(1), abbrev_offset=0(4)
        return pack( 'L< S< C C L<', length($cu_body) + 8, 5, 1, 8, 0 ) . $cu_body;
    }

    # DWARF v5 Case-Folding DJB Hash Function
    method _djb_hash($name) {
        my $hash = 5381;
        for my $char ( split //, lc($name) ) {
            my $code = ord($char);
            $hash = ( ( $hash << 5 ) + $hash ) + $code;
            $hash &= 0xFFFFFFFF;    # Clamp to 32-bit unsigned
        }
        return $hash;
    }

    method build_debug_names() {
        return () unless @pubnames;

        # 1. Build dedicated .debug_str table
        my $debug_str = "\x00";
        my %str_offsets;
        for my $pn (@pubnames) {
            next if exists $str_offsets{ $pn->{name} };
            $str_offsets{ $pn->{name} } = length($debug_str);
            $debug_str .= $pn->{name} . "\x00";
        }
        while ( length($debug_str) % 4 != 0 ) { $debug_str .= "\x00"; }

        # 2. Hash and sort name targets
        my @sorted;
        my $bucket_count = scalar @pubnames;
        for my $pn (@pubnames) {
            my $name   = $pn->{name};
            my $hash   = $self->_djb_hash($name);
            my $bucket = $hash % $bucket_count;
            push @sorted, { name => $name, offset => $pn->{offset}, hash => $hash, bucket => $bucket };
        }
        @sorted = sort { $a->{bucket} <=> $b->{bucket} || $a->{name} cmp $b->{name} } @sorted;

        # 3. Build Bucket and Hash Tables
        my @buckets    = (0) x $bucket_count;
        my $hashes_bin = "";
        for my $i ( 0 .. $#sorted ) {
            my $s = $sorted[$i];
            if ( $buckets[ $s->{bucket} ] == 0 ) {
                $buckets[ $s->{bucket} ] = $i + 1;    # 1-based index
            }
            $hashes_bin .= pack( 'V', $s->{hash} );
        }
        my $buckets_bin = pack( 'V*', @buckets );

        # 4. Build Abbreviation Table
        my $abbrev_data = "";
        $abbrev_data .= $self->_uleb(1);       # abbrev code
        $abbrev_data .= $self->_uleb(0x2E);    # DW_TAG_subprogram
        $abbrev_data .= $self->_uleb(1);       # DW_IDX_compile_unit
        $abbrev_data .= $self->_uleb(0x0B);    # DW_FORM_data1 (1-byte index)
        $abbrev_data .= $self->_uleb(3);       # DW_IDX_die_offset
        $abbrev_data .= $self->_uleb(0x13);    # DW_FORM_ref4 (4-byte offset into .debug_info)
        $abbrev_data .= pack( 'CC', 0, 0 );    # terminate attributes
        $abbrev_data .= "\x00";                # terminate abbrevs

        # 5. Build Entry Pool and collect offsets
        my $entry_pool = "";
        my @entry_offsets;
        for my $s (@sorted) {
            push @entry_offsets, length($entry_pool);
            $entry_pool .= pack( 'C C L< C', 1, 0, $s->{offset}, 0 );    # [code=1, cu=0, offset, terminator=0]
        }

        # 6. Build Name Table
        my $string_offsets_bin = "";
        my $entry_offsets_bin  = "";
        for my $i ( 0 .. $#sorted ) {
            my $s = $sorted[$i];
            $string_offsets_bin .= pack( 'V', $str_offsets{ $s->{name} } );
            $entry_offsets_bin  .= pack( 'V', $entry_offsets[$i] );
        }

        # 7. Compilation Unit List
        my $cu_list_bin = pack( 'V', 0 );    # 1 CU at offset 0

        # 8. Assemble Header & Body
        my $aug_str      = "BRK\x00";
        my $header_fixed = pack( 'S< S< V4', 5, 0, 1, 0, 0, $bucket_count );
        my $header_var   = pack( 'V3', scalar(@sorted), length($abbrev_data), length($aug_str) ) . $aug_str;
        my $body         = $cu_list_bin . $buckets_bin . $hashes_bin . $string_offsets_bin . $entry_offsets_bin . $abbrev_data . $entry_pool;
        my $total_len    = length($header_fixed) + length($header_var) + length($body);
        return ( pack( 'L<', $total_len ) . $header_fixed . $header_var . $body, $debug_str );
    }

    method build_debug_aranges () {
        my $max_pc = 0;
        for my $fn (@$func_ranges) { $max_pc = $fn->{end} if ( $fn->{end} // 0 ) > $max_pc; }
        my $body = pack( 'Q< Q<', $text_base, $max_pc );
        $body .= pack( 'Q< Q<', 0, 0 );
        my $header = pack( 'S< L< C C', 2, 0, 8, 0 );

        # Padding to 16-byte boundary
        my $pad = ( 16 - ( ( length($header) + 4 ) % 16 ) ) % 16;
        return pack( 'L<', length($header) + $pad + length($body) ) . $header . ( "\0" x $pad ) . $body;
    }

    method build_debug_pubnames ( $info_len = 0 ) {
        my $body = '';
        for my $pn (@pubnames) { $body .= pack( 'L<', $pn->{offset} ) . "$pn->{name}\0"; }
        $body .= pack( 'L<', 0 );
        return pack( 'L< S< L< L<', length($body) + 10, 2, 0, $info_len ) . $body;
    }

    # Unsigned LEB128 encoding (Variable length integer)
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

    # Signed LEB128 encoding
    method _sleb ($v) {
        require POSIX;
        my $out = '';
        while (1) {
            my $byte = $v & 0x7f;
            $v = POSIX::floor( $v / 128 );
            if ( ( $v == 0 && !( $byte & 0x40 ) ) || ( $v == -1 && ( $byte & 0x40 ) ) ) {
                $out .= pack( 'C', $byte );
                last;
            }
            $out .= pack( 'C', $byte | 0x80 );
        }
        return $out;
    }

    # Emit the DW_CFA_advance_loc opcode for a byte delta, widening when the compact form cannot hold it.
    method _advance_loc ($delta) {
        return ''                          if $delta <= 0;
        return pack( 'C', 0x40 | $delta )  if $delta < 64;
        return pack( 'CC', 0x02, $delta )  if $delta < 256;
        return pack( 'CS<', 0x03, $delta ) if $delta < 65536;
        return pack( 'CL<', 0x04, $delta );
    }

    # Turn a codegen unwind descriptor into CFI instructions. The descriptor records the frame state at each prologue
    # transition, so the linker no longer has to guess a single CFA rule for the whole function.
    method _frame_cfi ($fn) {
        my $frame = $fn->{unwind}{frame};
        return undef unless $frame && $frame->{cfa_rows} && $frame->{cfa_rows}->@*;
        my @events;
        for my $row ( $frame->{cfa_rows}->@* ) {
            push @events,
                {
                offset => $row->{offset},
                rank   => 0,
                bytes  => "\x0C" . $self->_uleb( $self->dwarf_reg_num( $row->{reg} ) // 0 ) . $self->_uleb( $row->{cfa_offset} )
                };
        }
        for my $reg ( $frame->{saved_regs}->@* ) {
            my $reg_num = $self->dwarf_reg_num( $reg->{reg} );
            next unless defined $reg_num;
            my $factored = -$reg->{cfa_offset} / 8;
            next unless $factored == int($factored) && $factored > 0;
            push @events, { offset => $reg->{at} // 0, rank => 1, bytes => pack( 'C', 0x80 | $reg_num ) . $self->_uleb($factored) };
        }
        @events = sort { $a->{offset} <=> $b->{offset} || $a->{rank} <=> $b->{rank} } @events;
        my $out      = '';
        my $position = 0;
        for my $event (@events) {
            $out .= $self->_advance_loc( $event->{offset} - $position ) if $event->{offset} > $position;
            $out .= $event->{bytes};
            $position = $event->{offset} if $event->{offset} > $position;
        }
        return $out;
    }

    # Call Frame Information (CFI) for stack unwinding.
    method build_debug_frame () {

        # Basic CIE (Common Information Entry) - code_alignment_factor: 1 - data_alignment_factor: -8 -
        # return_address_register: 16 (x64), 30 (ARM64), or 1 (RISC-V ra)
        my $cie_ra   = $arch =~ /aarch64|arm64/i ? 30 : ( $arch eq 'riscv64' ? 1 : 16 );
        my $cie_cfa  = $arch =~ /aarch64|arm64/i ? 31 : ( $arch eq 'riscv64' ? 2 : 7 );
        my $cie_fp   = $arch =~ /aarch64|arm64/i ? 29 : ( $arch eq 'riscv64' ? 8 : 6 );
        my $cie_body = pack( 'C', 3 ) . "\0" . $self->_uleb(1) . $self->_sleb(-8);
        $cie_body .= pack( 'C', $cie_ra );

        # Initial instructions: DW_CFA_def_cfa (0x0C) SP+8
        $cie_body .= "\x0C" . $self->_uleb($cie_cfa) . $self->_uleb(8);

        # Tell DWARF where the return address is saved (offset 1 * -8 from CFA)
        # DW_CFA_offset (0x80 | reg)
        if ( $arch eq 'x64' || $arch eq 'riscv64' ) {
            $cie_body .= pack( 'C', 0x80 | $cie_ra ) . $self->_uleb(1);
        }
        my $cie_pad = ( 8 - ( ( length($cie_body) + 8 ) % 8 ) ) % 8;
        $cie_body .= "\0" x $cie_pad;
        my $data = pack( 'L<', length($cie_body) + 4 ) . pack( 'L<', 0xFFFFFFFF ) . $cie_body;

        # FDE (Frame Description Entry) per function
        for my $fn (@$func_ranges) {
            my $instr = $self->_frame_cfi($fn);
            unless ( defined $instr ) {

                # Legacy fallback for callers that supply only function ranges and a flat context size.
                $instr = "\x0C" . $self->_uleb($cie_fp) . $self->_uleb( $context_size + 8 );
                my $offset_from_cfa = -16;
                for my $r (@$preserved_regs) {
                    my $reg_num      = $self->dwarf_reg_num($r) // 0;
                    my $factored_off = $offset_from_cfa / -8;
                    $instr .= pack( 'C', 0x80 | $reg_num ) . $self->_uleb($factored_off);
                    $offset_from_cfa -= 8;
                }
            }
            my $fde_body = pack( 'Q< Q<', $text_base + $fn->{start}, $fn->{end} - $fn->{start} ) . $instr;
            my $fde_pad  = ( 8 - ( ( length($fde_body) + 8 ) % 8 ) ) % 8;
            $fde_body .= "\0" x $fde_pad;
            $data     .= pack( 'L<', length($fde_body) + 4 ) . pack( 'L<', 0 ) . $fde_body;
        }
        return $data;
    }

    # Private LSDA consumed by Brocken::__eh_personality. This is deliberately not GCC's action-prefix encoding: the
    # personality is generated from Brocken source and reads these fixed records directly. The linker builds this table
    # twice so the second pass can use the real section base; the record sizes do not depend on those addresses, so the
    # placeholder pass reserves the right amount of space.
    #
    # Every record still starts with 0xFF (DW_EH_PE_omit), the LPStart encoding a real LSDA would carry. LLVM
    # libunwind (FreeBSD's system unwinder) logs "lsda at ... does not start with 0xFF" from
    # _Unwind_GetLanguageSpecificData whenever it sees another first byte, which pollutes stderr for every caught
    # exception. Seven reserved bytes follow so the 64-bit magic and site records stay naturally aligned; the
    # personality skips all eight.
    #
    # Site ranges and landings are stored as signed offsets from this record. Absolute virtual addresses only work when
    # the image loads at its link-time base; Haiku builds PIE executables, so the runtime address differs by the load
    # bias. An offset from the record is bias-invariant because the personality adds it to the record's runtime address.
    # Returns ($data, \%offsets_by_function), with offsets relative to .gcc_except_table.
    method build_gcc_except_table () {
        return ( '', {} ) unless $gcc_except_table_base && $personality_addr;
        my $data = '';
        my %offsets;
        for my $fn (@$func_ranges) {
            my $regions = $fn->{unwind}{regions} // [];
            next unless @$regions;
            my $off      = length($data);
            my $record   = $gcc_except_table_base + $off;
            my $sites    = '';
            my $fn_start = $fn->{start} // 0;
            for my $region (@$regions) {
                for my $range ( $region->{ranges}->@* ) {
                    my $action = $region->{has_catch} ? 1 : ( $region->{has_finally} ? 2 : 0 );
                    next unless $action;

                    # Codegen records these as offsets inside the function blob; expand them to virtual addresses here,
                    # then rebase them onto the record so a PIE load bias cancels out when the personality adds them.
                    my $start   = $text_base + $fn_start + $range->{start} - $record;
                    my $end     = $text_base + $fn_start + $range->{end} - $record;
                    my $landing = $text_base + $fn_start + ( $region->{landing} // 0 ) - $record;
                    $sites .= pack( 'q< q< q< L< L<', $start, $end, $landing, $action, 0 );
                }
            }
            next unless length $sites;
            my $count = length($sites) / 32;
            $data .= "\xFF" . ( "\0" x 7 ) . pack( 'L< L<', 0x424B4C53, $count ) . $sites;
            $data .= "\0" x ( ( 8 - ( length($data) % 8 ) ) % 8 );
            $offsets{ $fn->{name} } = $off;
        }
        return ( $data, \%offsets );
    }

    # Exception Handling frame used by libgcc's unwinder.
    # Returns ($data, \@fde_offsets) where fde_offsets are byte offsets within .eh_frame.
    method build_eh_frame ( $lsda_offsets = {} ) {
        return ( '', [] ) unless $eh_frame_base;
        my $reg             = $arch =~ /aarch64|arm64/i ? 30 : ( $arch eq 'riscv64' ? 1 : 16 );
        my $cfa             = $arch =~ /aarch64|arm64/i ? 31 : ( $arch eq 'riscv64' ? 2 : 7 );
        my $fpr             = $arch =~ /aarch64|arm64/i ? 29 : ( $arch eq 'riscv64' ? 8 : 6 );
        my $has_personality = $personality_addr ? 1 : 0;

        # CIE. Without a generated personality this stays 'zR' for the synthetic DWARF tests and the metadata-only
        # phase. The native dispatcher uses 'zPLR': P describes the pcrel personality pointer, L the LSDA encoding,
        # and R the pcrel FDE/initial-location encoding.
        my $cie_body;
        if ($has_personality) {

            # Augmentation data is the pcrel personality pointer followed by the LSDA pointer encoding. `R` needs no
            # data byte: it only tells the unwinder how the FDE's initial location is encoded. The personality uses the
            # direct pcrel form (0x1B), not the GOT-indirect form, so libgcc calls the function at the resolved address.
            my $prefix     = pack( 'C', 1 ) . "zPLR\0" . $self->_uleb(1) . $self->_sleb(-8) . pack( 'C', $reg ) . $self->_uleb(7);
            my $pers_field = $eh_frame_base + 8 + length($prefix) + 1;
            $cie_body = $prefix . "\x1B" . pack( 'l<', $personality_addr - $pers_field ) . "\x1B\x1B";
        }
        else {
            $cie_body = pack( 'C', 1 ) . "zR\0" . $self->_uleb(1) . $self->_sleb(-8);
            $cie_body .= pack( 'C', $reg );
            $cie_body .= $self->_uleb(1) . "\x1B";
        }

        # Initial instructions: def_cfa SP+8, offset ra at cfa-8
        $cie_body .= "\x0C" . $self->_uleb($cfa) . $self->_uleb(8);
        $cie_body .= pack( 'C', 0x80 | $reg ) . $self->_uleb(1);
        my $cie_pad = ( 4 - ( ( length($cie_body) + 4 ) % 4 ) ) % 4;
        $cie_body .= "\0" x $cie_pad;
        my $data = pack( 'L<', length($cie_body) + 4 ) . pack( 'L<', 0 ) . $cie_body;
        my @fde_offsets;
        for my $fn (@$func_ranges) {
            my $fn_start = $fn->{start};
            my $fn_len   = ( $fn->{end} // $fn->{start} + 1 ) - $fn->{start};
            my $instr    = $self->_frame_cfi($fn);
            unless ( defined $instr ) {
                $instr = "\x0C" . $self->_uleb($fpr) . $self->_uleb( $context_size + 8 );
                for my $r (@$preserved_regs) {
                    my $reg_num      = $self->dwarf_reg_num($r) // 0;
                    my $factored_off = -16 / -8;
                    $instr .= pack( 'C', 0x80 | $reg_num ) . $self->_uleb($factored_off);
                }
            }
            my $fde_offset = length($data);

            # The CIE declares pcrel|sdata4 (0x1B), so initial_location is relative to the address of the field that
            # holds it, not a raw file offset. For .eh_frame the CIE pointer is the positive distance from the CIE to
            # this field. With the z augmentation the augmentation field follows the address range.
            # Layout after the length word: CIE pointer(4), pcrel start(4), range(4), augmentation length(1),
            # optional pcrel LSDA pointer(4), CFI.
            my $initial_loc_field = $eh_frame_base + $fde_offset + 8;
            my $pcrel_start       = ( $text_base + $fn_start ) - $initial_loc_field;

            # A CIE that declares L makes libgcc read a pcrel LSDA word from every FDE, even when the frame has no
            # handler table. Encode a null LSDA for those frames; omitting the word makes libgcc decode the first CFI
            # bytes as the LSDA pointer and hand the personality garbage. Without a personality the CIE stays zR and
            # the augmentation is empty, as it was before the native dispatcher was introduced.
            my $augmentation = "\0";
            if ($has_personality) {
                my $aug_field = $eh_frame_base + $fde_offset + 17;
                my $lsda_addr = 0;
                if ( exists $lsda_offsets->{ $fn->{name} } ) {
                    $lsda_addr = $gcc_except_table_base + $lsda_offsets->{ $fn->{name} };
                }
                $augmentation = $self->_uleb(4) . pack( 'l<', $lsda_addr - $aug_field );
            }
            my $fde_body = pack( 'l<', $pcrel_start ) . pack( 'L<', $fn_len ) . $augmentation . $instr;
            my $fde_pad  = ( 4 - ( ( length($fde_body) + 4 ) % 4 ) ) % 4;
            $fde_body .= "\0" x $fde_pad;
            push @fde_offsets, $fde_offset;
            $data .= pack( 'L<', length($fde_body) + 4 ) . pack( 'L<', $fde_offset + 4 ) . $fde_body;
        }

        # A zero-length record closes the table. The PT_GNU_EH_FRAME lookup uses the header's FDE count and never
        # needs it, but __register_frame walks the records linearly until it sees this terminator. NetBSD and Haiku
        # rely on that registered path because their libgcc has no dl_iterate_phdr lookup.
        $data .= pack( 'L<', 0 );
        return ( $data, \@fde_offsets );
    }

    # .eh_frame_hdr: binary search index for .eh_frame FDEs.
    # Uses the LSB-native encodings gcc emits so readelf and glibc's unwinder can decode it: pcrel|sdata4 for the
    # .eh_frame pointer, udata4 for the count, and datarel|sdata4 for both columns of the search table. The previous
    # absptr (0x00) encoding produced 64-bit pointers that binutils rejects with "unable to read eh_frame_ptr field".
    method build_eh_frame_hdr ($fde_offsets) {
        return '' unless $eh_frame_base;
        my @table;
        for my $i ( 0 .. $#$func_ranges ) {
            my $fn = $func_ranges->[$i];

            # The search table's FDE address points at the FDE's length field, matching GCC/libgcc. Pointing at the CIE
            # word four bytes later makes libgcc read the CIE pointer as the FDE length and walk corrupted CFI.
            push @table, { initial_loc => $text_base + $fn->{start}, fde_addr => $eh_frame_base + $fde_offsets->[$i] };
        }
        @table = sort { $a->{initial_loc} <=> $b->{initial_loc} } @table;
        my $hdr = pack( 'C4', 1, 0x1B, 0x03, 0x3B );
        $hdr .= pack( 'l<',    $eh_frame_base - ( $eh_frame_hdr_base + 4 ) );
        $hdr .= pack( 'L<',    scalar @table );
        $hdr .= pack( 'l< l<', $_->{initial_loc} - $eh_frame_hdr_base, $_->{fde_addr} - $eh_frame_hdr_base ) for @table;
        return $hdr;
    }
};
#
1;
