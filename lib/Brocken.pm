use v5.42;
use feature qw[class];
no warnings qw[experimental::class experimental::builtin];
#
class Brocken v0.0.1 {
    use Digest::MD5 qw[md5_hex];
    use File::Basename qw[dirname];
    use File::Path qw[make_path];
    use File::Spec;
    use File::Temp;
    use Scalar::Util ();
    use Storable ();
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

    method _core_snapshot_cache_dir() {
        return undef if $ENV{BROCKEN_NO_DISK_CACHE};

        # Fresh-process compiles spend most of their time parsing/lowering core.brocken. Persist the lowered core
        # snapshot so later processes can skip that work. This is opt-out via BROCKEN_NO_DISK_CACHE; BROCKEN_CACHE_DIR
        # overrides the default location.
        my $dir = $ENV{BROCKEN_CACHE_DIR};
        if ( !defined($dir) || $dir eq '' ) {
            my $home = $ENV{HOME} // $ENV{USERPROFILE} // '';
            return undef if $home eq '';
            $dir = File::Spec->catdir( $home, '.cache', 'brocken' );
        }
        return File::Spec->catdir( $dir, 'core-snapshots' );
    }

    method _core_snapshot_cache_path($key) {
        my $dir = $self->_core_snapshot_cache_dir();
        return undef unless defined $dir;
        return File::Spec->catfile( $dir, md5_hex($key) . '.sto' );
    }

    sub _pack_ir_value { my ($v, $seen, $objs) = @_;
        no warnings 'recursion';
        return undef unless defined $v;
        if ( !ref $v ) {
            # Preserve pure-NV float bit patterns exactly; Storable can perturb them on round-trip.
            if ( defined $v ) {
                require B;
                my $sv    = B::svref_2object( \$v );
                my $flags = $sv->FLAGS;
                my $is_pv = ( $flags & B::SVf_POK() ) != 0;
                my $is_iv = ( $flags & ( B::SVf_IOK() | B::SVp_IOK() ) ) != 0;
                my $is_nv = ( $flags & ( B::SVf_NOK() | B::SVp_NOK() ) ) != 0;
                if ( $is_nv && !$is_pv && !$is_iv ) {
                    return { k => 'nv', v => unpack( 'H16', pack( 'd', $v + 0.0 ) ) };
                }
            }
            return { k => 's', v => $v };
        }
        if ( ref $v eq 'ARRAY' ) {
            return { k => 'a', v => [ map { _pack_ir_value( $_, $seen, $objs ) } @$v ] };
        }
        if ( ref $v eq 'HASH' ) {
            my %out;
            for my $kk ( keys %$v ) {
                $out{$kk} = _pack_ir_value( $v->{$kk}, $seen, $objs );
            }
            return { k => 'h', v => \%out };
        }
        my $id = Scalar::Util::refaddr($v);
        if ( exists $seen->{$id} ) {
            return { k => 'r', id => $seen->{$id} };
        }
        my $idx = scalar @$objs;
        $seen->{$id} = $idx;
        my $obj = { id => $idx, c => ref($v) };
        push @$objs, $obj;

        my $c = ref $v;
        # Blessed refs that aren't IR/AST nodes (e.g. Math::BigInt constants) need explicit handling.
        # Math::BigInt objects revived by Storable are unusable until Math::BigInt is loaded and constructed
        # normally, so persist them as strings and reconstruct.
        if ( $c ne 'ARRAY' && $c ne 'HASH' && !$v->isa('Brocken::Lindsay::IR::Type') && !$v->isa('Brocken::Lindsay::IR::Value')
            && !$v->isa('Brocken::Lindsay::IR::Block') && !$v->isa('Brocken::Lindsay::IR::Function')
            && !$v->isa('Brocken::Lindsay::IR::Module') && !$v->isa('Brocken::Katsuro::AST::Expr::Const') ) {
            if ( $c eq 'Math::BigInt' || ( ref($v) && eval { $v->isa('Math::BigInt') } ) ) {
                require Math::BigInt;
                $obj->{f} = { bigint => $v->bstr() };
                $obj->{bigint} = 1;
                return { k => 'r', id => $idx };
            }
            $obj->{f} = { __opaque => $v };
            $obj->{opaque} = 1;
            return { k => 'r', id => $idx };
        }
        if ( $c eq 'Brocken::Lindsay::IR::Type' ) {
            $obj->{f} = {
                kind           => $v->kind,
                bits           => $v->bits,
                signed         => $v->signed,
                struct_name    => $v->struct_name,
                field_types    => _pack_ir_value( $v->field_types, $seen, $objs ),
                field_names    => _pack_ir_value( $v->field_names, $seen, $objs ),
                _field_offsets => _pack_ir_value( $v->_field_offsets, $seen, $objs ),
            };
        }
        elsif ( $c eq 'Brocken::Lindsay::IR::Constant' ) {
            my $type = $v->type;
            my $val  = $v->value;
            my %f = ( type => _pack_ir_value( $type, $seen, $objs ), name => $v->name );
            if ( defined $type && $type->kind eq 'float' && defined $val && !ref($val) ) {
                # Storable round-trips can perturb NV bit patterns; preserve float constants exactly.
                if ( ( $type->bits // 64 ) <= 32 ) {
                    $f{float_bits}       = unpack( 'H8',  pack( 'f', $val + 0.0 ) );
                    $f{float_bits_width} = 32;
                }
                else {
                    $f{float_bits}       = unpack( 'H16', pack( 'd', $val + 0.0 ) );
                    $f{float_bits_width} = 64;
                }
            }
            else {
                $f{value} = _pack_ir_value( $val, $seen, $objs );
            }
            $obj->{f} = \%f;
        }
        elsif ( $c eq 'Brocken::Lindsay::IR::RodataRef' ) {
            $obj->{f} = { type => _pack_ir_value( $v->type, $seen, $objs ), label => $v->label, bytes => $v->bytes, name => $v->name };
        }
        elsif ( $c eq 'Brocken::Lindsay::IR::CellRef' ) {
            $obj->{f} = { type => _pack_ir_value( $v->type, $seen, $objs ), allocated_type => _pack_ir_value( $v->allocated_type, $seen, $objs ), name => $v->name };
        }
        elsif ( $c eq 'Brocken::Lindsay::IR::Value' ) {
            $obj->{f} = { type => _pack_ir_value( $v->type, $seen, $objs ), name => $v->name };
        }
        elsif ( $c eq 'Brocken::Lindsay::IR::Block' ) {
            $obj->{f} = {
                name         => $v->name,
                instructions => _pack_ir_value( $v->instructions, $seen, $objs ),
            };
        }
        elsif ( $c eq 'Brocken::Lindsay::IR::Function' ) {
            $obj->{f} = {
                name           => $v->name,
                return_type    => _pack_ir_value( $v->return_type, $seen, $objs ),
                params         => _pack_ir_value( $v->params, $seen, $objs ),
                variadic       => $v->variadic,
                blocks         => _pack_ir_value( $v->blocks, $seen, $objs ),
                unwind_regions => _pack_ir_value( $v->unwind_regions, $seen, $objs ),
                native_eh      => $v->native_eh,
                is_foreign     => $v->is_foreign,
                foreign_library => $v->foreign_library,
                module_owned   => $v->module_owned,
            };
        }
        elsif ( $c eq 'Brocken::Lindsay::IR::Module' ) {
            $obj->{f} = {
                name             => $v->name,
                functions        => _pack_ir_value( $v->functions, $seen, $objs ),
                _retained        => $v->retained,
                _perceus_annotations => _pack_ir_value( $v->perceus_annotations, $seen, $objs ),
                _class_info      => _pack_ir_value( $v->class_info, $seen, $objs ),
                _rodata          => _pack_ir_value( $v->rodata, $seen, $objs ),
                _package_versions => _pack_ir_value( $v->package_versions, $seen, $objs ),
            };
        }
        elsif ( $c eq 'Brocken::Katsuro::AST::Expr::Const' ) {
            $obj->{f} = {
                value => _pack_ir_value( $v->value, $seen, $objs ),
                type  => $v->type,
                file  => $v->file,
                line  => $v->line,
                col   => $v->col,
            };
        }
        elsif ( $v->isa('Brocken::Lindsay::IR::Instruction') ) {
            my %f = (
                opcode   => $v->opcode,
                operands => _pack_ir_value( $v->operands, $seen, $objs ),
                type     => _pack_ir_value( $v->type, $seen, $objs ),
                name     => $v->name,
                file     => $v->file,
                line     => $v->line,
                col      => $v->col,
            );
            $f{predicate}        = $v->predicate        if $v->can('predicate');
            $f{dest_block}       = _pack_ir_value( $v->dest_block, $seen, $objs )  if $v->can('dest_block');
            $f{true_block}       = _pack_ir_value( $v->true_block, $seen, $objs )  if $v->can('true_block');
            $f{false_block}      = _pack_ir_value( $v->false_block, $seen, $objs ) if $v->can('false_block');
            $f{callee}           = _pack_ir_value( $v->callee, $seen, $objs )      if $v->can('callee');
            $f{target}           = $v->target                                      if $v->can('target') && !ref( $v->target );
            $f{target_ref}       = _pack_ir_value( $v->target, $seen, $objs )      if $v->can('target') && ref( $v->target );
            $f{word}             = $v->word                                        if $v->can('word');
            $f{target_type}      = _pack_ir_value( $v->target_type, $seen, $objs ) if $v->can('target_type');
            $f{allocated_type}   = _pack_ir_value( $v->allocated_type, $seen, $objs ) if $v->can('allocated_type') && defined $v->allocated_type;
            $f{count}            = _pack_ir_value( $v->count, $seen, $objs )       if $v->can('count');
            $f{debug_name}       = $v->debug_name                                  if $v->can('debug_name');
            $f{debug_type_name}  = $v->debug_type_name                             if $v->can('debug_type_name');
            $f{order}            = $v->order                                       if $v->can('order');
            $f{element_type}     = _pack_ir_value( $v->element_type, $seen, $objs ) if $v->can('element_type');
            $f{base_type}        = _pack_ir_value( $v->base_type, $seen, $objs )   if $v->can('base_type');
            $f{struct_field_idx} = $v->struct_field_idx                            if $v->can('struct_field_idx');
            $f{incoming}         = _pack_ir_value( $v->incoming, $seen, $objs )    if $v->can('incoming');
            $obj->{f} = \%f;
        }
        else {
            die "Cannot serialize core snapshot object: $c";
        }
        return { k => 'r', id => $idx };
    }

    sub _unpack_ir_value {
        no warnings 'recursion';
        my ( $node, $objs, $built ) = @_;
        return undef unless defined $node;
        return $node unless ref $node eq 'HASH';
        my $k = $node->{k};
        return $node->{v} if $k eq 's';
        return unpack( 'd', pack( 'H16', $node->{v} ) ) if $k eq 'nv';
        if ( $k eq 'a' ) {
            return [ map { _unpack_ir_value( $_, $objs, $built ) } @{ $node->{v} // [] } ];
        }
        if ( $k eq 'h' ) {
            my %out;
            my $h = $node->{v} // {};
            for my $kk ( keys %$h ) {
                $out{$kk} = _unpack_ir_value( $h->{$kk}, $objs, $built );
            }
            return \%out;
        }
        if ( $k eq 'r' ) {
            my $id = $node->{id};
            return $built->{$id} if exists $built->{$id};
            my $obj = $objs->[$id] or die "Bad snapshot object id $id";
            my $c   = $obj->{c};
            my $f   = $obj->{f} // {};

            if ( $obj->{opaque} ) {
                $built->{$id} = $f->{__opaque};
                return $built->{$id};
            }
            if ( $obj->{bigint} ) {
                require Math::BigInt;
                $built->{$id} = Math::BigInt->new( $f->{bigint} );
                return $built->{$id};
            }
            if ( $c eq 'Brocken::Lindsay::IR::Type' ) {
                my $kind   = $f->{kind};
                my $bits   = $f->{bits};
                my $signed = $f->{signed};
                if ( $kind eq 'int' && ( $bits // 0 ) == 1  && $signed ) { $built->{$id} = Brocken::Lindsay::IR::Type::i1();   return $built->{$id}; }
                if ( $kind eq 'int' && ( $bits // 0 ) == 8  && $signed ) { $built->{$id} = Brocken::Lindsay::IR::Type::i8();   return $built->{$id}; }
                if ( $kind eq 'int' && ( $bits // 0 ) == 16 && $signed ) { $built->{$id} = Brocken::Lindsay::IR::Type::i16();  return $built->{$id}; }
                if ( $kind eq 'int' && ( $bits // 0 ) == 32 && $signed ) { $built->{$id} = Brocken::Lindsay::IR::Type::i32();  return $built->{$id}; }
                if ( $kind eq 'int' && ( $bits // 0 ) == 64 && $signed ) { $built->{$id} = Brocken::Lindsay::IR::Type::i64();  return $built->{$id}; }
                if ( $kind eq 'int' && ( $bits // 0 ) == 128 && $signed ) { $built->{$id} = Brocken::Lindsay::IR::Type::i128(); return $built->{$id}; }
                if ( $kind eq 'int' && ( $bits // 0 ) == 8  && !$signed ) { $built->{$id} = Brocken::Lindsay::IR::Type::u8();   return $built->{$id}; }
                if ( $kind eq 'int' && ( $bits // 0 ) == 16 && !$signed ) { $built->{$id} = Brocken::Lindsay::IR::Type::u16();  return $built->{$id}; }
                if ( $kind eq 'int' && ( $bits // 0 ) == 32 && !$signed ) { $built->{$id} = Brocken::Lindsay::IR::Type::u32();  return $built->{$id}; }
                if ( $kind eq 'int' && ( $bits // 0 ) == 64 && !$signed ) { $built->{$id} = Brocken::Lindsay::IR::Type::u64();  return $built->{$id}; }
                if ( $kind eq 'int' && ( $bits // 0 ) == 128 && !$signed ) { $built->{$id} = Brocken::Lindsay::IR::Type::u128(); return $built->{$id}; }
                if ( $kind eq 'float' && ( $bits // 0 ) == 32 ) { $built->{$id} = Brocken::Lindsay::IR::Type::f32();  return $built->{$id}; }
                if ( $kind eq 'float' && ( $bits // 0 ) == 64 ) { $built->{$id} = Brocken::Lindsay::IR::Type::f64();  return $built->{$id}; }
                if ( $kind eq 'ptr' )     { $built->{$id} = Brocken::Lindsay::IR::Type::ptr();     return $built->{$id}; }
                if ( $kind eq 'void' )    { $built->{$id} = Brocken::Lindsay::IR::Type::void();    return $built->{$id}; }
                if ( $kind eq 'dynamic' ) { $built->{$id} = Brocken::Lindsay::IR::Type::dynamic(); return $built->{$id}; }
                $built->{$id} = Brocken::Lindsay::IR::Type->new(
                    kind           => $kind,
                    bits           => $bits,
                    signed         => $signed,
                    struct_name    => $f->{struct_name},
                    field_types    => _unpack_ir_value( $f->{field_types}, $objs, $built ),
                    field_names    => _unpack_ir_value( $f->{field_names}, $objs, $built ),
                    _field_offsets => _unpack_ir_value( $f->{_field_offsets}, $objs, $built ),
                );
                return $built->{$id};
            }
            elsif ( $c eq 'Brocken::Lindsay::IR::Constant' ) {
                my $type  = _unpack_ir_value( $f->{type}, $objs, $built );
                my $value = exists $f->{float_bits}
                    ? (
                        ( ( $f->{float_bits_width} // 64 ) <= 32 )
                        ? unpack( 'f', pack( 'H8',  $f->{float_bits} ) )
                        : unpack( 'd', pack( 'H16', $f->{float_bits} ) )
                    )
                    : _unpack_ir_value( $f->{value}, $objs, $built );
                $built->{$id} = Brocken::Lindsay::IR::Constant->new(
                    type  => $type,
                    value => $value,
                    ( defined $f->{name} ? ( name => $f->{name} ) : () ),
                );
                return $built->{$id};
            }
            elsif ( $c eq 'Brocken::Lindsay::IR::RodataRef' ) {
                $built->{$id} = Brocken::Lindsay::IR::RodataRef->new(
                    type  => _unpack_ir_value( $f->{type}, $objs, $built ),
                    label => $f->{label},
                    bytes => $f->{bytes},
                    ( defined $f->{name} ? ( name => $f->{name} ) : () ),
                );
                return $built->{$id};
            }
            elsif ( $c eq 'Brocken::Lindsay::IR::CellRef' ) {
                $built->{$id} = Brocken::Lindsay::IR::CellRef->new(
                    type           => _unpack_ir_value( $f->{type}, $objs, $built ),
                    allocated_type => _unpack_ir_value( $f->{allocated_type}, $objs, $built ),
                    ( defined $f->{name} ? ( name => $f->{name} ) : () ),
                );
                return $built->{$id};
            }
            elsif ( $c eq 'Brocken::Lindsay::IR::Value' ) {
                $built->{$id} = Brocken::Lindsay::IR::Value->new(
                    type => _unpack_ir_value( $f->{type}, $objs, $built ),
                    ( defined $f->{name} ? ( name => $f->{name} ) : () ),
                );
                return $built->{$id};
            }
            elsif ( $c eq 'Brocken::Katsuro::AST::Expr::Const' ) {
                $built->{$id} = Brocken::Katsuro::AST::Expr::Const->new(
                    value => _unpack_ir_value( $f->{value}, $objs, $built ),
                    type  => $f->{type},
                    ( defined $f->{file} ? ( file => $f->{file} ) : () ),
                    ( defined $f->{line} ? ( line => $f->{line} ) : () ),
                    ( defined $f->{col}  ? ( col  => $f->{col} ) : () ),
                );
                return $built->{$id};
            }
            elsif ( $c eq 'Brocken::Lindsay::IR::Function' ) {
                my $fn = Brocken::Lindsay::IR::Function->new(
                    name        => $f->{name},
                    return_type => _unpack_ir_value( $f->{return_type}, $objs, $built ),
                    params      => _unpack_ir_value( $f->{params}, $objs, $built ),
                    variadic    => $f->{variadic} // 0,
                    ( defined $f->{unwind_regions} ? ( unwind_regions => _unpack_ir_value( $f->{unwind_regions}, $objs, $built ) ) : () ),
                    ( defined $f->{native_eh} ? ( native_eh => $f->{native_eh} ) : () ),
                    ( defined $f->{is_foreign} ? ( is_foreign => $f->{is_foreign} ) : () ),
                    ( defined $f->{foreign_library} ? ( foreign_library => $f->{foreign_library} ) : () ),
                );
                $built->{$id} = $fn;
                $fn->mark_module_owned if $f->{module_owned};
                my $blocks = _unpack_ir_value( $f->{blocks}, $objs, $built ) // [];
                my %seen;
                for my $blk (@$blocks) {
                    next if $seen{$blk}++;
                    $fn->add_block($blk);
                }
                return $fn;
            }
            elsif ( $c eq 'Brocken::Lindsay::IR::Block' ) {
                my $blk = Brocken::Lindsay::IR::Block->new( name => $f->{name} );
                $built->{$id} = $blk;
                my $insns = _unpack_ir_value( $f->{instructions}, $objs, $built ) // [];
                my %seen;
                for my $ins (@$insns) {
                    next if $seen{$ins}++;
                    $ins->_set_parent($blk) if $ins && $ins->can('_set_parent');
                    $blk->append_inst($ins);
                }
                return $blk;
            }
            elsif ( $c eq 'Brocken::Lindsay::IR::Module' ) {
                my $mod = Brocken::Lindsay::IR::Module->new( name => $f->{name} // 'main' );
                $built->{$id} = $mod;
                my $funcs = _unpack_ir_value( $f->{functions}, $objs, $built ) // [];
                my %seen;
                my @uniq;
                for my $fn (@$funcs) {
                    next if $seen{$fn}++;
                    push @uniq, $fn;
                }
                $mod->_set_functions( [] );
                $mod->add_function($_) for @uniq;
                $mod->retain_first( $f->{_retained} // 0 );
                $mod->set_perceus_annotations( _unpack_ir_value( $f->{_perceus_annotations}, $objs, $built ) // {} );
                $mod->set_class_info( _unpack_ir_value( $f->{_class_info}, $objs, $built ) // {} );
                $mod->set_rodata( _unpack_ir_value( $f->{_rodata}, $objs, $built ) // {} );
                $mod->set_package_versions( _unpack_ir_value( $f->{_package_versions}, $objs, $built ) // {} );
                return $mod;
            }
            elsif ( $c =~ /^Brocken::Lindsay::IR::Instruction/ ) {
                my %args = (
                    opcode   => $f->{opcode},
                    operands => _unpack_ir_value( $f->{operands}, $objs, $built ) // [],
                    type     => _unpack_ir_value( $f->{type}, $objs, $built ),
                    ( defined $f->{name} ? ( name => $f->{name} ) : () ),
                    ( defined $f->{file} ? ( file => $f->{file} ) : () ),
                    ( defined $f->{line} ? ( line => $f->{line} ) : () ),
                    ( defined $f->{col}  ? ( col  => $f->{col} ) : () ),
                );
                $args{predicate}        = $f->{predicate} if exists $f->{predicate};
                $args{dest_block}       = _unpack_ir_value( $f->{dest_block}, $objs, $built )  if exists $f->{dest_block};
                $args{true_block}       = _unpack_ir_value( $f->{true_block}, $objs, $built )  if exists $f->{true_block};
                $args{false_block}      = _unpack_ir_value( $f->{false_block}, $objs, $built ) if exists $f->{false_block};
                $args{callee}           = _unpack_ir_value( $f->{callee}, $objs, $built )      if exists $f->{callee};
                if ( exists $f->{target_ref} ) { $args{target} = _unpack_ir_value( $f->{target_ref}, $objs, $built ); }
                elsif ( exists $f->{target} )  { $args{target} = $f->{target}; }
                $args{word}             = $f->{word} if exists $f->{word};
                $args{target_type}      = _unpack_ir_value( $f->{target_type}, $objs, $built ) if exists $f->{target_type};
                $args{allocated_type}   = _unpack_ir_value( $f->{allocated_type}, $objs, $built ) if exists $f->{allocated_type};
                $args{count}            = _unpack_ir_value( $f->{count}, $objs, $built ) if exists $f->{count};
                $args{debug_name}       = $f->{debug_name} if exists $f->{debug_name};
                $args{debug_type_name}  = $f->{debug_type_name} if exists $f->{debug_type_name};
                $args{order}            = $f->{order} if exists $f->{order};
                $args{element_type}     = _unpack_ir_value( $f->{element_type}, $objs, $built ) if exists $f->{element_type};
                $args{base_type}        = _unpack_ir_value( $f->{base_type}, $objs, $built ) if exists $f->{base_type};
                $args{struct_field_idx} = $f->{struct_field_idx} if exists $f->{struct_field_idx};
                $args{incoming}         = _unpack_ir_value( $f->{incoming}, $objs, $built ) if exists $f->{incoming};
                my $ins = $c->new(%args);
                $built->{$id} = $ins;
                return $ins;
            }
            die "Cannot deserialize core snapshot object: $c";
        }
        die "Bad snapshot node";
    }

    method _load_core_snapshot_disk($key) {
        my $path = $self->_core_snapshot_cache_path($key);
        return undef unless defined $path && -f $path;
        my $payload = eval { Storable::lock_retrieve($path) };
        return undef unless $payload && ref $payload eq 'HASH' && $payload->{v} == 2;
        my $objs  = $payload->{objs} // [];
        my $built = {};
        my $snap  = eval { _unpack_ir_value( $payload->{root}, $objs, $built ) };
        return undef if $@ || ref($snap) ne 'HASH';
        return $snap;
    }

    method _store_core_snapshot_disk( $key, $snapshot ) {
        my $path = $self->_core_snapshot_cache_path($key);
        return unless defined $path;
        my $dir = $self->_core_snapshot_cache_dir();
        return unless defined $dir;
        eval { make_path($dir) };
        return if $@;

        # The module/platform objects are not needed for restore (restore uses module_functions + the scalar/platform-key
        # fields). Dropping them keeps the snapshot small and avoids serializing live platform objects.
        my %copy = %$snapshot;
        delete @copy{qw(module platform target_platform)};

        my $seen = {};
        my $objs = [];
        my $root = eval { _pack_ir_value( \%copy, $seen, $objs ) };
        return if $@;
        my $tmp = $path . ".tmp.$$";
        my $ok = eval { Storable::nstore( { v => 2, root => $root, objs => $objs }, $tmp ); 1 };
        if ( $ok && -f $tmp ) {
            rename $tmp, $path or unlink $tmp;
        }
        else {
            unlink $tmp if -f $tmp;
        }
        return;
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
        my $key = join "\0", $runtime, $mtime, $size, Brocken::Jenny::Codegen::compiler_fingerprint(), _platform_lowering_key($platform),
            _platform_lowering_key( $self->platform ), $target_is_wasm, $fuel, $mem_limit, $capabilities;
        if ( !exists $core_snapshot_cache{$key} ) {
            my $snapshot = $self->_load_core_snapshot_disk($key);
            if ( !defined $snapshot ) {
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
                    $self->_store_core_snapshot_disk( $key, $snapshot );
                }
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
