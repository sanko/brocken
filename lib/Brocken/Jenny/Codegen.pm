use v5.42;

package Brocken::Jenny::Codegen v0.0.1 {

    #~ use Brocken::Jenny::Codegen::X86_64;
    #~ use Brocken::Jenny::Codegen::ARM64;
    #~ use Brocken::Jenny::Codegen::RISCV64;
    #~ use Brocken::Jenny::Codegen::Wasm;

    # Native EH has two x86-64 dispatchers: libgcc's _Unwind_* API on ELF and Windows SEH on PE. Every other target keeps
    # SJLJ/inert EH, so its core runtime must not emit any native helper. Shared here because each architecture has its
    # own emit_functions and all four backends need the same decision.
    sub _native_eh_kind($platform) {
        return undef unless $platform && $platform->can('is_x64') && $platform->is_x64 && $platform->can('format');
        return 'libgcc' if $platform->format eq 'elf';
        return 'seh'    if $platform->format eq 'pe';
        return undef;
    }

    sub _native_eh_active($platform) {
        return _native_eh_kind($platform) ? 1 : 0;
    }

    # Output customizations are grouped under one compiler option so future image-shaping choices have a stable home.
    # strip_runtime_lines is on by default: runtime source locations dominate .brk_line in small programs, and function
    # names remain in .brk_sym for the backtrace fallback. Pass 0 to restore the old full line table.
    my %OUTPUT_DEFAULTS = ( strip_runtime_lines => 1 );

    sub normalize_output_options($opts = {}) {
        return { %OUTPUT_DEFAULTS, %{ $opts // {} } };
    }

    sub output_option($opts, $name) {
        return normalize_output_options($opts)->{$name};
    }

    # Return true when a core-runtime helper belongs to a dispatcher this target cannot use, so the backend skips it.
    # The ICB scratch accessors and rt_native_throw are shared; each helper family is private to one x86-64 format.
    sub _is_native_eh_helper($func, $platform = undef) {
        my $name = ref($func) ? $func->name : $func;
        return 0 unless $name =~ /^Brocken::Runtime::/;
        my $short = $name;
        $short =~ s/^Brocken::Runtime:://;
        return 0 unless $short =~ /^(?:__eh_|__seh_|rt_native_throw$|(?:get|set)_unwind_(?:action|exception)$)/;

        my $kind = defined $platform ? _native_eh_kind($platform) : undef;
        return 1 unless $kind;
        return 0 if $short eq 'rt_native_throw' || $short =~ /^(?:get|set)_unwind_(?:action|exception)$/;
        return $kind eq 'libgcc' ? ( $short =~ /^__seh_/ ? 1 : 0 ) : ( $short =~ /^__eh_/ ? 1 : 0 );
    }

    sub _collect_line_locs( $ir_fn, $blob, $strip_runtime_lines = 1 ) {
        my $source_map = $blob->{source_map} // {};
        my $is_rt      = $ir_fn->name =~ /^Brocken::Runtime::/;
        return [] if $is_rt && $strip_runtime_lines;
        my @locs;
        my $inst_idx = 0;
        my $last_key = '';
        for my $block ( $ir_fn->blocks->@* ) {
            for my $inst ( $block->instructions->@* ) {
                if ( $inst->line && defined $source_map->{$inst_idx} ) {
                    my $file = $is_rt ? '<runtime>' : ( $inst->file // '' );
                    my $off  = $source_map->{$inst_idx};
                    my $key  = "$off\0$file\0" . $inst->line . "\0" . ( $inst->col // 0 );
                    if ( $key ne $last_key ) {
                        push @locs, { offset => $off, file => $file, line => $inst->line, col => ( $inst->col // 0 ) };
                        $last_key = $key;
                    }
                }
                $inst_idx++;
            }
        }
        return \@locs;
    }
};
#
1;
