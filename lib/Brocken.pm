use v5.42;
use feature qw[class];
no warnings qw[experimental::class experimental::builtin];
#
class Brocken v0.0.1 {
    use Digest::MD5 qw[md5_hex];
    use File::Basename qw[dirname];
    use File::Spec;
    use File::Temp;
    #
    use Brocken::Katsuro;
    use Brocken::Katsuro::Pass::Perceus;
    use Brocken::Lindsay;
    use Brocken::Lindsay::IR;
    use Brocken::Jenny;
    #
    our $core_lowerings = 0;    # diagnostic: how many times the runtime AST was lowered in this process

    #
    our $default_fuel         = 1000000;    # initial fuel budget for entry function
    our $default_mem_limit    = 0;          # 0 = unlimited; max heap bytes per isolate
    our $default_capabilities = ~0;         # all capabilities enabled by default

    # Capability bitmask constants
    our $CAP_FS_READ        = 1 << 0;       # 1   - file system read
    our $CAP_FS_WRITE       = 1 << 1;       # 2   - file system write
    our $CAP_NET            = 1 << 2;       # 4   - network access
    our $CAP_SYSTEM         = 1 << 3;       # 8   - system() / process spawn
    our $CAP_FFI            = 1 << 4;       # 16  - syscall / libc / raw FFI
    our $CAP_SHARED_THREADS = 1 << 5;       # 32  - legacy shared-domain enable bit
    our $CAP_THREAD_CREATE  = 1 << 6;       # 64  - create and observe OS threads
    our $CAP_SHARED_MEMORY  = 1 << 7;       # 128 - shared handles, atomics, and cancellation

    # Composite mask of every shared bit. The lowerer checks the two fine-grained bits; this mask is used to deny or
    # isolate all shared work at once. CAP_SHARED_THREADS stays at 32 as the shared-domain enable bit: granting it
    # alone enables every shared gate, while omitting it denies every shared gate. A caller that supplies it together
    # with one fine-grained bit selects only that gate.
    our $CAP_SHARED_CAPABILITIES = $CAP_SHARED_THREADS | $CAP_THREAD_CREATE | $CAP_SHARED_MEMORY;    # 224

    sub _normalize_capabilities {
        my ($caps) = @_;
        return $caps                             unless defined $caps;
        return $caps & ~$CAP_SHARED_CAPABILITIES unless $caps & $CAP_SHARED_THREADS;
        my $gates = $caps & ( $CAP_THREAD_CREATE | $CAP_SHARED_MEMORY );
        return $caps | $CAP_SHARED_CAPABILITIES if !$gates;
        return $caps;
    }

    # The three runtime limits are per instance. Each one falls back to the package variable above, so a class method
    # can move the default for every instance built afterwards without touching the ones that already exist.
    sub set_default_policy {
        my @args = @_;
        shift @args if @args && $args[0] eq __PACKAGE__;
        my %opts = @args;
        $Brocken::default_fuel         = $opts{fuel}                                    if exists $opts{fuel};
        $Brocken::default_mem_limit    = $opts{mem_limit}                               if exists $opts{mem_limit};
        $Brocken::default_capabilities = _normalize_capabilities( $opts{capabilities} ) if exists $opts{capabilities};
        return;
    }

    # The runtime is Brocken source, not a Perl module, but it still belongs under the package it implements. Look beside
    # this file first; a build tree loads from blib/lib, which copies only .pm/.pod files, so fall back to the source
    # tree's lib/Brocken/Runtime/core.brocken from there. The old src/runtime tree is gone.
    sub DEFAULT_RUNTIME {
        state $cached;
        return $cached if defined $cached;
        my $dir   = dirname( File::Spec->rel2abs(__FILE__) );
        my $rel   = File::Spec->catfile( 'Brocken', 'Runtime', 'core.brocken' );
        my $found = File::Spec->catfile( $dir, $rel );
        while ( !-f $found ) {
            ( my $up = $dir ) =~ s{[\\/][^\\/]+\z}{};
            last if $up eq $dir;
            $dir   = $up;
            $found = File::Spec->catfile( $dir, 'lib', $rel );
        }
        $cached = $found;
    }
    #
    field $platform     : reader : param = Brocken::Katsuro::Platform::parse();
    field $codegen      : reader;
    field $linker       : reader;
    field $ext          : reader = '';
    field $tmpdir       : reader = File::Temp->newdir( CLEANUP => 1 );
    field $fuel         : reader : param = $Brocken::default_fuel;
    field $mem_limit    : reader : param = $Brocken::default_mem_limit;
    field $capabilities : reader : param = $Brocken::default_capabilities;

    # Sizes (in bytes) of the initial thread's stack, forwarded to linkers that can express them (a PE optional
    # header today). They default to the linker's own defaults, 4 MiB reserve / 2 MiB commit. The reserve must stay
    # above the 2 MiB runway the F17 stack guard seeds below the entry stack pointer; see Brocken::Jenny::Linker.
    field $stack_reserve : reader : param = Brocken::Jenny::Linker::DEFAULT_STACK_RESERVE();
    field $stack_commit  : reader : param = Brocken::Jenny::Linker::DEFAULT_STACK_COMMIT();
    field $runtime       : reader : param = __CLASS__->DEFAULT_RUNTIME;
    field $pod6          : reader : param = 0;                                                 # opt-in Pod6 documentation/metadata parsing
    field $pod6_meta     : reader : param = 0;                                                 # opt-in validation of Pod6 meta annotations
    field $tooling_build : reader : param = 0;     # opt-in tooling-only diagnostics; no effect on emitted code
    field $output        : reader : param = {};    # output-shaping flags; see Brocken::Jenny::Codegen

    #
    ADJUST {
        # Normalize once here so every backend sees the same defaults, including callers that construct a codegen
        # directly with a partial hash. The capabilities helper normalizes the legacy shared-domain enable bit into
        # the two gates the lowerer actually emits.
        $capabilities = _normalize_capabilities($capabilities);
        $output       = Brocken::Jenny::Codegen::normalize_output_options($output);

        # The platform knows which back end targets it, and which extension the output needs, so there is no dispatch
        # table to keep in step here.
        my $codegen_class = $platform->codegen_class or die 'Unsupported platform for Brocken: ' . $platform->friendly;
        my $linker_class  = $platform->linker_class  or die 'No linker for the ' . $platform->format . ' format: ' . $platform->friendly;
        builtin::load_module($codegen_class);
        $codegen = $codegen_class->new( platform => $platform, output => $output );
        builtin::load_module($linker_class);
        $linker = $linker_class->new( stack_reserve => $stack_reserve, stack_commit => $stack_commit );
        $ext    = $platform->bin_ext;
    }
    #
    method _read_core_brocken() {
        state %src_cache;
        my $mtime = ( stat($runtime) )[9] // 0;
        my $size  = ( -s $runtime )        // 0;
        my $key   = "$runtime:$mtime:$size";
        unless ( exists $src_cache{$key} ) {
            open my $fh, '<', $runtime or return '';
            local $/;
            $src_cache{$key} = <$fh>;
            close $fh;
        }
        $src_cache{$key};
    }

    # The back ends cache emitted core-runtime blobs for the life of the process. A caller can construct instances with
    # different `runtime` files, so the cache key needs the bytes, not just the target: otherwise the first runtime's
    # machine code is reused for every later runtime on the same platform. The digest is computed once per file version.
    method _core_runtime_token() {
        state %cache;
        my $mtime = ( stat($runtime) )[9] // 0;
        my $size  = ( -s $runtime )        // 0;
        my $key   = join "\0", $runtime, $mtime, $size;
        return $cache{$key} //= md5_hex( $self->_read_core_brocken() );
    }

    # A source-level Pod6 opt-in is detected before lexing because the lexer must choose its POD path up front. The
    # pattern is intentionally narrow (line-start `use` forms), and only turns documentation into metadata; it never
    # changes executable statements.
    sub _source_enables_pod6($source) {
        return 1 if $source =~ /^[ \t]*use[ \t]+brocken::pod6(?:[ \t]+:meta)?[ \t]*;/m;
        return 1 if $source =~ /^[ \t]*use[ \t]+feature[ \t]+['"]pod6['"][ \t]*;/m;
        return 1 if $source =~ /^[ \t]*use[ \t]+feature[ \t]*\([ \t]*['"]pod6['"][ \t]*\)[ \t]*;/m;
        return 0;
    }

    sub _source_enables_pod6_meta($source) {
        return 1 if $source =~ /^[ \t]*use[ \t]+brocken::pod6[ \t]+:meta[ \t]*;/m;
        return 0;
    }

    method parse( $source, $filename = '(eval)' ) {
        my $enable_meta = $pod6_meta || _source_enables_pod6_meta($source);
        my $enable_pod6 = $pod6 || $enable_meta || _source_enables_pod6($source);
        my $lexer       = Brocken::Katsuro::Lexer->new( source => $source, filename => $filename, pod6 => $enable_pod6 );
        my $tokens      = $lexer->lex();
        my $parser      = Brocken::Katsuro::Parser->new( tokens => $tokens, filename => $filename, pod6 => $enable_pod6, pod6_meta => $enable_meta );
        return $parser->parse_program();
    }

    # The parts of a platform that change the IR the front end emits. Two instances describing the same target must
    # share a snapshot, while a different ABI or a Wasm target must not; object addresses are deliberately ignored.
    sub _platform_lowering_key($p) {
        return 'none' unless $p;
        my @facts = (
            ref($p),
            map { $p->can($_) ? ( $p->$_ // '' ) : '' } qw[os arch env abi_name],
            $p->can('is_windows') && $p->is_windows ? 1 : 0,
            $p->can('is_wasm')    && $p->is_wasm    ? 1 : 0
        );
        return join ',', @facts;
    }

    # Parses and lowers $source for this instance's platform. The runtime is lowered once per process per lowering
    # configuration and snapshotted; each compile then lowers only the caller's statements into a fresh lowerer seeded
    # with that snapshot, so the allocator, collector, fiber machinery and exception support still travel with every
    # program without paying for their AST walk again.
    #
    # The platform argument is deliberately not defaulted from $self->platform. The lowerer uses it to pick the
    # runtime's C symbol names, where puts is the portable spelling and _puts the one a Windows target needs, and to
    # resolve syscall_by_name.  Leaving it unset keeps the portable spelling and makes syscall_by_name report that it
    # needs a platform.
    method compile( $source, $filename = '(eval)', $platform = undef ) {
        state %core_snapshot_cache;
        my $mtime          = ( stat($runtime) )[9] // 0;
        my $size           = ( -s $runtime )        // 0;
        my $target_is_wasm = ( $self->platform && $self->platform->can('is_wasm') && $self->platform->is_wasm ) ? 1 : 0;
        my $key = join "\0", $runtime, $mtime, $size, _platform_lowering_key($platform), _platform_lowering_key( $self->platform ), $target_is_wasm, $fuel,
            $mem_limit, $capabilities;
        if ( !exists $core_snapshot_cache{$key} ) {
            my $snapshot;
            my $core_source = $self->_read_core_brocken();
            if ( length $core_source ) {
                my $core_ast     = $self->parse( $core_source, $runtime );
                my $core_program = Brocken::Katsuro::AST::Program->new( statements => [ $core_ast->statements->@* ] );
                my $core_lowerer = Brocken::Katsuro::Lowerer->new(
                    platform               => $platform,
                    fuel                   => $fuel,
                    mem_limit              => $mem_limit,
                    capabilities           => $capabilities,
                    target_is_wasm         => $target_is_wasm,
                    target_platform        => $self->platform,
                    add_fiber_record_class => 0
                );
                my $core_module = $core_lowerer->lower_program($core_program);
                $snapshot = $core_lowerer->core_snapshot($core_module);
                ++$core_lowerings;
            }
            $core_snapshot_cache{$key} = $snapshot;
        }
        my $snapshot = $core_snapshot_cache{$key};
        $codegen->set_core_cache_token( $self->_core_runtime_token ) if $codegen;
        my $lowerer  = Brocken::Katsuro::Lowerer->new(
            module             => Brocken::Lindsay::IR::Module->new( name => 'main' ),
            platform           => $platform,
            fuel               => $fuel,
            mem_limit          => $mem_limit,
            capabilities       => $capabilities,
            tooling_build      => $tooling_build,
            target_is_wasm     => $target_is_wasm,
            target_platform    => $self->platform,
            uses_process_state => $snapshot ? $snapshot->{uses_process_state} : 0,

            # Only programs that actually create fibers need the hidden GC record class. Keeping it demand-driven
            # leaves the shared runtime's class ids and function counts unchanged for every other compile.
            add_fiber_record_class => ( $source =~ /\bfiber_create\b/ ? 1 : 0 )
        );
        $lowerer->restore_core_snapshot($snapshot) if $snapshot;

        # The entry prologue is lowered before the rest of the program, so a Windows capture helper there cannot wait for
        # a use site to set `uses_process_state`. A cheap source scan is enough: a false positive only costs an unused
        # msvcrt import or WASI imports, while a miss would leave raw process state uninitialized at the first read.
        my $uses_process_state = ( $source =~ /\@ARGV\b|\$ARGV\s*\[|\$ENV\s*\{|%ENV\b/ ) ? 1 : 0;
        $lowerer->set_uses_process_state(1) if $uses_process_state;
        my $user_ast = $self->parse( $source, $filename );
        my $module   = $lowerer->lower_program($user_ast);

        # The middle-end ownership pass runs after lowering, once the whole IR graph is available, and only over the
        # functions this compile contributed. Snapshotted runtime functions are shared across compiles, so they are
        # left untouched by the retained-prefix boundary on the module.
        $module->set_perceus_annotations( Brocken::Katsuro::Pass::Perceus->new->run($module) );
        $module->set_class_info( $lowerer->classes );
        $module->set_rodata( $lowerer->rodata );
        $module->set_package_versions( $lowerer->package_versions );
        $linker->set_rodata( $lowerer->rodata )                            if $linker;
        $linker->set_process_state_imports( $lowerer->uses_process_state ) if $linker;
        return $module;
    }

    # Build the shared half of ABI-DCE: a native shared library exporting the allowlisted pure runtime helpers. The
    # client compiler drops those helper blobs and tags its fixups with $output->{runtime_library}, so both halves must
    # use the same library name. Only ELF and PE have an import path for that today.
    method build_runtime_library( $output_file, %args ) {
        my $abi        = Brocken::Jenny::Codegen::runtime_abi_options( $output, $platform );
        my $lib_output = {
            %$output,
            dce             => 1,
            abi_dce         => 0,
            runtime_mode    => 'library',
            runtime_library => $abi->{runtime_library},
            runtime_exports => $abi->{runtime_exports}
        };
        my $codegen_class = $platform->codegen_class or die 'Unsupported platform for Brocken: ' . $platform->friendly;
        my $linker_class  = $platform->linker_class  or die 'No linker for the ' . $platform->format . ' format: ' . $platform->friendly;
        builtin::load_module($codegen_class);
        builtin::load_module($linker_class);
        my $lib_codegen = $codegen_class->new( platform => $platform, output => $lib_output );
        $lib_codegen->set_core_cache_token( $self->_core_runtime_token );
        my $lib_linker  = $linker_class->new( type => 'shared', stack_reserve => $self->stack_reserve, stack_commit => $self->stack_commit );
        my $source      = $args{source}   // '';
        my $filename    = $args{filename} // '(runtime library)';
        my $module      = $self->compile( $source, $filename );
        $lib_linker->set_rodata( $module->rodata ) if $module->rodata && keys %{ $module->rodata };
        my @runtime_funcs = grep { $_->name =~ /^Brocken::Runtime::/ } $module->functions->@*;
        my $blobs         = $lib_codegen->emit_functions( \@runtime_funcs );
        my %available     = map { $_->{name} => 1 } @$blobs;
        my %seen;
        my @exports = grep { $available{$_} && !$seen{$_}++ } @{ $abi->{runtime_exports} };
        my $marker  = Brocken::Jenny::Codegen::runtime_abi_marker();
        push @exports, $marker unless grep { $_ eq $marker } @exports;
        die "build_runtime_library: no exported runtime helpers available for " . $platform->friendly if @exports == 1;
        $lib_linker->set_exported_funcs( \@exports );

        # ELF derives E_<symbol> labels from the blob array itself. PE needs them explicitly, and a shared linker has
        # no entry stub in front of .text, so each export is just the running byte offset of its blob.
        if ( $platform->format eq 'pe' ) {
            my %labels;
            my $offset = 0;
            for my $blob ( $blobs->@* ) {
                $labels{"E_$blob->{name}"} = $offset if defined $blob->{name};
                $offset += length( $blob->{bytes} );
            }
            $lib_linker->set_labels( \%labels );
            $lib_linker->write_shared_library( $output_file, $blobs, $platform );
        }
        else {
            $lib_linker->write_executable( $output_file, $blobs, $platform, 1 );
        }
        return \@exports;
    }
    method core_lowerings() {$core_lowerings}
    #
    method os()   { $platform->os }
    method arch() { $platform->arch }
};
#
1;
