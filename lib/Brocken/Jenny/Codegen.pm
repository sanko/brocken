use v5.42;

package Brocken::Jenny::Codegen v0.0.1 {
    use Digest::MD5    qw[md5_hex];
    use File::Basename qw[dirname];
    use File::Find     qw[find];
    use File::Path     qw[make_path];
    use File::Spec;
    use Storable ();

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
    my %OUTPUT_DEFAULTS = (
        strip_runtime_lines => 1,
        dce                 => 0,
        abi_dce             => 0,
        hardware_atomics    => 0,
        runtime_mode        => 'client',
        runtime_library     => undef,
        runtime_exports     => undef
    );

    sub normalize_output_options( $opts = {} ) {
        return { %OUTPUT_DEFAULTS, %{ $opts // {} } };
    }

    sub output_option( $opts, $name ) {
        return normalize_output_options($opts)->{$name};
    }

    # Emitted core-runtime blobs are cached per process. The key must cover every input that can change their bytes:
    # the target facts that select lowering, the output options the lowerer consults, and the runtime source identity.
    # The back ends cannot see the runtime path themselves, so Brocken passes a content token in after reading it.
    # Omitting the token let a process that switched runtimes reuse the first runtime's machine code; omitting `env` or
    # `hardware_atomics` did the same for targets/options whose names happened not to include them.
    # Fingerprint all compiler Perl modules (relative path, size, mtime) once per process so edits to the front end,
    # lowerers, register allocator, or backends automatically invalidate both IR snapshots and emitted core blobs.
    sub compiler_fingerprint() {
        state $fp;
        return $fp if defined $fp;
        my $jenny_dir = dirname( File::Spec->rel2abs(__FILE__) );
        my $root      = dirname($jenny_dir);
        my @entries;
        if ( -d $root ) {
            find(
                {
                    wanted => sub {
                        return unless -f $_ && /\.pm\z/;
                        my @st = stat($_);
                        my $rel = File::Spec->abs2rel( $File::Find::name, $root );
                        $rel =~ s{\\}{/}g;
                        push @entries, "$rel\t" . ( $st[7] // 0 ) . "\t" . ( $st[9] // 0 );
                    },
                    no_chdir => 0,
                },
                $root
            );
        }
        my $brocken_pm = File::Spec->catfile( dirname($root), 'Brocken.pm' );
        if ( -f $brocken_pm ) {
            my @st = stat($brocken_pm);
            push @entries, "Brocken.pm\t" . ( $st[7] // 0 ) . "\t" . ( $st[9] // 0 );
        }
        $fp = md5_hex( join "\n", sort @entries );
        return $fp;
    }

    sub core_blob_cache_dir() {
        return undef if $ENV{BROCKEN_NO_DISK_CACHE};
        my $dir = $ENV{BROCKEN_CACHE_DIR};
        if ( !defined($dir) || $dir eq '' ) {
            my $home = $ENV{HOME} // $ENV{USERPROFILE} // '';
            return undef if $home eq '';
            $dir = File::Spec->catdir( $home, '.cache', 'brocken' );
        }
        return File::Spec->catdir( $dir, 'core-blobs' );
    }

    sub core_blob_cache_path($key) {
        my $dir = core_blob_cache_dir();
        return undef unless defined $dir;
        return File::Spec->catfile( $dir, md5_hex($key) . '.sto' );
    }

    sub load_core_blobs_disk($key) {
        my $path = core_blob_cache_path($key);
        return undef unless defined $path && -f $path;
        my $payload = eval { Storable::lock_retrieve($path) };
        return undef unless $payload && ref $payload eq 'HASH' && ( $payload->{v} // 0 ) == 1;
        return undef unless ref $payload->{blobs} eq 'ARRAY';
        return $payload->{blobs};
    }

    sub store_core_blobs_disk( $key, $blobs ) {
        my $path = core_blob_cache_path($key);
        return unless defined $path;
        my $dir = core_blob_cache_dir();
        return unless defined $dir;
        eval { make_path($dir) };
        return if $@;
        my $tmp = $path . ".tmp.$$";
        my $ok  = eval { Storable::nstore( { v => 1, blobs => $blobs }, $tmp ); 1 };
        if ( $ok && -f $tmp ) {
            rename $tmp, $path or unlink $tmp;
        }
        else {
            unlink $tmp if -f $tmp;
        }
        return;
    }

    sub core_cache_key ( $platform, $output, $token = '' ) {
        my $opts = normalize_output_options($output);
        my @facts = (
            ref($platform) || 'none',
            ( map { $platform && $platform->can($_) ? ( $platform->$_ // '' ) : '' } qw[arch os env abi_name format] ),
            $opts->{strip_runtime_lines} ? 'strip' : 'lines',
            $opts->{hardware_atomics}    ? 'hw'    : 'lock',
            compiler_fingerprint(),
            defined $token ? $token : ''
        );
        return join "\x1f", map { my $v = $_; $v =~ s/\x1f/ /g; $v } @facts;
    }

    # The shared-runtime allowlist holds only state-explicit helpers with a pointer/integer ABI and no hidden image
    # state: no image-relative rodata, class tables, exception state, heap/ICB ownership, or user callbacks. Everything
    # else stays in the client image until the shared runtime owns an explicit heap/ICB ABI. This is the single
    # published ABI; any future change to this set or its calling convention requires a marker bump below.
    my @DEFAULT_RUNTIME_EXPORTS = qw[
        Brocken::Runtime::array_get_i64
        Brocken::Runtime::array_len
        Brocken::Runtime::array_pop_i64
        Brocken::Runtime::array_set_i64
        Brocken::Runtime::array_shift_i64
        Brocken::Runtime::box_tag
        Brocken::Runtime::hash_bucket
        Brocken::Runtime::hash_capacity
        Brocken::Runtime::hash_find
        Brocken::Runtime::hash_get
        Brocken::Runtime::hash_has
        Brocken::Runtime::hash_len
        Brocken::Runtime::is_truthy
        Brocken::Runtime::load_unaligned_i64
        Brocken::Runtime::shift_i128_words
        Brocken::Runtime::str_cmp
        Brocken::Runtime::str_eq
        Brocken::Runtime::str_hash
        Brocken::Runtime::str_index
        Brocken::Runtime::str_is_incrementable
        Brocken::Runtime::str_is_numeric
        Brocken::Runtime::str_is_space
        Brocken::Runtime::str_len
        Brocken::Runtime::str_rindex
        Brocken::Runtime::str_rindex_end
        Brocken::Runtime::str_to_i64
        Brocken::Runtime::unbox_f64
        Brocken::Runtime::unbox_i128_hi
        Brocken::Runtime::unbox_i64
        Brocken::Runtime::unbox_ptr
        Brocken::Runtime::want_is_list
        Brocken::Runtime::want_is_scalar
        Brocken::Runtime::want_is_void
    ];

    sub default_runtime_exports() {
        return [@DEFAULT_RUNTIME_EXPORTS];
    }

    # The exported marker is load-bearing, not a helper users may narrow away. Its name carries the ABI version, so a
    # client cannot load a runtime built for a different helper set. The project is unpublished, so the full
    # state-explicit helper set is the one published v1 ABI; bump this only for a future real ABI change.
    my $RUNTIME_ABI_VERSION = 1;
    sub runtime_abi_version() {$RUNTIME_ABI_VERSION}
    sub runtime_abi_marker()  {"Brocken::Runtime::abi_v$RUNTIME_ABI_VERSION"}

    sub default_runtime_library($platform) {
        my $format = $platform && $platform->can('format') ? $platform->format : '';
        return 'libbrocken_runtime.so'    if $format eq 'elf';
        return 'brocken_runtime.dll'      if $format eq 'pe';
        return 'libbrocken_runtime.dylib' if $format eq 'macho';
        return undef;
    }

    # Validate and complete the ABI-DCE configuration once, so all four backends agree on defaults and unsupported
    # targets fail before emitting blobs. Wasm has no dynamic-link import path here, and Mach-O still hard-codes the
    # libSystem ordinal, so neither can host a shared-runtime ABI yet.
    sub runtime_abi_options( $output, $platform ) {
        my $opts = normalize_output_options($output);
        my $abi  = $opts->{abi_dce} ? 1 : 0;
        my $mode = $opts->{runtime_mode} // 'client';
        die "unsupported runtime_mode '$mode'" unless $mode eq 'client' || $mode eq 'library';
        if ( $abi || $mode eq 'library' ) {
            my $format = $platform && $platform->can('format') ? $platform->format : '';
            die "shared runtime ABI is not supported for $format targets" unless $format eq 'elf' || $format eq 'pe';
        }
        my $library = $opts->{runtime_library} // default_runtime_library($platform);
        die "abi_dce requires a runtime_library" if $abi && $mode eq 'client' && !defined $library;
        my $exports = $opts->{runtime_exports} // default_runtime_exports();
        my %allowed = map { $_ => 1 } @DEFAULT_RUNTIME_EXPORTS;
        for my $name (@$exports) {
            die "unsupported runtime export '$name'" unless $allowed{$name};
        }
        return { %$opts, abi_dce => $abi, runtime_mode => $mode, runtime_library => $library, runtime_exports => $exports };
    }

    # Conservative DCE over emitted blobs. The blob fixups are the authoritative call graph: several IR opcodes
    # (channels, fibers, isolates, gates, string helpers) lower straight to named runtime calls and never appear as
    # IR Call instructions. Everything the caller contributed plus every synthesized trampoline is a root, so this
    # only sweeps unreferenced Brocken::Runtime:: helpers. Linker, EH, GC dispatch and backtrace anchors are roots too.
    my %DCE_RUNTIME_ROOT = map { $_ => 1 } qw[
        Brocken::Runtime::_bt_anchor
        Brocken::Runtime::__eh_cleanup
        Brocken::Runtime::__eh_personality
        Brocken::Runtime::__seh_handler
        Brocken::Runtime::gc_scan_class
        Brocken::Runtime::gc_restore_class
        Brocken::Runtime::gc_destroy_class
    ];

    sub _dce_root_runtime_name($name) {
        return 1 if $DCE_RUNTIME_ROOT{$name};
        return 1 if $name =~ /^Brocken::Runtime::(?:__eh_|__seh_|rt_native_throw$|get_unwind_|set_unwind_)/;
        return 0;
    }

    sub prune_runtime_blobs( $blobs, $opts = {} ) {

        # ABI-DCE may rewrite fixup libraries. Clone them even when DCE is already on, because cached core blobs are
        # shared between compiles and their caches must never learn about one image's imports.
        my @blobs = map {
            {
                %$_, fixups => [
                    map {
                        {%$_}
                    } ( $_->{fixups} // [] )->@*
                ]
            }
        } @$blobs;
        my $config          = normalize_output_options($opts);
        my $library         = $config->{runtime_mode} eq 'library' ? 1 : 0;
        my $abi             = !$library && $config->{abi_dce}      ? 1 : 0;
        my %exports         = map { $_ => 1 } @{ $config->{runtime_exports} // default_runtime_exports() };
        my $runtime_library = $config->{runtime_library};
        die "abi_dce requires a runtime_library" if $abi && !defined $runtime_library;
        my %by_name;

        for my $i ( 0 .. $#blobs ) {
            my $name = $blobs[$i]{name};
            push @{ $by_name{$name} }, $i if defined $name;
        }
        my @live = (0) x @blobs;
        my @work;
        my $mark_id = sub ($i) {
            return if $live[$i];
            $live[$i] = 1;
            push @work, $i;
        };
        my $mark_name = sub ($name) {
            return unless defined $name;
            $mark_id->($_) for @{ $by_name{$name} // [] };
        };
        my $mark_fixup = sub ($fx) {
            return if ( $fx->{type} // '' ) =~ /^(?:lea_rodata|rodata_addr)/;
            my $name = $fx->{target};
            if ( $abi && $exports{$name} ) {
                die "abi_dce: runtime helper '$name' already targets library '$fx->{library}'"
                    if defined $fx->{library} && $fx->{library} ne $runtime_library;
                $fx->{library} = $runtime_library;
                return;    # the runtime library owns this helper and its dependencies
            }
            $mark_name->($name);
        };
        if ($library) {

            # A shared runtime has no user entry point and no image-local backtrace/EH tables. Only the declared
            # exports and the blobs they reach belong in it.
            $mark_name->($_) for sort keys %exports;
        }
        else {
            # User functions, the entry and every synthesized trampoline stay. Exports are registered after compile,
            # so nothing outside the runtime namespace is ever dropped. Nameless blobs have no fixup identity, so keep
            # them. GC dispatch, backtrace anchors and native EH handlers are image-local roots as before.
            for my $i ( 0 .. $#blobs ) {
                my $name = $blobs[$i]{name};
                $mark_id->($i) if !defined($name) || $name !~ /^Brocken::Runtime::/;
            }
            $mark_name->($_) for grep { _dce_root_runtime_name($_) } keys %by_name;
        }

        # Follow symbolic dependencies from live blobs. rodata fixups name data labels, not functions; every other
        # fixup target that matches an emitted blob is a call/address edge. Imports simply have no matching blob.
        my $next = 0;
        while ( $next < @work ) {
            my $blob = $blobs[ $work[ $next++ ] ];
            $mark_fixup->($_) for ( $blob->{fixups} // [] )->@*;
        }
        my @result = @blobs[ grep { $live[$_] } 0 .. $#blobs ];

        # A client imports a versioned marker through a deliberately unreachable call stub. The linker emits the import
        # and DT_NEEDED/IAT entry, so an older runtime library without this symbol fails to load instead of silently
        # exporting a different helper ABI. A library exports the marker from an equally inert blob.
        if ($library) {
            push @result, { name => runtime_abi_marker(), bytes => "\x00" x 8, fixups => [] };
        }
        elsif ($abi) {
            push @result,
                {
                name   => 'Brocken::Runtime::__abi_guard_import',
                bytes  => "\xE8" . ( "\x00" x 7 ),
                fixups => [ { offset => 0, type => 'call_rel32', target => runtime_abi_marker(), library => $runtime_library } ]
                };
        }
        return \@result;
    }

    # Return true when a core-runtime helper belongs to a dispatcher this target cannot use, so the backend skips it.
    # The ICB scratch accessors and rt_native_throw are shared; each helper family is private to one x86-64 format.
    sub _is_native_eh_helper( $func, $platform = undef ) {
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
