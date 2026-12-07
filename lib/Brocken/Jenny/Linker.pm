use v5.42;
use feature qw[class];
no warnings qw[experimental::class];
#
class Brocken::Jenny::Linker v0.0.1 {
    use Brocken::Jenny::Linker::Layout;
    use Brocken::Katsuro::Platform;

    # Sizes (in bytes) of the initial thread's stack written into the executable image. Only a PE optional header can
    # express them today (SizeOfStackReserve/SizeOfStackCommit); the other linkers accept the fields and ignore them,
    # since an ELF or Mach-O image carries no thread-stack size of its own. The reserve has to stay comfortably above
    # the 2 MiB runway the F17 stack guard seeds in _BROCKEN_ENTRY, which is why the default commit is sized to cover
    # the 1 MiB entry-stub heap on top of the frames. Brocken->new overrides both per instance.
    use constant DEFAULT_STACK_RESERVE => 0x400000;    # 4 MiB
    use constant DEFAULT_STACK_COMMIT  => 0x200000;    # 2 MiB
    field $stack_reserve : param : reader = DEFAULT_STACK_RESERVE;
    field $stack_commit  : param : reader = DEFAULT_STACK_COMMIT;
    field $_layout        : reader(layout);
    field $type           : param : reader = 'exe';
    field $debug_data     : reader = {};
    field $func_ranges    : reader = [];
    field $labels         : reader = {};
    field $exported_funcs : reader = [];
    field $preserved_regs : reader = [];
    field $frame_size     : reader = 0;
    field $timestamp      : reader = undef;
    field $debug_level    : reader = 0;
    field $rodata         : reader = {};
    field $line_entries   : reader = [];               # [ { offset => text_off, file => $str, line => $n, col => $n }, ... ]
    field $anchor_offset  : reader = 0;                # byte offset of Brocken::Runtime::_bt_anchor inside .text

    # Whether the compiled program reads @ARGV or %ENV. Only the Wasm linker needs it today, to add WASI imports just
    # for those modules; the setter lives on the shared base so Brocken->compile can report the fact unconditionally.
    field $uses_process_state : reader = 0;
    #
    method set_process_state_imports( $value = 1 ) { $uses_process_state = $value ? 1 : 0; }
    method set_preserved_regs($r) { $preserved_regs = $r; }
    method set_frame_size($s)     { $frame_size     = $s; }
    method set_rodata($r)         { $rodata         = $r; }
    method set_timestamp($t)      { $timestamp      = $t; }
    method set_line_entries($e)   { $line_entries   = $e; }
    method set_anchor_offset($o)  { $anchor_offset  = $o; }

    # The build stamp written into a linked image.  PE carries one (the COFF header and the export directory); ELF,
    # Mach-O, and Wasm write none, so only a PE link is time-varying.  An explicit set_timestamp wins, then
    # SOURCE_DATE_EPOCH, then the current wall clock.  A reproducible build therefore requires SOURCE_DATE_EPOCH (or
    # set_timestamp) on every target; without it a PE image embeds the time of the link.  A stamp of 0 is honored, so
    # `defined` rather than `||` guards the environment.
    method effective_timestamp() {
        return $timestamp              if defined $timestamp;
        return $ENV{SOURCE_DATE_EPOCH} if defined $ENV{SOURCE_DATE_EPOCH};
        return time();
    }
    # A linker can outlive one image (tests link several programs with one Brocken), and a later image may introduce a
    # section the first one did not have. Dropping the layout lets pre_layout rebuild it with the current section set.
    method clear_layout()         { $_layout = undef }
    method set_debug_data($d)     { $debug_data = $d; }
    method debug_section($name)   { return $self->debug_data->{$name} // ''; }
    method set_debug_level($l)    { $debug_level    = $l; }
    method set_func_ranges($r)    { $func_ranges    = $r; }
    method set_labels($l)         { $labels         = $l; }
    method set_exported_funcs($f) { $exported_funcs = $f; }
    #
    method entry_stub_len($platform) { return 0; }

    method rva_for($name) {
        return 0x1000 if $name eq '.text' && !defined $_layout;
        return $self->layout->get($name)->{rva};
    }
    method image_base() { return 0; }

    method brk_sym_size() {
        return 0 unless scalar $self->func_ranges->@*;
        my $count = scalar $self->func_ranges->@*;
        my $size  = 4 + 12 * $count;
        for my $fn ( $self->func_ranges->@* ) {
            $size += length( $fn->{name} ) + 1;
        }
        return $size;
    }

    method build_brk_sym() {
        return '' unless scalar $self->func_ranges->@*;
        my $count       = scalar $self->func_ranges->@*;
        my $strtab_base = 4 + 12 * $count;
        my $payload     = pack( 'V', $count );
        my $str_pool    = "";
        for my $fn ( sort { $a->{start} <=> $b->{start} } $self->func_ranges->@* ) {
            my $start_rva = $self->rva_for('.text') + $fn->{start};
            my $end_rva   = $self->rva_for('.text') + ( $fn->{end} // $fn->{start} );
            $payload  .= pack( 'V3', $start_rva, $end_rva, $strtab_base + length($str_pool) );
            $str_pool .= $fn->{name} . "\0";
        }
        return $payload . $str_pool;
    }

    method brk_line_size() {
        return 0 unless scalar $self->line_entries->@*;
        my %seen;
        my $str_size = 0;
        for my $e ( $self->line_entries->@* ) {
            my $f = $e->{file} // '';
            next if exists $seen{$f};
            $seen{$f} = 1;
            $str_size += length($f) + 1;
        }
        return 16 + 16 * scalar( $self->line_entries->@* ) + $str_size;
    }

    method build_brk_line() {
        return '' unless scalar $self->line_entries->@*;
        my @sorted     = sort { $a->{offset} <=> $b->{offset} } $self->line_entries->@*;
        my $count      = scalar @sorted;
        my $text_rva   = $self->rva_for('.text');
        my $anchor_rva = $text_rva + $self->anchor_offset;
        my $str_base   = 16 + 16 * $count;
        my $payload    = pack( 'V4', 0x42524B4C, $count, $text_rva, $anchor_rva );
        my $str_pool   = '';
        my %str_off;

        for my $e (@sorted) {
            my $f = $e->{file} // '';
            if ( !exists $str_off{$f} ) {
                $str_off{$f} = $str_base + length($str_pool);
                $str_pool .= $f . "\0";
            }
            $payload .= pack( 'V4', $text_rva + $e->{offset}, $str_off{$f}, $e->{line} // 0, $e->{col} // 0 );
        }
        return $payload . $str_pool;
    }

    # Prepares the memory and file layout for the binary.
    # This must handle different alignment requirements: - x86_64 ELF: 4KB (0x1000) - ARM64 ELF: 4KB (0x1000) on Linux,
    # 64KB (0x10000) on others for Android. - Mach-O (Apple Silicon): 16KB (0x4000). - PE (Windows): 512B (0x200) for
    # files, 4KB (0x1000) for memory.
    method pre_layout( $text_size, $data_size, $platform, $debug = 0 ) {
        my $page_align
            = $platform->is_macos ? ( $platform->is_arm64 ? 0x4000 : 0x1000 ) :
            $platform->is_windows ? 0x200 :
            $platform->is_arm64 ?
            ( $platform->is_linux ? 0x1000 : 0x10000 )    # 4KB for Linux ARM64, 64KB for others
            :
            0x1000;
        $_layout = Brocken::Jenny::Linker::Layout->new( file_align => $page_align, section_align => $page_align );
        $self->_setup_layout( $_layout, $text_size, $data_size, $platform, $platform->os, $debug );
        $_layout->calculate($page_align);
    }
    method _setup_layout( $l, $t, $d, $a, $o, $dbg = 0 )           {...}
    method write_bin( $filename, $text, $data, $arch, $os, $type ) {...}
    method import_rva($name)                                       {...}
};
#
1;
