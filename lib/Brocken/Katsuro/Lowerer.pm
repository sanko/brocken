use v5.42;
use feature qw[class];
no warnings qw[experimental::class experimental::builtin];
class Brocken::Katsuro::Lowerer v0.0.1 {
    use Brocken::Lindsay::IR;
    use Brocken::Lindsay::IR::Builder;
    use Brocken::ICB;
    use Brocken::Katsuro::PodTable ();
    use Carp                       ();
    use Digest::MD5                ();
    use Scalar::Util               qw[blessed refaddr];

    # Native `fiber_create` carves one 64 KiB stack with the FCB at its top. OpenBSD allocates that whole block with
    # mmap(MAP_STACK) (ThreadHeap::alloc_stack) so the kernel's stack-pointer check accepts it, and the hidden fiber
    # record must therefore munmap it. mmap rounds the request up to a whole page, so the recorded length is the stack
    # plus one page: enough to cover the FCB at the top (which fits in that page) without unmapping a neighboring
    # mapping.
    use constant FIBER_STACK_SIZE       => 64 * 1024;
    use constant FIBER_BLOCK_UNMAP_SIZE => 64 * 1024 + 4096;
    #
    field $module : param = Brocken::Lindsay::IR::Module->new( name => 'main' );
    field $platform : reader : param = undef;

    # Whether the back end is Wasm. `platform` is deliberately left unset here (see `Brocken::compile`), so this
    # carries the one target fact the front end needs: the Wasm lowerer cannot yet push a rodata reference, so the
    # runtime type-mismatch diagnostic -- which `warn`/`die` share -- is native-only.
    field $target_is_wasm : param = 0;

    # The actual link target. `$platform` is deliberately left unset by `Brocken->compile` so runtime source keeps its
    # portable C symbol names, but the entry prologue still needs to know whether it is building a Windows image.
    field $target_platform : param = undef;

    # Set when the user program reads a process-backed global. The Wasm linker uses it to decide whether to emit WASI
    # argv/environ imports; programs that never mention @ARGV or %ENV keep the old import-free module shape.
    field $uses_process_state : param : reader = 0;
    field $features                            = {};    # enabled `use feature '...'` names from the current Program
    field $source_types                        = {};    # variable name -> declared source type, for boundary checks that IR cannot express
    field $fuel          : param = $Brocken::default_fuel;
    field $mem_limit     : param = $Brocken::default_mem_limit;
    field $capabilities  : param = $Brocken::default_capabilities;
    field $tooling_build : param = 0;                                # opt-in tooling-only diagnostics; release lowering is unchanged
    field $builder = Brocken::Lindsay::IR::Builder->new();
    field $current_func;
    field $current_block;
    field $current_class;                                            # class name when inside a method/ADJUST
    field $current_package;                                          # namespace from the innermost `package NAME` (see _qualify)
    field $symbols                        = {};       # "name" -> ptr (alloca or GEP result)
    field $functions                      = {};       # "name" -> Brocken::Lindsay::IR::Function
    field $classes : reader               = {};       # "ClassName" -> { fields => [...], total_size => N, methods => [...], struct_type => T }
    field $known_class_names              = {};       # "ClassName" -> 1 (every class name in the program, scanned before registration)
    field $roles                          = {};       # "RoleName" -> RoleDecl (compile-time fragments only; never classes)
    field $class_roles                    = {};       # "ClassName" -> [role names], for validation and class metadata
    field $class_requirements             = {};       # "ClassName" -> [ [role name, RequiresDecl], ... ]
    field $package_versions : reader      = {};       # "Package::Name" -> declared version, from `package NAME VERSION`
    field $block_id                       = 0;
    field $value_id                       = 0;        # monotonic counter making local SSA storage names unique
    field $fiber_wrapper_id               = 0;        # monotonic counter for synthesized static fiber entry functions
    field $add_fiber_record_class : param = 1;        # user modules get the GC-owned fiber record; the core snapshot does not
    field $isolate_wrapper_id             = 0;        # monotonic counter for synthesized static isolate entry functions
    field $thread_wrapper_id              = 0;        # monotonic counter for synthesized static shared-thread entry functions
    field $var_class                      = {};       # var_name -> class_name (for ptr vars from constructors)
    field $function_return_class          = {};       # func_name -> class_name (for functions returning a class ptr)
    field $function_tuple_returns         = {};       # func_name -> [ IR type, ... ] for a multi-value `:returns(...)`
    field $function_tuple_type_names      = {};       # func_name -> [ surface type name, ... ] for `want(TYPE)`
    field $function_param_types           = {};       # func_name -> [ declared source type name, ... ] for user parameters
    field $param_defaults                 = {};       # "name" -> [ {name, default}, ... ] per user parameter, for omitted trailing args
    field $param_ref_shapes               = {};       # func_name -> [ ref metadata or undef, ... ] per user parameter
    field $needs_rc                       = {};       # var_name -> 1 (RC-tracked variable: an Any box or a class instance)
    field $rc_owner                       = {};       # var_name -> owning $_dyn_scope_stack entry (declaring block/loop scope)
    field $class_owned                    = {};       # var_name -> class_name (an owned class instance; released through its destructor)
    field $class_escaped                  = {};       # var_name -> 1 (used as a value, so its instance must not be reclaimed)
    field $borrowed_params                = {};       # param_name -> 1 (caller-owned Any parameter; the callee must not release it)
    field $weak_var                       = {};       # var_name -> 1 (a weak local: it stores without owning a reference)
    field $promote_any                    = {};       # var_name -> 1 (a `bool` local widened to a boxed `Any`; see _scan_promotions)
    field $returns_owned                  = {};       # func_name -> 1 (a dynamic return hands the caller an owned +1 reference)
    field $class_returns_owned            = {};       # func_name -> 1 (a class-returning call hands the caller an owned instance)
    field $variadic_functions             = {};       # func_name -> 1 (no parameter list: arguments bind to `@_`; no arity checks)
    field $named_params                   = {};       # func_name -> { param_name => user_index } for colon-prefixed named parameters
    field $array_elem_types               = {};       # '@name' -> element IR type (for heap-array GEP scaling)
    field $array_counts                   = {};       # '@name' -> compile-time element count, when it is a constant
    field $growable_arrays                = {};       # '@name' -> element-type name for a runtime-sized (growable) local array
    field $array_owned_elem               = {};       # '@name' -> 1 (heap array whose `Any` elements are owned; released by array_release)
    field $hash_var                       = {};       # var_name -> 1 (a local %hash; its slot holds a tag-8 table released by hash_release)
    field $hash_value_type                = {};       # var_name -> IR type of the hash's stored values (defaults to dynamic)
    field $ref_info                       = {};       # var_name -> Expr::Ref whose pointer the variable holds (postderef metadata)
    field $regex_descriptor_slots         = {};       # refaddr(slot) -> 1 for a scalar statically known to hold a qr// descriptor
    field $rodata : reader                = {};       # label -> bytes for string constants
    field $pod_document                   = undef;    # opt-in Pod6 document for the Program currently being lowered
    field $pod_table_requested            = 0;        # true when this Program reads $=pod or a Pod6 table builtin
    field $pod_table_value                = undef;    # cached RodataRef for the lazily emitted Pod6 block table
    field $writer_map                     = {};       # "Class::name" -> class name (auto-generated writers return their receiver)
    field $_loop_header_blocks            = [];       # stack of header block labels
    field $_loop_check_blocks             = [];       # stack of iteration-check block labels (counter guard)
    field $_loop_exit_blocks              = [];       # stack of exit block labels for break (last)
    field $_loop_body_scopes              = [];       # stack of dynamic-stack scopes opened for each in-progress loop body
    field $_loop_handler_depths
        = [];    # stack of $_try_handler_depth at each loop's entry, so `last`/`next` pop what a `try` inside the loop body pushed
    field $_loop_cleanup_depths  = [];         # stack of $_try_cleanup_stack sizes at each loop's entry, for non-local `finally` execution
    field $_try_handler_depth    = 0;          # number of try-body exception handlers pushed and not yet popped, so `return` can pop them
    field $_try_cleanup_stack    = [];         # active try bodies/catches with a finally block, innermost last
    field $_dyn_scope_stack      = [];         # stack of scope records for each in-progress block/loop (RC ownership)
    field $_local_active_flags   = {};         # refaddr(local AST) -> i64 alloca; 1 only while its saving is live
    field $_local_unwind_records = [];         # declaration-order saves for the function's hidden cross-frame cleanup
    field $_local_unwind_handler = 0;          # a cleanup-kind SJLJ handler was pushed for this function's locals
    field $_local_unwind_landing_block;        # hidden landing block shared by native EH and SJLJ local cleanup
    field $_active_lock_depth         = 0;     # compile-time lock scopes around the statement being lowered
    field $_once_blocking_depth       = 0;     # compile-time once scopes that a claimant is still initializing
    field $_permit_blocking_depth     = 0;     # compile-time permit scopes holding a semaphore permit
    field $_once_scope_id             = 0;     # hidden status local names for synthesized once scopes
    field $_mutex_lowered_handles     = {};    # refaddr(IR value) -> 1 for handles captured by a synthesized `lock` cleanup
    field $_rwlock_lowered_handles    = {};    # refaddr(IR value) -> 1 for handles captured by a synthesized read/write lock cleanup
    field $_once_lowered_handles      = {};    # refaddr(IR value) -> 1 for handles captured by a synthesized once cleanup
    field $_semaphore_lowered_handles = {};    # refaddr(IR value) -> 1 for handles captured by a synthesized permit cleanup
    field $_thread_consumers          = {};    # refaddr(handle storage or create result) -> { refaddr(consumer AST) => op }
    field $_thread_aliases            = {};    # refaddr(handle storage) -> { refaddr(alias storage) => 1 } for typed copies
    field $_active_lock_handles       = [];    # stack of { ast, handle, kind, lock_order } for active mutex/read/write lock scopes
    field $_lock_order_edges          = {};    # tooling-only nested lock-order graph: key -> { key => 1 }
    field $_lock_order_labels         = {};    # stable key -> display label for lock-order diagnostics
    field $_cancel_tokens             = [];    # stack of lowered Atomic<i64> tokens for in-progress cancellation scopes
    field $fuel_exit_block;                    # set in lower_function, used by call-site fuel checks
    field $_want_override   = undef;  # i64 mask forced on a call while lowering a list-consuming position (a `for` iterable or an argument list)
    field $_list_ctx        = 0;      # 1 while lowering an expression that sits in list context (a slice there yields its list, not its last element)
    field $closure_cells    = {};     # func_name -> { var_name => 1 } locals/params that a nested closure captures
    field $captured_cell    = {};     # var_name -> 1 (in the function being lowered: names that live in an immortal heap cell)
    field $anon_counter     = 0;      # monotonic counter naming synthesized hidden closure functions
    field $closure_arity    = {};     # var_name -> N (user-parameter count of the closure currently bound to a variable)
    field $worker_bodies    = {};     # refaddr(AnonSub) -> inline isolate/thread worker metadata for the hoist pass
    field $state_decls      = {};     # slot -> { ast, type } for every persistent declaration in the program
    field $state_slot_count = 0;      # number of persistent-state cells this program needs
    field $state_var        = {};     # var_name -> 1 for persistent variables visible in the function being lowered
    field $global_slots     = {};     # qualified name -> state slot for each `our` package global
    field $state_table_slot;          # per-function alloca caching the isolate's state-table pointer
    field $uses_io_handles  = 0;      # 1 when the program selects STDOUT/STDERR on say/print
    field $io_handle_slots  = {};     # standard handle name -> hidden state slot holding its singleton pointer
    field $uses_match_state = 0;      # 1 when a capture regex or a match special needs the hidden match record
    field $match_state_slot;          # hidden state slot holding the per-isolate match-record pointer

    #
    method unique_block_name($prefix) { $prefix . '_' . $block_id++ }

    # Local storage names must be unique across a function: the codegen resolves every operand through its SSA
    # name, so an alloca `%c.addr` and a field GEP `%c.addr` would otherwise alias each other and a later load would
    # read the wrong storage. Every user local goes through here; the fixed `%__heap_base.addr` / `%self.addr` slots
    # and the parameter spill slots keep their conventional names (DWARF derives them).
    method unique_value_name($base) { $base . '.' . ( $value_id++ ) }

    # Field attribute records -- Parser stores each attribute as { name => 'reader', arg => undef } and
    # { name => 'param', arg => 'amount' } -- so accessor/param naming can consult the custom-name payload.
    method attr_rec( $recs, $name ) {
        for my $r ( $recs->@* ) { return $r if $r->{name} eq $name; }
        return undef;
    }
    method has_attr( $recs, $name ) { return defined $self->attr_rec( $recs, $name ) }

    method attr_arg( $recs, $name ) {
        my $r = $self->attr_rec( $recs, $name );
        return defined $r ? $r->{arg} : undef;
    }

    # Perl strips exactly one leading underscore when deriving a default accessor/param name from a field named
    # `$_foo`, and `$__bar` keeps one underscore:  _foo -> foo, __bar -> _bar.
    method strip_underscore($name) {
        $name =~ s/^_//;
        return $name;
    }

    # Source type names for the gated shared-memory thread domain. They lower to ordinary pointer bits, but keeping the
    # names here lets the lowerer reject the whole domain on Wasm until native thread primitives land.
    my %ATOMIC_ELEMENT_TYPES = map { $_ => 1 } qw[i64 u64 bool ptr];
    my %SHARED_THREAD_TYPES  = map { $_ => 1 } qw[
        thread shared mutex condvar rwlock barrier once semaphore Atomic<i64> Atomic<u64> Atomic<bool> Atomic<ptr>
    ];

    # Explicit memory orders for the shared-memory atomic scalar surface. Loads cannot release, stores cannot acquire,
    # and RMW/fence operations accept the full C++-style set. The order is validated at source and carried into IR;
    # native backends currently serialize every accepted order with the shared process mutex.
    my %ATOMIC_LOAD_ORDERS  = map { $_ => 1 } qw[relaxed acquire seq_cst];
    my %ATOMIC_STORE_ORDERS = map { $_ => 1 } qw[relaxed release seq_cst];
    my %ATOMIC_RMW_ORDERS   = map { $_ => 1 } qw[relaxed acquire release acq_rel seq_cst];
    my %TYPE_MAP            = (
        i1             => Brocken::Lindsay::IR::Type::i1(),
        i8             => Brocken::Lindsay::IR::Type::i8(),
        i16            => Brocken::Lindsay::IR::Type::i16(),
        i32            => Brocken::Lindsay::IR::Type::i32(),
        i64            => Brocken::Lindsay::IR::Type::i64(),
        i128           => Brocken::Lindsay::IR::Type::i128(),
        u8             => Brocken::Lindsay::IR::Type::u8(),
        u16            => Brocken::Lindsay::IR::Type::u16(),
        u32            => Brocken::Lindsay::IR::Type::u32(),
        u64            => Brocken::Lindsay::IR::Type::u64(),
        u128           => Brocken::Lindsay::IR::Type::u128(),
        f32            => Brocken::Lindsay::IR::Type::f32(),
        f64            => Brocken::Lindsay::IR::Type::f64(),
        ptr            => Brocken::Lindsay::IR::Type::ptr(),
        void           => Brocken::Lindsay::IR::Type::void(),
        int            => Brocken::Lindsay::IR::Type::i64(),
        bool           => Brocken::Lindsay::IR::Type::i1(),
        Int            => Brocken::Lindsay::IR::Type::i64(),
        Float          => Brocken::Lindsay::IR::Type::f64(),
        Bool           => Brocken::Lindsay::IR::Type::i1(),
        Any            => Brocken::Lindsay::IR::Type::dynamic(),
        chan           => Brocken::Lindsay::IR::Type::ptr(),
        thread         => Brocken::Lindsay::IR::Type::ptr(),
        shared         => Brocken::Lindsay::IR::Type::ptr(),
        mutex          => Brocken::Lindsay::IR::Type::ptr(),
        condvar        => Brocken::Lindsay::IR::Type::ptr(),
        rwlock         => Brocken::Lindsay::IR::Type::ptr(),
        barrier        => Brocken::Lindsay::IR::Type::ptr(),
        once           => Brocken::Lindsay::IR::Type::ptr(),
        semaphore      => Brocken::Lindsay::IR::Type::ptr(),
        String         => Brocken::Lindsay::IR::Type::ptr(),
        'Atomic<i64>'  => Brocken::Lindsay::IR::Type::ptr(),
        'Atomic<u64>'  => Brocken::Lindsay::IR::Type::ptr(),
        'Atomic<bool>' => Brocken::Lindsay::IR::Type::ptr(),
        'Atomic<ptr>'  => Brocken::Lindsay::IR::Type::ptr()
    );

    # Native representation types for constants (never dynamic/boxed)
    my %TYPE_NATIVE_MAP = (
        int            => Brocken::Lindsay::IR::Type::i64(),
        bool           => Brocken::Lindsay::IR::Type::i1(),
        Int            => Brocken::Lindsay::IR::Type::i64(),
        Bool           => Brocken::Lindsay::IR::Type::i1(),
        Any            => Brocken::Lindsay::IR::Type::i64(),
        String         => Brocken::Lindsay::IR::Type::ptr(),
        i1             => Brocken::Lindsay::IR::Type::i1(),
        i8             => Brocken::Lindsay::IR::Type::i8(),
        i16            => Brocken::Lindsay::IR::Type::i16(),
        i32            => Brocken::Lindsay::IR::Type::i32(),
        i64            => Brocken::Lindsay::IR::Type::i64(),
        i128           => Brocken::Lindsay::IR::Type::i128(),
        u8             => Brocken::Lindsay::IR::Type::u8(),
        u16            => Brocken::Lindsay::IR::Type::u16(),
        u32            => Brocken::Lindsay::IR::Type::u32(),
        u64            => Brocken::Lindsay::IR::Type::u64(),
        u128           => Brocken::Lindsay::IR::Type::u128(),
        f32            => Brocken::Lindsay::IR::Type::f32(),
        f64            => Brocken::Lindsay::IR::Type::f64(),
        chan           => Brocken::Lindsay::IR::Type::ptr(),
        thread         => Brocken::Lindsay::IR::Type::ptr(),
        shared         => Brocken::Lindsay::IR::Type::ptr(),
        mutex          => Brocken::Lindsay::IR::Type::ptr(),
        condvar        => Brocken::Lindsay::IR::Type::ptr(),
        rwlock         => Brocken::Lindsay::IR::Type::ptr(),
        barrier        => Brocken::Lindsay::IR::Type::ptr(),
        once           => Brocken::Lindsay::IR::Type::ptr(),
        semaphore      => Brocken::Lindsay::IR::Type::ptr(),
        ptr            => Brocken::Lindsay::IR::Type::ptr(),
        void           => Brocken::Lindsay::IR::Type::void(),
        'Atomic<i64>'  => Brocken::Lindsay::IR::Type::ptr(),
        'Atomic<u64>'  => Brocken::Lindsay::IR::Type::ptr(),
        'Atomic<bool>' => Brocken::Lindsay::IR::Type::ptr(),
        'Atomic<ptr>'  => Brocken::Lindsay::IR::Type::ptr()
    );

    # The native type names, grouped by the kind of value each holds. A declared native type is a hint, not a
    # guarantee: a variable handed a value of an incompatible kind is promoted to a boxed `Any` so the value survives
    # (see `_scan_promotions`). `bool`/`Bool` are ints here but are handled specially -- they are *logical*, so any
    # value that is not itself a boolean degrades them.
    my %NATIVE_KIND = (
        i1      => 'int',
        i8      => 'int',
        i16     => 'int',
        i32     => 'int',
        i64     => 'int',
        i128    => 'int',
        u8      => 'int',
        u16     => 'int',
        u32     => 'int',
        u64     => 'int',
        u128    => 'int',
        int     => 'int',
        bool    => 'int',
        Bool    => 'int',
        f32     => 'float',
        f64     => 'float',
        chan    => 'ptr',
        thread  => 'ptr',
        shared  => 'ptr',
        mutex   => 'ptr',
        condvar => 'ptr',
        rwlock  => 'ptr',
        barrier => 'ptr',
        ptr     => 'ptr'
    );

    # Internal Brocken I/O handle descriptors. These are not source-level values yet; the bareword standard handles
    # lower to 32-byte leaf objects with these fields. Mode bit 1 is read, bit 2 is write. Read-capable handles pack a
    # pointer to a separate raw input buffer into the upper bits of the error word: malloc pointers are at least 8-byte
    # aligned, so the low byte stays free for the latched error flag. The side buffer is deliberately outside the
    # managed heap because the leaf descriptor's aux word (which would mark scanned pointers) is reserved for the GC tag.
    my %IO_HANDLE_LAYOUT = ( STDIN => { fd => 0, mode => 1 }, STDOUT => { fd => 1, mode => 2 }, STDERR => { fd => 2, mode => 2 } );
    my $IO_MODE_MASK     = 0xff;    # low byte of the descriptor's error word
    my $IO_STATE_SHIFT   = 8;       # input side-buffer pointer lives above the error byte
    my $IO_STATE_HEADER  = 40;      # buffer ptr, capacity, start, end, eof
    my $IO_BUFFER_SIZE   = 4096;    # raw read-ahead chunk

    # The `Brocken::*` intrinsics that yield no value -- the stores write through a pointer and hand back nothing.
    # They are what a bare expression statement in `core.brocken` most often is (`sub set_x { Brocken::store_i64(...) }`),
    # so the implicit-return analysis has to know they are void or a setter would be inferred to return a value.
    my %VOID_INTRINSICS = map { $_ => 1 } qw[
        store_i64 store_i8 store_u8 store_i32 store_u32 store_f64 store_u16
        mutex_init mutex_lock mutex_unlock cond_init cond_wait cond_signal cond_broadcast
        chan_send chan_close thread_detach thread_yield thread_sleep atomic_store atomic_store_i64 atomic_fence
        mutex_acquire mutex_release condvar_wait condvar_signal condvar_broadcast
        rwlock_read_lock rwlock_read_unlock rwlock_write_lock rwlock_write_unlock barrier_wait
    ];

    method _loc($ast) {
        my $f = $ast->file // '';
        my $l = $ast->line // 0;
        my $c = $ast->col  // 0;
        return $f ? "$f line $l, col $c" : "line $l, col $c";
    }

    # The element spelling of an `Atomic<T>` source type. `undef` means the source name is not an atomic cell; the
    # parser accepts only the four element types below, but the lowerer also sees hand-built ASTs and offset cells.
    method _atomic_element_type($name) {
        return undef unless defined $name && $name =~ /^Atomic<(.+)>$/;
        my $element = $1;
        return $ATOMIC_ELEMENT_TYPES{$element} ? $element : undef;
    }

    method _is_shared_source_type($name) {
        return 1
            if defined $name &&
            ( $name eq 'shared' ||
            $name eq 'mutex'   ||
            $name eq 'condvar' ||
            $name eq 'rwlock'  ||
            $name eq 'barrier' ||
            $name eq 'once'    ||
            $name eq 'semaphore' );
        return defined $self->_atomic_element_type($name) ? 1 : 0;
    }

    method _atomic_ir_type($element) {
        return Brocken::Lindsay::IR::Type::i64() if $element eq 'i64';
        return Brocken::Lindsay::IR::Type::u64() if $element eq 'u64';
        return Brocken::Lindsay::IR::Type::i1()  if $element eq 'bool';
        return Brocken::Lindsay::IR::Type::ptr() if $element eq 'ptr';
        Carp::croak("Unknown atomic element type '$element'");
    }

    method _reject_shared_thread_type($name) {
        return unless defined $name && $SHARED_THREAD_TYPES{$name};
        return unless $target_is_wasm;
        Carp::croak("Shared-memory threads are not supported on Wasm targets at $name") if $self->_atomic_element_type($name);
        Carp::croak("Shared-memory thread types are not supported on Wasm targets ('$name')");
    }

    method type_from_name($name) {
        $self->_reject_shared_thread_type($name);
        return $TYPE_MAP{$name} if exists $TYPE_MAP{$name};

        # A class name used as a type is a bare instance pointer. The name may be qualified (`Pkg::Node`) or bare, so
        # consult the pre-scanned set and the current package's spelling.
        return Brocken::Lindsay::IR::Type::ptr() if $self->is_class_type_name($name);
        Carp::croak("Unknown type '$name'");
    }

    # Is `$name` a declared (or forward-declared) class name? Used to treat a class name as a `ptr` type annotation
    # and, in `register_class`, to record the class a field refers to.
    method is_class_type_name($name) {
        return 0 unless defined $name && length $name;
        return 1 if $known_class_names->{$name} || $classes->{$name};
        if ( defined $current_package && length $current_package && index( $name, '::' ) < 0 ) {
            my $qualified = $current_package . '::' . $name;
            return 1 if $known_class_names->{$qualified} || $classes->{$qualified};
        }
        return 0;
    }

    # Prefix a bare declaration name with its package. A name that already contains `::` is absolute, so
    # `package P; sub P::x` stays `P::x` rather than becoming `P::P::x`.
    method _qualify( $name, $package ) {
        return $name unless defined $package && length $package;
        return $name if index( $name, '::' ) >= 0;
        return $package . '::' . $name;
    }

    # Resolve a class name as written inside the current package: a declared fully-qualified name first, then the bare
    # spelling (for classes declared at the top level and referenced from another package).
    method _resolve_class_ident($name) {
        return $name if $classes->{$name};
        if ( defined $current_package && length $current_package ) {
            my $qualified = $current_package . '::' . $name;
            return $qualified if $classes->{$qualified};
        }
        return $name;
    }

    method native_type_from_name($name) {
        $self->_reject_shared_thread_type($name);
        return $TYPE_NATIVE_MAP{$name} // $self->type_from_name($name);
    }

    # The storage kind of a native type name, or undef when the name is not a native type.
    method _native_kind($name) {
        return undef unless defined $name;
        return $NATIVE_KIND{$name};
    }

    # The kind of a value of static type `$name`. The numeric and pointer families are the ones a native slot can
    # hold directly; `Any` is the dynamic/boxed kind, and a class name, `String`, `Array`, or `Hash` is a managed
    # reference. An unrecognised name is treated as a reference so a native slot never silently swallows it.
    method _value_kind($name) {
        return undef unless defined $name;
        return 'int'   if $name =~ /^(?:i1|i8|i16|i32|i64|i128|u8|u16|u32|u64|u128|int|bool|Bool)$/;
        return 'float' if $name eq 'f32' || $name eq 'f64';
        return 'ptr'
            if $name eq 'ptr'  ||
            $name eq 'chan'    ||
            $name eq 'thread'  ||
            $name eq 'shared'  ||
            $name eq 'mutex'   ||
            $name eq 'condvar' ||
            $name eq 'rwlock'  ||
            $name eq 'barrier' ||
            $self->_atomic_element_type($name);
        return 'string'  if $name eq 'String';
        return 'dynamic' if $name eq 'Any';
        return 'reference';
    }

    # Type size in bytes for field offset calculation. A sub-byte integer (`i1`/`bool`) still occupies one byte of
    # storage, so it rounds up rather than returning a fraction.
    method type_size($ir_type) {
        return 0 if $ir_type->kind eq 'void';
        return 8 if $ir_type->kind eq 'ptr' || $ir_type->kind eq 'dynamic';
        if ( $ir_type->kind eq 'int' || $ir_type->kind eq 'float' ) {
            my $bytes = $ir_type->bits / 8;
            return $bytes < 1 ? 1 : $bytes;
        }
        return 8;
    }

    # Natural alignment of a field. A field is placed at the next multiple of this, so mixed widths leave the gaps
    # the target ABI expects (`i64` after `i8` starts at an 8-byte boundary). The object header is 8 bytes, so every
    # instance starts 8-aligned.
    method type_align($ir_type) {
        return 8 if $ir_type->kind eq 'ptr' || $ir_type->kind eq 'dynamic';
        if ( $ir_type->kind eq 'int' || $ir_type->kind eq 'float' ) {
            my $bytes = $ir_type->bits / 8;
            return $bytes < 1 ? 1 : $bytes;
        }
        return 1;
    }

    method _align_up( $value, $align ) {
        return $value if $align <= 1;
        return ( $value + $align - 1 ) & ~( $align - 1 );
    }

    # A field that stores an owned reference the object must release: a dynamic (`Any`) box, or a class-typed
    # instance pointer. A `:weak` field owns nothing; a native or plain-pointer (String/ptr) field is not RC-tracked.
    method _field_is_owned_ref($fd) {
        return 0 unless $fd->{ir_type} && !$fd->{weak};
        return 1 if $fd->{ir_type}->kind eq 'dynamic';
        return 1 if $fd->{field_class};
        return 0;
    }

    # Decide whether a dynamic-returning function hands the caller an owned reference (+1) or a borrowed one (+0).
    # Caller-Borrows means a bare `return $param` yields the caller's own box, so no reference changes hands and the
    # caller must incref when it stores the result (F3). Every other dynamic return -- a local, a fresh box, a field
    # load, or a nested call -- yields a reference the callee owns and transfers, so the caller must not incref again
    # (F13). A function is owned if any dynamic return is not a bare, never-reassigned `Any` parameter; a parameter that
    # is assigned has been promoted to an owned slot and no longer qualifies. Owned functions normalize every dynamic
    # return to +1 in `lower_return`, so a single flag describes the whole function even when its returns mix.
    method _classify_return_ownership( $name, $return_type_name, $params_ast, $body, $field_names = {} ) {
        return unless defined $return_type_name && !ref($return_type_name) && $return_type_name eq 'Any';
        my %any_param = map { $_->{name} => 1 } grep { ( $_->{type} // 'Any' ) eq 'Any' } $params_ast->@*;
        my %assigned;
        my %locals;
        my @returns;
        $self->_scan_function_body( $body, \%assigned, \%locals, \@returns );

        # A body that falls off its end hands the caller its final expression, so that return participates in the
        # ownership verdict exactly as a `return EXPR` would.
        my $implicit = $self->_implicit_return_expr($body);
        push @returns, $implicit if defined $implicit;
        my $owned = 0;
        for my $expr (@returns) {

            # A bare `return;` (or `return ()`) hands back nothing, and a void trailing call is a discarded statement;
            # neither is an owned box, so neither makes the function owned. Counting them as owned is what put
            # `rt_write_stderr` -- whose only non-void-looking return was a `Brocken::libc(...)` tail -- into the owned
            # set and made a discarded call to it emit a `decref` with no heap base.
            next unless defined $expr;
            next if $self->_expr_is_void($expr);
            if ( $expr->isa('Brocken::Katsuro::AST::Expr::Var') ) {
                my $n = $expr->name;

                # A bare value the callee does not own is handed back unchanged, so the caller owns the box it stores
                # and must incref. Two cases qualify: a local shadow always wins (the exit cleanup will free it, so it
                # is owned), otherwise a field (the object owns the box) or a parameter that is never reassigned (the
                # caller owns the box, Caller-Borrows). An assigned parameter has been promoted to an owned slot.
                next if !$locals{$n} && ( $field_names->{$n} || ( $any_param{$n} && !$assigned{$n} ) );
            }
            $owned = 1;
            last;
        }
        $returns_owned->{$name} = $owned;
    }

    # Collect the local variable names, assignment targets, and return expressions anywhere in a function body.
    # Assignment is a statement, so the walk only descends statement containers; nested blocks, branches, and loops are
    # followed so a declaration or assignment on any path counts.
    method _scan_function_body( $block, $assigned, $locals, $returns, $fresh = undef ) {
        return unless $block;
        for my $stmt ( $block->statements->@* ) {
            if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::VarDecl') ) {

                # A `local` names the package cell for its dynamic extent; it is not a frame-owned temporary that the
                # scope-exit RC pass will release, so it must not be mistaken for an owned local here.
                unless ( ( $stmt->storage // 'my' ) eq 'local' ) {
                    $locals->{ $stmt->name } = 1;
                    $fresh->{ $stmt->name }  = 1 if $fresh && $self->_is_fresh_construction( $stmt->init );
                }
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::ListVarDecl') ) {
                $locals->{ $_->{name} } = 1 for $stmt->targets->@*;
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Assign') ) {
                my $t = $stmt->target;
                $assigned->{ $t->name } = 1 if $t->isa('Brocken::Katsuro::AST::Expr::Var');
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Return') ) {
                push @$returns, $stmt->expr;
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Block') ) {
                $self->_scan_function_body( $stmt, $assigned, $locals, $returns, $fresh );
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Lock') ||
                $stmt->isa('Brocken::Katsuro::AST::Stmt::Once') ||
                $stmt->isa('Brocken::Katsuro::AST::Stmt::Permit') ) {
                $self->_scan_function_body( $stmt->body, $assigned, $locals, $returns, $fresh );
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::If') ) {
                $self->_scan_function_body( $stmt->then, $assigned, $locals, $returns, $fresh );
                for my $e ( $stmt->elsif->@* ) { $self->_scan_function_body( $e->[1], $assigned, $locals, $returns, $fresh ); }
                $self->_scan_function_body( $stmt->else, $assigned, $locals, $returns, $fresh ) if $stmt->else;
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::While') ) {
                $self->_scan_function_body( $stmt->body, $assigned, $locals, $returns, $fresh );
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::TryCatch') ) {
                $self->_scan_function_body( $stmt->try_body,     $assigned, $locals, $returns, $fresh );
                $self->_scan_function_body( $stmt->catch_body,   $assigned, $locals, $returns, $fresh );
                $self->_scan_function_body( $stmt->finally_body, $assigned, $locals, $returns, $fresh );
            }
        }
    }

    # Collect every `local` declaration in a function body, including declarations on branches and inside loops. The
    # flags allocated from this walk let a hidden cleanup landing skip saves that were never executed before an
    # exception, and the records it seeds are completed with cell/save pointers during normal lowering.
    method _collect_local_decl_nodes( $block, $out ) {
        return unless $block;
        for my $stmt ( $block->statements->@* ) {
            if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::VarDecl') ) {
                push @$out, $stmt if ( $stmt->storage // 'my' ) eq 'local';
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Block') ) {
                $self->_collect_local_decl_nodes( $stmt, $out );
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::If') ) {
                $self->_collect_local_decl_nodes( $stmt->then, $out );
                $self->_collect_local_decl_nodes( $_->[1],     $out ) for $stmt->elsif->@*;
                $self->_collect_local_decl_nodes( $stmt->else, $out ) if $stmt->else;
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::While') || $stmt->isa('Brocken::Katsuro::AST::Stmt::For') ) {
                $self->_collect_local_decl_nodes( $stmt->body, $out );
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Lock') ||
                $stmt->isa('Brocken::Katsuro::AST::Stmt::Once') ||
                $stmt->isa('Brocken::Katsuro::AST::Stmt::Permit') ) {
                $self->_collect_local_decl_nodes( $stmt->body, $out );
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::TryCatch') ) {
                $self->_collect_local_decl_nodes( $stmt->try_body,     $out );
                $self->_collect_local_decl_nodes( $stmt->catch_body,   $out );
                $self->_collect_local_decl_nodes( $stmt->finally_body, $out );
            }
        }
        return;
    }

    # A call that returns a dynamic (`Any`) value whose callee was classified as owned hands back a reference the
    # callee already owns. The caller consumes it instead of taking a second reference (F13).
    method _owned_call_result($val) {
        return 0 unless ref $val;

        # A fiber transfer/yield hands the caller a box the resumed side deposited in the payload slot. Treat it as an
        # owned reference so storing it into an `Any` local consumes it instead of taking a second reference.
        return 1
            if $val->isa('Brocken::Lindsay::IR::Instruction::FiberTransfer') ||
            $val->isa('Brocken::Lindsay::IR::Instruction::FiberYield') ||
            $val->isa('Brocken::Lindsay::IR::Instruction::FiberReturn');
        return 0 unless $val->isa('Brocken::Lindsay::IR::Instruction::Call');
        return 0 unless $val->type && $val->type->kind eq 'dynamic';
        return 0 unless $val->callee;
        return $returns_owned->{ $val->callee->name } ? 1 : 0;
    }

    # Drop the reference an owned dynamic call result carries when it is used in a non-owning position: discarded, or
    # unboxed on the way into a native/pointer slot. Nowhere retains the box, so leaving it would strand the reference
    # until the arena is torn down. `decref` only returns the 16-byte header to the free list -- it never touches what
    # the payload points at -- so releasing a box whose payload was already copied out is safe; a slot that keeps the
    # box instead consumes the reference through `_owned_call_result` and must not call this.
    method _release_owned_call_temp( $val, $line, $col ) {
        return unless $self->_owned_call_result($val);

        # `decref` takes the heap base as its second argument. A core-runtime function has no `%__heap_base` parameter
        # (its own callers pass a heap base explicitly), so there is no operand to supply and a one-operand `decref`
        # would emit a call with a missing argument -- invalid Wasm and a stale register natively. Nothing in the
        # runtime hands back an owned user box, so there is nothing to release here; bail rather than emit the
        # malformed call.
        return unless $symbols->{'__heap_base'};
        my $hb = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
        $builder->build_decref( $val, $line, $col, $hb );
    }

    # Whether an expression constructs a fresh instance of a registered class (`Class->new(...)`). A fresh
    # construction is the one class-typed return shape that is unambiguously owned: the constructor writes refcount 1
    # and no other local holds a second reference.
    method _is_fresh_construction($expr) {
        if ( ref $expr && $expr->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && $expr->name eq 'fiber_create' ) {
            return exists $classes->{'__BrockenFiberRecord'} ? '__BrockenFiberRecord' : 0;
        }
        return 0 unless ref $expr && $expr->isa('Brocken::Katsuro::AST::Expr::MethodCall');
        return 0 unless $expr->method eq 'new';
        return 0 unless $expr->obj->isa('Brocken::Katsuro::AST::Expr::Ident');
        return $classes->{ $self->_resolve_class_ident( $expr->obj->name ) } ? 1 : 0;
    }

    # Classify a class-returning function's return ownership. Unlike a dynamic return (where a non-parameter return is
    # always a fresh box the callee owns), a returned instance may be a borrow of `$self`, of a class-typed parameter
    # (Caller-Borrows), or of an instance field. Releasing a borrow would double-free the caller's object, so this
    # classifier is deliberately conservative: a function is owned only when EVERY class-typed return is provably an
    # owned instance -- a fresh `Class->new`, a local that a fresh construction initialized and nothing reassigned, or
    # a call to a function already known owned. Anything else leaves the function borrowed, and the caller keeps the
    # reference it was handed (a leak, never a dangling free).
    method _classify_class_return_ownership( $name, $return_class, $params_ast, $body ) {
        return unless defined $return_class && $classes->{$return_class};
        my ( %assigned, %locals, %fresh, @returns );
        $self->_scan_function_body( $body, \%assigned, \%locals, \@returns, \%fresh );

        # A body that falls off its end hands the caller its final expression, so that return participates in the
        # ownership verdict exactly as a `return EXPR` would.
        my $implicit = $self->_implicit_return_expr($body);
        push @returns, $implicit if defined $implicit;

        # A `return 0` (or `return false`) hands back no instance and a null pointer is safe to release, so such a path
        # neither proves nor disproves ownership and is dropped before the verdict. Only the class-typed returns decide;
        # a function that never hands back an instance stays borrowed.
        my @substantive = grep { !$self->_is_null_return($_) } @returns;
        my $owned       = @substantive ? 1 : 0;
        for my $expr (@substantive) {
            unless ( $self->_class_return_is_owned( $expr, \%assigned, \%locals, \%fresh ) ) {
                $owned = 0;
                last;
            }
        }
        $class_returns_owned->{$name} = $owned;
    }

    # Whether a return expression is a null literal (`0` or `false`). Such a path yields no instance, and the caller's
    # scope-exit release tolerates a null instance (the runtime's release path short-circuits on it).
    method _is_null_return($expr) {
        return 0 unless defined $expr && $expr->isa('Brocken::Katsuro::AST::Expr::Const');
        return 1 if $expr->type eq 'Int'  && $expr->value == 0;
        return 1 if $expr->type eq 'Bool' && !$expr->value;
        return 0;
    }

    # One class-typed return is owned only for a proven-fresh instance; every other shape is treated as a borrow.
    method _class_return_is_owned( $expr, $assigned, $locals, $fresh ) {
        return 0 unless defined $expr;
        return 1 if $self->_is_fresh_construction($expr);
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Call') ) {
            return $class_returns_owned->{ $expr->func_name } ? 1 : 0;
        }

        # A bare variable is a borrow by default: `$self`, a class-typed parameter (Caller-Borrows), or an instance
        # field. It is owned only when it names a local that a fresh construction initialized and nothing reassigned.
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            my $n = $expr->name;
            return 0 if $n eq 'self';
            return 0 unless $locals->{$n} && !$assigned->{$n};
            return $fresh->{$n} ? 1 : 0;
        }
        return 0;
    }

    # A call (free sub or method) to a function classified as class-return-owned hands the caller an owned instance of
    # its known return class; anything else returns undef.
    method _owned_class_call($expr) {
        return undef unless ref $expr;
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Call') ) {
            return undef unless $class_returns_owned->{ $expr->func_name };
            return $function_return_class->{ $expr->func_name };
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::MethodCall') ) {
            my $recv = $self->_expr_class( $expr->obj );
            $recv = $current_class if !defined $recv && $expr->obj->isa('Brocken::Katsuro::AST::Expr::Var') && $expr->obj->name eq 'self';
            return undef unless defined $recv;
            my $full = $self->_resolve_method( $recv, $expr->method );
            return undef unless $full && $class_returns_owned->{$full};
            return $function_return_class->{$full};
        }
        return undef;
    }

    # A bare expression in statement position is the expression node itself; there is no Stmt::Expr wrapper. The last
    # such node in a function body is the implicit return value when the body falls off its end.
    method _is_expression_node($stmt) {
        return 0 unless defined $stmt;
        return ref($stmt) =~ /^Brocken::Katsuro::AST::Expr::/ ? 1 : 0;
    }

    # The expression a function body implicitly returns, or undef. Only a non-void trailing expression qualifies: a
    # void one (`Brocken::store_i64(...)`) is a side-effecting statement that is evaluated and discarded, which keeps a
    # `void` sub `void`.
    method _implicit_return_expr($body) {
        return undef unless $body && $body->statements->@*;
        my $last = $body->statements->[-1];
        return undef unless $self->_is_expression_node($last);
        return undef if $self->_expr_is_void($last);
        return $last;
    }

    # Whether a bare expression statement produces no value. A store intrinsic writes through a pointer and yields
    # nothing, and a call to a `void` function is void too. `say`/`print` are *not* void -- like Perl's, they yield a
    # bool (`_call_return_type_name` reports it even before their `puts` callee is registered). An unresolvable call is
    # treated as value-producing, so an untyped forward call still gets the benefit of the doubt and the re-inference
    # pass (Pass 1.4 in `lower_program`) corrects it once every callee is registered.
    method _expr_is_void($expr) {
        return 0 unless defined $expr;
        return 1 if $expr->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && $VOID_INTRINSICS{ $expr->name };
        return 1 if $expr->isa('Brocken::Katsuro::AST::Expr::UndefOp');
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Call') ) {
            my $name   = $expr->func_name;
            my $callee = $self->_resolve_callee_function($name);
            return 1 if $callee && $callee->return_type && $callee->return_type->kind eq 'void';
        }
        return 0;
    }

    # The registered IR function a call names, resolved the same way `lower_call_expr` does: by the bare spelling
    # first, then through the current package. Returns undef for a builtin or an as-yet-unregistered callee.
    method _resolve_callee_function($name) {
        my $callee = $functions->{$name};
        if ( !$callee && defined $current_package && length $current_package ) {
            $callee = $functions->{ $current_package . '::' . $name };
        }
        return $callee;
    }

    # The Brocken type name a call yields, for the return-type walk: the callee's IR return kind mapped back to a
    # name. `void` is returned as `void` so a void call is not mistaken for a value.
    method _call_return_type_name($expr) {
        my $name = $expr->func_name;

        # `say`/`print` yield a bool (true on success) exactly as Perl's do. Their `puts` callee is registered lazily
        # on first lowering, so answer from the name rather than waiting for it.
        return 'bool' if $name eq 'say' || $name eq 'print';
        return 'bool' if $expr->builtin_io && $name eq 'eof';
        return 'Any'  if $expr->builtin_io && $name eq 'readline';
        my $callee = $self->_resolve_callee_function($name);
        return undef unless $callee && $callee->return_type;
        my $kind = $callee->return_type->kind;
        return 'void' if $kind eq 'void';
        return 'Any'  if $kind eq 'dynamic';
        return 'ptr'  if $kind eq 'ptr';
        return 'f64'  if $kind eq 'float';
        return 'bool' if $kind eq 'int' && $callee->return_type->bits == 1;
        return 'i64';
    }

    # Return type inference
    method _infer_return_type($ast) {
        my $body = $ast->body;
        my %var_types;
        for my $p ( $ast->params->@* ) {
            $var_types{ $p->{name} } = $p->{type} // 'Any';
        }

        # Callee resolution for the implicit return uses the ambient package, but inference runs during registration
        # (Pass 1/1.4) when no body is being lowered, so pin it to the declaration's own package for the duration.
        my $saved_package = $current_package;
        $current_package = $ast->package;

        # The promotion scan and the return walk must agree on which variables are `Any`: a variable widened by
        # `_scan_promotions` makes a `return $flag` dynamic, so the inferred return type has to be `Any` too.
        # `_walk_return_types` applies the promotion when it reaches each declaration; a promoted parameter has no
        # declaration, so apply its promotion here as well.
        my $saved_promote = $promote_any;
        $promote_any = $self->_scan_promotions( $body, {%var_types} );
        $var_types{$_} = 'Any' for grep { $promote_any->{$_} } keys %var_types;
        my @types = $self->_walk_return_types( $body, \%var_types );

        # The body's final expression is the function's value when it falls off the end (Perl's implicit return), so
        # it participates in the inferred type. A void trailing expression is a discarded statement and contributes
        # nothing, which keeps a `void` sub that ends in `say(...)` void.
        my $implicit = $self->_implicit_return_expr($body);
        if ( defined $implicit ) {
            my $t = $self->_infer_expr_type( $implicit, \%var_types );
            push @types, $t if defined $t && $t ne 'void';
        }
        $promote_any     = $saved_promote;
        $current_package = $saved_package;
        return 'void' unless @types;
        my $acc = shift @types;
        for my $t (@types) { $acc = $self->_lub( $acc, $t ); }
        return $acc;
    }

    method _walk_return_types( $block, $var_types ) {
        my @types;
        for my $stmt ( $block->statements->@* ) {
            if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::VarDecl') ) {
                my $declared = $stmt->type // 'Any';
                $var_types->{ $stmt->name } = $promote_any->{ $stmt->name } ? 'Any' : $declared;
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::ListVarDecl') ) {
                for my $t ( $stmt->targets->@* ) {
                    $var_types->{ $t->{name} } = $promote_any->{ $t->{name} } ? 'Any' : ( $t->{type} // 'Any' );
                }
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Return') ) {
                if ( defined $stmt->expr ) {
                    push @types, $self->_infer_expr_type( $stmt->expr, $var_types );
                }
                else {
                    push @types, 'void';
                }
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::If') ) {
                my %t = %$var_types;
                push @types, $self->_walk_return_types( $stmt->then, \%t );
                for my $e ( $stmt->elsif->@* ) {
                    my %e = %$var_types;
                    push @types, $self->_walk_return_types( $e->[1], \%e );
                }
                if ( defined $stmt->else ) {
                    my %e = %$var_types;
                    push @types, $self->_walk_return_types( $stmt->else, \%e );
                }
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::While') ) {
                my %t = %$var_types;
                push @types, $self->_walk_return_types( $stmt->body, \%t );
            }
        }
        return @types;
    }

    # Generic atomics take their result type from the declared cell. A hand-built or untyped cell falls back to i64,
    # matching the legacy `atomic_*_i64` surface rather than widening the inferred return to `Any`.
    method _atomic_result_source_type($expr) {
        my $cell    = $expr->args->[0] // return 'i64';
        my $src     = $self->_atomic_source_type($cell);
        my $element = $self->_atomic_element_type($src) // return 'i64';
        return $element;
    }

    method _infer_expr_type( $expr, $var_types ) {
        return undef unless defined $expr;

        # A store intrinsic or a void call yields nothing; returning `void` lets the caller drop it from the
        # return-type walk rather than widening the function to `Any`.
        return 'void' if $self->_expr_is_void($expr);

        # Most `Brocken::*` intrinsics yield an unboxed scalar or address, never an owned box. Without this the
        # fallback below would call every intrinsic `Any`, and a runtime helper whose body ends in one
        # (`rt_write_stderr`'s trailing `Brocken::libc("write", ...)`) would be inferred `Any` and classified as
        # handing back an owned reference -- the bug that made a discarded `warn` emit a malformed `decref`.
        # Fiber transfers are the exception: their payload is one boxed `Any` value in both directions. `fiber_create`
        # is the other exception: its handle is a hidden class instance whose RC owns the malloc'd stack/FCB block.
        # (`builtin::` helpers are excluded: some of them yield a string or a list, so they keep the conservative
        # fallback rather than being mistaken for an integer.)
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && $expr->name !~ /^builtin::/ ) {
            my $name = $expr->name;
            return 'f64'                  if $name eq 'load_f64';
            return '__BrockenFiberRecord' if $name eq 'fiber_create';
            return 'ptr'                  if $name eq 'ptr_add'     || $name eq 'ptr_sub' || $name eq 'heap_base' || $name eq 'frame_addr';
            return 'chan'                 if $name eq 'chan_create' || $name eq 'chan_create_shared';
            return 'thread'               if $name eq 'thread_create';
            return 'mutex'                if $name eq 'mutex_create';
            return 'condvar'              if $name eq 'condvar_create';
            return 'rwlock'               if $name eq 'rwlock_create';
            return 'barrier'              if $name eq 'barrier_create';
            return 'once'                 if $name eq 'once_create';
            return 'semaphore'            if $name eq 'semaphore_create';
            return 'ptr'                  if $name eq 'thread_join_result';    # a tag-7 (value, exception) list pointer
            return $self->_atomic_result_source_type($expr)
                if $name eq 'atomic_load' || $name eq 'atomic_exchange' || $name eq 'atomic_cmpxchg' || $name eq 'atomic_fetch_add';
            return 'i64'
                if $name eq 'isolate_create'   ||
                $name eq 'isolate_join'        ||
                $name eq 'thread_join'         ||
                $name eq 'thread_id'           ||
                $name eq 'thread_is_alive'     ||
                $name eq 'atomic_load_i64'     ||
                $name eq 'atomic_exchange_i64' ||
                $name eq 'atomic_cmpxchg_i64'  ||
                $name eq 'atomic_fetch_add_i64';
            return 'Any' if $name eq 'fiber_call' || $name eq 'fiber_yield' || $name eq 'fiber_await';
            return 'i64';
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::CompiledRegex') ) {
            return 'ptr';    # qr// lowers to one immutable descriptor pointer
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Const') ) {
            return 'i64'    if $expr->type eq 'Int';
            return 'f64'    if $expr->type eq 'Float';
            return 'String' if $expr->type eq 'String';
            return 'Bool'   if $expr->type eq 'Bool';
            return 'Any';
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            return $var_types->{ $expr->name } // 'Any';
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Call') ) {
            return $self->_call_return_type_name($expr) // 'Any';
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::List') ) {
            return 'ptr';    # list returns a pointer to heap-allocated list data
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Hash') ) {
            return 'ptr';    # hash returns a pointer to heap-allocated hash data
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Each') ) {
            return 'ptr';    # each returns a pointer to a heap-allocated (key, value) list
        }
        return 'Any';
    }

    method _lub( $a, $b ) {
        return $b unless defined $a;
        return $a if $a eq $b;

        # `chan` is a source-level alias of `ptr`: keep a channel handle typed when branches agree on it, and fall
        # back to the more general pointer spelling when one branch produces an untyped pointer.
        return 'chan' if ( $a eq 'chan' && $b eq 'ptr' ) || ( $a eq 'ptr' && $b eq 'chan' );
        return 'Any';
    }

    # A native type is a hint about how a variable is stored, not a promise about what it holds. `maybe_convert_type`
    # will happily force a value of a different kind into the slot -- a class instance into an `i8` keeps only the low
    # byte of its pointer, a `String` becomes a small integer -- and silently lose it. Rather than truncate, a native
    # local that is handed a value its kind cannot hold is promoted to a boxed `Any` for the whole function, so the
    # value survives, and `lower_var_decl` warns. The promotion has to be decided before any body is lowered so the
    # declaration, every read, and every write agree on the promoted type.
    #
    # The scan is deliberately conservative: an expression whose type cannot be pinned down (a call, a field or
    # element read) is left alone -- such a store keeps its native slot and warns at runtime instead (`_emit_native_store_guard`).
    # A same-family value (any integer, any float, or any pointer) is stored normally, so `my i8 $x = $some_i64` and
    # `my f64 $x = 5` keep their slot rather than boxing.
    method _scan_promotions ( $block, $seed_types ) {
        my %types = %$seed_types;
        my %promoted;
        $self->_scan_promotions_block( $block, \%types, \%promoted );
        return \%promoted;
    }

    method _scan_promotions_block ( $block, $types, $promoted ) {
        return unless defined $block;
        for my $stmt ( $block->statements->@* ) {
            if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::VarDecl') ) {
                my $declared = $stmt->type // 'Any';
                $promoted->{ $stmt->name } = 1 if $self->_needs_any( $declared, $self->_static_expr_type( $stmt->init, $types ) );
                $types->{ $stmt->name }    = $promoted->{ $stmt->name } ? 'Any' : $declared;
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Assign') ) {
                my $target = $stmt->target;
                if ( $target->isa('Brocken::Katsuro::AST::Expr::Var') && $target->sigil eq '$' && !$promoted->{ $target->name } ) {
                    my $declared = $types->{ $target->name };
                    my $st       = $self->_static_assign_type( $stmt, $declared, $types );
                    if ( $self->_needs_any( $declared, $st ) ) {
                        $promoted->{ $target->name } = 1;
                        $types->{ $target->name }    = 'Any';
                    }
                }
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::If') ) {
                my %t = %$types;
                $self->_scan_promotions_block( $stmt->then, \%t, $promoted );
                for my $e ( $stmt->elsif->@* ) {
                    my %e_types = %$types;
                    $self->_scan_promotions_block( $e->[1], \%e_types, $promoted );
                }
                if ( defined $stmt->else ) {
                    my %e_types = %$types;
                    $self->_scan_promotions_block( $stmt->else, \%e_types, $promoted );
                }
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::While') ) {
                my %t = %$types;
                $self->_scan_promotions_block( $stmt->body, \%t, $promoted );
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::For') ) {
                my %t = %$types;
                $self->_scan_promotions_block( $stmt->body, \%t, $promoted );
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Block') ) {
                my %t = %$types;
                $self->_scan_promotions_block( $stmt, \%t, $promoted );
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Lock') ||
                $stmt->isa('Brocken::Katsuro::AST::Stmt::Once') ||
                $stmt->isa('Brocken::Katsuro::AST::Stmt::Permit') ) {
                my %t = %$types;
                $self->_scan_promotions_block( $stmt->body, \%t, $promoted );
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::TryCatch') ) {
                my %t = %$types;
                $self->_scan_promotions_block( $stmt->try_body, \%t, $promoted );
                my %catch_types = %$types;
                $catch_types{ $stmt->catch_var } = 'Any' if defined $stmt->catch_var;
                $self->_scan_promotions_block( $stmt->catch_body, \%catch_types, $promoted );
                my %f = %$types;
                $self->_scan_promotions_block( $stmt->finally_body, \%f, $promoted );
            }
        }
        return;
    }

    # The static type stored by an assignment `$stmt`, given the variable's current declared type. For a plain `=` it
    # is the RHS type; for a compound form it is the type the base operator produces, which is what lands in the slot.
    method _static_assign_type ( $stmt, $declared, $types ) {
        my $op = $stmt->op // '=';
        return $self->_static_expr_type( $stmt->expr, $types ) if $op eq '=';

        # `$b //= X` stores X only when the slot is undef, and a native slot never is, so nothing is ever stored.
        return $declared if $op eq '//=';

        # `$b ||= X` is `$b || X`, so it stores the same unified value the operator yields.
        if ( $op eq '||=' ) {
            my $rt = $self->_static_expr_type( $stmt->expr, $types );
            return $self->_static_binop_type( '||', $declared, $rt );
        }
        my $rt = $self->_static_expr_type( $stmt->expr, $types );
        return $self->_static_binop_type( substr( $op, 0, -1 ), $declared, $rt );
    }

    # Whether storing a value of static type `$src_type` into a variable declared `$declared` would lose the value.
    # A native slot is advisory, not a promise: it holds values of its own kind and is promoted to `Any` for anything
    # else. A pointer is a machine address, so an integer is an address too and a `ptr` accepts both directions of the
    # int/ptr pair (a null `0`, address arithmetic, a String, or a class instance all fit a `ptr`). The two numeric
    # kinds interconvert as they always have -- an int stores a float (truncated) and a float an int (widened) -- so
    # neither promotes; only a genuinely different kind (a managed reference into a number slot) does.
    #
    # `bool` is *logical*, not merely one bit wide: it holds only a genuine boolean, and every other value -- a wider
    # integer, a float, a reference -- would be masked to bit 0, so it promotes. An unknown/dynamic source (`Any`) is
    # left alone; the runtime warns instead, so a common `my i64 $x = $any_int` keeps its fast native slot.
    method _needs_any ( $declared, $src_type ) {
        return 0 unless defined $declared && defined $src_type;
        return 0 if $src_type eq 'Any';
        return 0 unless defined $self->_native_kind($declared);
        my $sk = $self->_value_kind($src_type);
        return 0 unless defined $sk;
        if ( $declared eq 'bool' || $declared eq 'Bool' ) {
            return $src_type =~ /^(?:bool|Bool|i1)$/ ? 0 : 1;
        }
        my $dk = $self->_native_kind($declared);

        # A `ptr` holds a machine address: a raw pointer, a String, a class instance, or an integer used as one.
        return 0 if $dk eq 'ptr' && $sk =~ /^(?:int|ptr|string|reference)$/;

        # The numeric kinds interconvert; a pointer is not numeric.
        return 0 if $dk =~ /^(?:int|float)$/ && $sk =~ /^(?:int|float|ptr)$/;
        return 1;
    }

    # The static Brocken type name of `$expr`, or undef when it cannot be pinned down. Only the forms whose type is
    # fixed by construction are recognised; calls, field reads, and element reads stay unknown.
    method _static_expr_type ( $expr, $types ) {
        return undef unless defined $expr;
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Paren') ) {
            return $self->_static_expr_type( $expr->expr, $types );
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::CompiledRegex') ) {
            return 'ptr';
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Const') ) {
            my $t = $expr->type;
            return 'bool' if $t eq 'Bool';
            if ( $t eq 'Int' ) {
                my $v = $expr->value;
                return 'i64' if ref $v;
                return ( $v == 0 || $v == 1 ) ? 'bool' : 'i64';
            }
            if ( $t eq 'Float' ) {
                my $v = $expr->value;
                return ( $v == 0 || $v == 1 ) ? 'bool' : 'f64';
            }
            return 'String' if $t eq 'String';
            return undef;
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            return 'String' if $expr->sigil eq '$' && $expr->name eq '@';                             # `$@`/`$EVAL_ERROR` is a string
            return 'i64'    if $expr->sigil eq '$' && ( $expr->name eq '$' || $expr->name eq '!' );
            return 'i64'    if $expr->sigil eq '@' && $expr->name eq 'ARGV';                          # scalar @ARGV is a count
            return 'Hash'   if $expr->sigil eq '%' && $expr->name eq 'ENV';
            return undef unless $expr->sigil eq '$';
            return $types->{ $expr->name };
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::ArrayIndex') ) {
            my $a = $expr->array;
            return 'String' if $a->isa('Brocken::Katsuro::AST::Expr::Var') && $a->name eq 'ARGV';
            return undef;
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::HashIndex') ) {
            my $h = $expr->hash;
            return 'String' if $h->isa('Brocken::Katsuro::AST::Expr::Var') && $h->sigil eq '%' && $h->name eq 'ENV';
            return undef;
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::UnOp') ) {
            my $op = $expr->op;
            return 'bool' if $op eq '!' || $op eq 'not';
            my $it = $self->_static_expr_type( $expr->expr, $types );
            return undef unless defined $it;
            return 'f64' if $it eq 'f32' || $it eq 'f64';
            return 'i64';
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::BinOp') ) {
            my $lt = $self->_static_expr_type( $expr->lhs, $types );
            my $rt = $self->_static_expr_type( $expr->rhs, $types );
            return $self->_static_binop_type( $expr->op, $lt, $rt );
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::IncDec') ) {
            return 'i64';
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Defined') || $expr->isa('Brocken::Katsuro::AST::Expr::Exists') ) {
            return 'bool';
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Ternary') ) {
            my $a = $self->_static_expr_type( $expr->then, $types );
            my $b = $self->_static_expr_type( $expr->else, $types );
            return undef unless defined $a && defined $b;
            return 'bool' if $a eq 'bool' && $b eq 'bool';
            return 'f64' if $a eq 'f64' || $b eq 'f64' || $a eq 'f32' || $b eq 'f32';
            return 'i64';
        }

        # A class instance, so a native slot cannot hold it. A fresh construction names its class directly; a call
        # classified as returning an owned instance names the class it returns.
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::MethodCall') ) {
            return $self->_resolve_class_ident( $expr->obj->name ) if $self->_is_fresh_construction($expr);
            my $owned = eval { $self->_owned_class_call($expr) };
            return $owned if $owned;
            return undef;
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Call') ) {
            my $owned = eval { $self->_owned_class_call($expr) };
            return $owned if $owned;
            return undef;
        }

        # A container literal is a managed reference, whatever its element type.
        return 'Array' if $expr->isa('Brocken::Katsuro::AST::Expr::List');
        return 'Hash'  if $expr->isa('Brocken::Katsuro::AST::Expr::Hash');
        return undef;
    }

    # The static type of `$lt OP $rt` given the operand type names, mirroring `lower_binop`'s choices. Shared by the
    # expression walk and the compound-assignment scan (`$x += 1`), which needs the same answer without a BinOp node.
    method _static_binop_type ( $op, $lt, $rt ) {
        return 'bool'   if $op =~ /^(?:==|!=|<|>|<=|>=|eq|ne|lt|gt|le|ge|cmp)$/;
        return 'String' if $op eq '.';
        if ( $op eq '&&' || $op eq '||' ) {

            # `lower_short_circuit_binop` yields one of the two operands, so the result's type is their unification:
            # a float if either side is a float, an i64 when both are integers, and a box otherwise.
            return undef unless defined $lt && defined $rt;
            return 'Any' if $lt eq 'Any' || $rt eq 'Any';
            my $numeric = qr/^(?:bool|Bool|i1|[iu](?:8|16|32|64|128)|int|f32|f64)$/;
            return undef unless $lt =~ $numeric && $rt        =~ $numeric;
            return 'f64' if $lt     =~ /^(?:f32|f64)$/ || $rt =~ /^(?:f32|f64)$/;
            return 'i64';
        }
        return $lt if $op eq '//';
        return undef unless defined $lt && defined $rt;
        return 'f64' if $lt eq 'f32' || $lt eq 'f64' || $rt eq 'f32' || $rt eq 'f64';
        return 'i64' if $lt =~ /^(?:bool|Bool|i1|[iu](?:8|16|32|64|128)|int)$/ && $rt =~ /^(?:bool|Bool|i1|[iu](?:8|16|32|64|128)|int)$/;
        return undef;
    }

    # Mark every variable used in a value position in `$block` as escaped. A class instance local may only be
    # reclaimed while nothing else can reach it: a receiver (`$obj->m()`, `$obj.f`) borrows the object and leaves the
    # local the sole owner, but a value use (an argument, an assignment RHS, a list/hash element, a return) can hand
    # the pointer onward, and a `ptr` store does not incref, so the local has to keep its reference -- a leak, never a
    # dangling free. The scan is deliberately an over-approximation: anything it cannot pin as a receiver counts as a
    # value use.
    method _scan_escapes($block) {
        return unless defined $block;
        my $saved_var_class = {%$var_class};
        $self->_scan_stmt_escapes($_) for $block->statements->@*;
        $var_class = $saved_var_class;
        return;
    }

    # Record the class a variable is bound to as the scan walks, so a later `$a->field = $b` can tell which class's
    # field it stores into. Lowering repeats this binding in `lower_var_decl`; here it exists only to classify the
    # store as owning, and `_scan_escapes` restores `$var_class` when it returns.
    method _scan_record_var_class( $name, $decl_type, $init ) {
        my $class;
        if ( defined $decl_type && $decl_type ne 'Any' && $self->is_class_type_name($decl_type) ) {
            $class = $self->_resolve_class_ident($decl_type);
        }
        if ( !$class && ( my $fresh = $self->_is_fresh_construction($init) ) ) {
            $class = $fresh eq '1' ? $self->_resolve_class_ident( $init->obj->name ) : $fresh;
        }
        if ( !$class ) {
            my $owned = eval { $self->_owned_class_call($init) };
            $class = $owned if $owned;
        }
        $var_class->{$name} = $class if $class && $classes->{$class};
        return;
    }

    # Whether `$target` names a non-weak dynamic/class-typed field, whose store takes an owning reference. Only such
    # a store lets the RHS local go un-escaped (see `_scan_owned_rhs`); anything we cannot pin is not owning.
    method _scan_owned_field_target($target) {
        return 0 unless defined $target && ref $target;
        my $field;
        if ( $target->isa('Brocken::Katsuro::AST::Expr::FieldAccess') ) {
            my $cls = eval { $self->_expr_class( $target->obj ) };
            if ( !defined $cls && $target->obj->isa('Brocken::Katsuro::AST::Expr::Var') && $target->obj->name eq 'self' ) {
                $cls = $current_class;
            }
            return 0 unless defined $cls && $classes->{$cls};
            ($field) = grep { $_->{name} eq $target->field } $classes->{$cls}{fields}->@*;
        }
        elsif ( $target->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            return 0 unless defined $current_class && $classes->{$current_class};
            ($field) = grep { $_->{name} eq $target->name } $classes->{$current_class}{fields}->@*;
        }
        return 0 unless $field;
        return $self->_field_is_owned_ref($field) ? 1 : 0;
    }

    # The RHS of a store into an owning field is consumed by that field: the field takes its own reference, so a local
    # on the right keeps no obligation to hold one and may still be released at scope exit. Marking it escaped would
    # strand that reference and keep a natural cycle reachable. Deeper sub-expressions are classified normally, and a
    # value handed to a call or any other sink still escapes through `_scan_value_escapes`.
    method _scan_owned_rhs($expr) {
        return unless defined $expr && ref $expr;
        return if $expr->isa('Brocken::Katsuro::AST::Expr::Var');
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Paren') ) {
            return $self->_scan_owned_rhs( $expr->expr );
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Ternary') ) {
            $self->_scan_value_escapes( $expr->cond );
            $self->_scan_owned_rhs( $expr->then );
            $self->_scan_owned_rhs( $expr->else );
            return;
        }
        return $self->_scan_value_escapes($expr);
    }

    method _scan_store_escapes( $target, $expr ) {
        $self->_scan_receiver_escapes($target);
        if ( $self->_scan_owned_field_target($target) ) {
            $self->_scan_owned_rhs($expr);
        }
        else {
            $self->_scan_value_escapes($expr);
        }
        return;
    }

    method _scan_stmt_escapes($stmt) {
        return unless defined $stmt;
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::VarDecl') ) {
            $self->_scan_value_escapes( $stmt->init );
            $self->_scan_record_var_class( $stmt->name, $stmt->type, $stmt->init );
        }
        elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::ArrayDecl') ) {
            $self->_scan_value_escapes( $stmt->size_expr );
            $self->_scan_value_escapes( $stmt->init );
        }
        elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Assign') ) {
            if ( $stmt->target->isa('Brocken::Katsuro::AST::Expr::Var') ) {
                $self->_scan_record_var_class( $stmt->target->name, undef, $stmt->expr );
            }
            $self->_scan_store_escapes( $stmt->target, $stmt->expr );
        }
        elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::ListVarDecl') ) {
            $self->_scan_value_escapes( $stmt->expr );
        }
        elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Return') ) {
            $self->_scan_value_escapes( $stmt->expr );
        }
        elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Throw') ) {
            $self->_scan_value_escapes( $stmt->expr );
        }
        elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::If') ) {
            $self->_scan_value_escapes( $stmt->cond );
            $self->_scan_escapes( $stmt->then );
            for my $pair ( $stmt->elsif->@* ) {
                $self->_scan_value_escapes( $pair->[0] );
                $self->_scan_escapes( $pair->[1] );
            }
            $self->_scan_escapes( $stmt->else ) if defined $stmt->else;
        }
        elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::While') ) {
            $self->_scan_value_escapes( $stmt->cond );
            $self->_scan_escapes( $stmt->body );
        }
        elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Block') ) {
            $self->_scan_escapes($stmt);
        }
        elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Lock') ||
            $stmt->isa('Brocken::Katsuro::AST::Stmt::Once') ||
            $stmt->isa('Brocken::Katsuro::AST::Stmt::Permit') ) {
            $self->_scan_value_escapes( $stmt->expr );
            $self->_scan_escapes( $stmt->body );
        }
        elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::TryCatch') ) {
            $self->_scan_escapes( $stmt->try_body );
            $self->_scan_escapes( $stmt->catch_body )   if defined $stmt->catch_body;
            $self->_scan_escapes( $stmt->finally_body ) if defined $stmt->finally_body;
        }
        else {
            # A bare expression statement (a call, an intrinsic, a binop): its value is discarded, but any
            # receiver-shaped sub-expression still has to be classified.
            $self->_scan_value_escapes($stmt);
        }
    }

    # The expression's value is consumed as a value (argument, RHS, element, return).
    method _scan_value_escapes($expr) {
        return unless defined $expr && ref $expr;
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            $class_escaped->{ $expr->name } = 1;
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::Paren') ) {
            $self->_scan_value_escapes( $expr->expr );
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::UnOp') ) {
            $self->_scan_value_escapes( $expr->expr );
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::BinOp') ) {
            $self->_scan_value_escapes( $expr->lhs );
            $self->_scan_value_escapes( $expr->rhs );
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::Ternary') ) {
            $self->_scan_value_escapes( $expr->cond );
            $self->_scan_value_escapes( $expr->then );
            $self->_scan_value_escapes( $expr->else );
        }

        # A field read borrows its object; the object pointer itself is not handed onward.
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::FieldAccess') ) {
            $self->_scan_receiver_escapes( $expr->obj );
        }

        # An array/hash index borrows the container and consumes the index.
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::ArrayIndex') ) {
            $self->_scan_receiver_escapes( $expr->array );
            $self->_scan_value_escapes( $expr->index );
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::ArraySlice') ) {
            $self->_scan_receiver_escapes( $expr->array );
            $self->_scan_value_escapes($_) for $expr->indices->@*;
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::HashIndex') ) {
            $self->_scan_receiver_escapes( $expr->hash );
            $self->_scan_value_escapes( $expr->key );
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::Exists') ) {
            $self->_scan_value_escapes( $expr->expr );
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::Defined') ) {
            $self->_scan_value_escapes( $expr->expr );
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::Delete') ) {
            $self->_scan_value_escapes( $expr->expr );
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::ArrayOp') ) {
            $self->_scan_receiver_escapes( $expr->array );
            $self->_scan_value_escapes($_) for $expr->args->@*;
        }

        # A method call borrows its receiver and consumes its arguments.
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::MethodCall') ) {
            $self->_scan_receiver_escapes( $expr->obj );
            $self->_scan_value_escapes($_) for $expr->args->@*;
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::Call') ) {
            $self->_scan_value_escapes($_) for $expr->args->@*;
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') ) {

            # The weak-reference builtins act on a variable's ownership in place: they neither share the pointer nor
            # return it. Classifying the argument as an escaping value would keep a fresh instance out of the owned
            # set, so `weaken` could not release the reference it is meant to drop.
            return if $expr->name =~ /^builtin::(?:weaken|unweaken|is_weak)$/;

            # `fiber_call`/`fiber_await` only borrow the handle; the caller keeps ownership and remains responsible for
            # releasing the managed record. The payload of `fiber_call` is still consumed as a value.
            if ( $expr->name eq 'fiber_call' || $expr->name eq 'fiber_await' ) {
                my @args = $expr->args->@*;
                shift @args;
                $self->_scan_value_escapes($_) for @args;
                return;
            }
            $self->_scan_value_escapes($_) for $expr->args->@*;
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::List') ) {
            $self->_scan_value_escapes($_) for $expr->elements->@*;
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::Assign') ) {
            $self->_scan_receiver_escapes( $expr->target );
            $self->_scan_value_escapes( $expr->expr );
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::Hash') ) {
            for my $pair ( $expr->pairs->@* ) {
                $self->_scan_value_escapes( $pair->{key} );
                $self->_scan_value_escapes( $pair->{value} );
            }
        }
        elsif ( $expr->isa('Brocken::Katsuro::AST::Expr::ListOp') ) {
            $self->_scan_value_escapes( $expr->list );
            $self->_scan_value_escapes( $expr->block );
        }
    }

    # The expression is used as an object receiver: a bare variable is borrowed, anything more involved is treated as
    # a value use of its sub-expressions.
    method _scan_receiver_escapes($expr) {
        return unless defined $expr && ref $expr;
        return if $expr->isa('Brocken::Katsuro::AST::Expr::Var');
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Paren') ) {
            return $self->_scan_receiver_escapes( $expr->expr );
        }
        $self->_scan_value_escapes($expr);
    }

    # === Anonymous subs & closures ======================================================
    # An anonymous sub is hoisted to a synthesized top-level function and the names it closes over are turned
    # into heap cells, so the captured storage outlives the scope that declared it and is shared by every closure
    # made there. The analysis is a pre-pass: the hidden function must be registered alongside the others, and a
    # captured variable has to be allocated as a cell from the moment it is declared, which is long before the
    # closure expression itself is lowered.
    # Child AST nodes of a node, for the closure walk. Only fields that can hold statements or expressions are
    # listed; names, types and operators are plain scalars, not nodes.
    method _closure_children($node) {
        my @kids;
        if    ( $node->isa('Brocken::Katsuro::AST::Stmt::VarDecl') ) { push @kids, $node->init if defined $node->init }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::ArrayDecl') ) {
            push @kids, $node->size_expr if defined $node->size_expr;
            push @kids, $node->init      if defined $node->init;
        }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::Assign') ) { push @kids, $node->target, $node->expr }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::Block') )  { push @kids, $node->statements->@* }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::If') ) {
            push @kids, $node->cond, $node->then;
            for my $pair ( $node->elsif->@* ) { push @kids, $pair->[0], $pair->[1] }
            push @kids, $node->else if defined $node->else;
        }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::While') )  { push @kids, $node->cond, $node->body }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::For') )    { push @kids, $node->expr if defined $node->expr; push @kids, $node->body }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::Return') ) { push @kids, $node->expr if defined $node->expr }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::Throw') )  { push @kids, $node->expr }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::Exit') )   { push @kids, $node->code if defined $node->code }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::Warn') )   { push @kids, $node->args->@* }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::Die') )    { push @kids, $node->args->@* }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::TryCatch') ) {
            push @kids, $node->try_body;
            push @kids, $node->catch_body   if defined $node->catch_body;
            push @kids, $node->finally_body if defined $node->finally_body;
        }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::Lock') ||
            $node->isa('Brocken::Katsuro::AST::Stmt::Once') ||
            $node->isa('Brocken::Katsuro::AST::Stmt::Permit') ) {
            push @kids, $node->expr, $node->body;
        }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::ListVarDecl') ) { push @kids, $node->expr }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::PackageDecl') ) { push @kids, $node->body if defined $node->body }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::ClassDecl') ) {
            push @kids, $node->fields->@*, $node->methods->@*, $node->adjusts->@*, $node->destroys->@*;
        }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::SubDecl') ) { push @kids, $node->body }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::FieldDecl') ) {
            push @kids, $node->default   if defined $node->default;
            push @kids, $node->size_expr if defined $node->size_expr;
        }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::MethodDecl') )    { push @kids, $node->body }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::Adjust') )        { push @kids, $node->body }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::BinOp') )         { push @kids, $node->lhs,    $node->rhs }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Match') )         { push @kids, $node->expr,   $node->regex }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Substitution') )  { push @kids, $node->target, $node->regex }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::CompiledRegex') ) { push @kids, $node->regex }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Regex') )         { }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::LoweredValue') )  { }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::UnOp') )          { push @kids, $node->expr }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::IncDec') )        { push @kids, $node->operand }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Paren') )         { push @kids, $node->expr }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Ref') )           { push @kids, $node->operand }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Call') ) {
            push @kids, $node->handle_expr if defined $node->handle_expr;
            push @kids, $node->args->@*;
        }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') ) { push @kids, $node->args->@* }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::FieldAccess') )   { push @kids, $node->obj }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::ArrayIndex') )    { push @kids, $node->array, $node->index }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::ArraySlice') )    { push @kids, $node->array, $node->indices->@* }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::HashIndex') )     { push @kids, $node->hash,  $node->key }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::HashSlice') )     { push @kids, $node->hash,  $node->keys->@* }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Exists') )        { push @kids, $node->expr }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Defined') )       { push @kids, $node->expr }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Delete') )        { push @kids, $node->expr }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::HashKeys') )      { push @kids, $node->expr }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Each') )          { push @kids, $node->expr }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::UndefOp') )       { push @kids, $node->expr }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::ArrayOp') )       { push @kids, $node->array, $node->args->@* }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::MethodCall') )    { push @kids, $node->obj,   $node->args->@* }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Ternary') )       { push @kids, $node->cond,  $node->then, $node->else }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::List') )          { push @kids, $node->elements->@* }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Hash') ) {
            for my $p ( $node->pairs->@* ) { push @kids, $p->{key}, $p->{value} }
        }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::Range') )        { push @kids, $node->from, $node->to }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::AnonSub') )      { push @kids, $node->body }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::ListOp') )       { push @kids, $node->block,  $node->list }
        elsif ( $node->isa('Brocken::Katsuro::AST::Expr::IndirectCall') ) { push @kids, $node->callee, $node->args->@* }
        return grep {defined} @kids;
    }

    # `sub Mutex($type)` with `Mutex[i64]` is an ordinary Perl signature: the brackets pass one anonymous arrayref.
    # A Brocken postderef needs to know the pointer's shape, so infer a reference annotation for an unannotated `$`
    # parameter from either of two Perl-ish signals: the body dereferences it, or every call site passes an anonymous
    # list reference. The inference is deliberately conservative -- explicit annotations, named reference annotations,
    # and declared types win -- so an ordinary scalar parameter is not silently turned into a pointer.
    method _anonymous_list_ref_shape($expr) {
        return undef unless $expr->isa('Brocken::Katsuro::AST::Expr::Ref');
        my $operand = $expr->operand;
        return undef unless $operand->isa('Brocken::Katsuro::AST::Expr::List');
        return { sigil => '@', elem_type => 'Any', count => undef, is_heap => 1, anonymous => 1 };
    }

    # A body that dereferences `$x` is the clearest statement that `$x` is a reference. Anonymous subs are skipped
    # here because hoisting gives each of them its own declaration (and therefore its own pass); a captured `$x`
    # is inferred on the hoisted function's synthesized parameter instead. These are methods rather than recursive
    # lexical closures: a self-referencing closure would leak the lowerer (and every IR function it owns).
    method _scan_bracket_body_refs( $node, $fq, $body_ref ) {
        return unless defined $node && ref $node;
        return if $node->isa('Brocken::Katsuro::AST::Expr::AnonSub');
        if ( $node->isa('Brocken::Katsuro::AST::Expr::PostDeref') ) {
            my $operand = $node->operand;
            if ( $operand->isa('Brocken::Katsuro::AST::Expr::Var') && $operand->sigil eq '$' ) {
                my $form = $node->form // '';
                my $ref
                    = $form =~ /^@/ ? { sigil => '@', elem_type => 'Any' } :
                    $form =~ /^%/   ? { sigil => '%' } :
                    $form eq '$*'   ? { sigil => '$', type => 'Any' } :
                    undef;
                $body_ref->{$fq}{ $operand->name } //= $ref if $ref;
            }
        }
        $self->_scan_bracket_body_refs( $_, $fq, $body_ref ) for $self->_closure_children($node);
        return;
    }

    method _walk_bracket_call_args( $node, $declared, $slots ) {
        return unless defined $node && ref $node;
        if ( $node->isa('Brocken::Katsuro::AST::Expr::Call') ) {
            my $fq = $self->_qualify( $node->func_name, $node->package );
            if ( $declared->{$fq} ) {
                for my $di ( 0 .. $#{ $node->args } ) {
                    my $shape = $self->_anonymous_list_ref_shape( $node->args->[$di] );
                    my $slot  = ( $slots->{$fq}{$di} //= { all_list_ref => 1 } );
                    $slot->{all_list_ref} = 0 unless $shape;
                    $slot->{shape} //= $shape if $shape;
                }
            }
        }
        $self->_walk_bracket_call_args( $_, $declared, $slots ) for $self->_closure_children($node);
        return;
    }

    method _infer_bracket_call_ref_params($decls) {
        my %declared;
        for my $stmt (@$decls) {
            next unless $stmt->isa('Brocken::Katsuro::AST::Stmt::SubDecl');
            next if $stmt->prototype;
            $declared{ $self->_qualify( $stmt->name, $stmt->package ) } = $stmt;
        }
        my %body_ref;
        for my $stmt (@$decls) {
            next unless $stmt->isa('Brocken::Katsuro::AST::Stmt::SubDecl');
            next if $stmt->prototype;
            my $fq = $self->_qualify( $stmt->name, $stmt->package );
            $self->_scan_bracket_body_refs( $stmt->body, $fq, \%body_ref );
        }
        my %slots;
        $self->_walk_bracket_call_args( $_, \%declared, \%slots ) for @$decls;
        for my $fq ( keys %slots ) {
            my $decl = $declared{$fq} // next;
            for my $di ( keys %{ $slots{$fq} } ) {
                my $slot = $slots{$fq}{$di};
                next unless $slot->{all_list_ref} && $slot->{shape};
                my $param = $decl->params->[$di] // next;
                next unless $param->{sigil} eq '$' && !$param->{ref};
                next unless ( $param->{type} // 'Any' ) eq 'Any';
                $param->{ref} = { sigil => '@', elem_type => 'Any' };
            }
        }
        for my $fq ( keys %body_ref ) {
            my $decl = $declared{$fq} // next;
            for my $param ( $decl->params->@* ) {
                next unless $param->{sigil} eq '$' && !$param->{ref};
                next unless ( $param->{type} // 'Any' ) eq 'Any';
                my $ref = $body_ref{$fq}{ $param->{name} } // next;
                $param->{ref} = $ref;
            }
        }
        return;
    }

    # Scalar names a body declares (`my $x`, a `for my $i` target, a list-decl target, a `catch $e`), mapped to the
    # Brocken type they were declared with. A nested anonymous sub's own declarations are its own and are not
    # descended into -- the `$symbols` table is function-scoped, so everything declared anywhere else in *this*
    # body belongs to this function.
    method _closure_locals( $node, $set ) {
        return unless defined $node && ref $node;
        return if $node->isa('Brocken::Katsuro::AST::Expr::AnonSub');
        if ( $node->isa('Brocken::Katsuro::AST::Stmt::VarDecl') && $node->sigil eq '$' ) {

            # An `our` name is a package slot, not a lexical the enclosing function owns. Leaving it out of the
            # available set keeps a closure from capturing it through an environment cell; the hidden function binds
            # the same state-table cell through the global fallback instead.
            my $storage = $node->storage // 'my';
            $set->{ $node->name } = $node->type // 'Any' unless $storage eq 'our' || $storage eq 'local';
        }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::ListVarDecl') ) {
            for my $t ( $node->targets->@* ) {
                $set->{ $t->{name} } = $t->{type} // 'Any' if ( $t->{sigil} // '$' ) eq '$';
            }
        }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::For') ) {
            for my $t ( $node->targets->@* ) {
                $set->{ $t->{name} } = $t->{type} // 'Any' if ( $t->{sigil} // '$' ) eq '$';
            }
        }
        elsif ( $node->isa('Brocken::Katsuro::AST::Stmt::TryCatch') ) {
            $set->{ $node->catch_var } = 'Any' if defined $node->catch_var;
        }
        $self->_closure_locals( $_, $set ) for $self->_closure_children($node);
        return;
    }

    # Scalar names a body reads or writes, plus the free variables of every nested anonymous sub (which the enclosing
    # scope must supply one way or another). This is the raw reference set; the caller subtracts the locals to get
    # what the body actually needs from outside.
    method _closure_refs( $node, $set ) {
        return unless defined $node && ref $node;
        if ( $node->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            $set->{ $node->name } = 1 if $node->sigil eq '$';
            return;
        }
        if ( $node->isa('Brocken::Katsuro::AST::Expr::AnonSub') ) {
            my $free = $self->_closure_free($node);
            $set->{$_} = 1 for keys %$free;
            return;
        }
        $self->_closure_refs( $_, $set ) for $self->_closure_children($node);
        return;
    }

    # The names an anonymous sub needs from an enclosing scope: everything it references (its own body plus the free
    # variables its nested subs need) minus what it declares itself.
    method _closure_free($anon) {
        my %locals;
        $locals{ $_->{name} } = $_->{type} // 'Any' for grep { $_->{sigil} eq '$' } $anon->params->@*;
        $self->_closure_locals( $anon->body, \%locals );
        my %refs;
        $self->_closure_refs( $anon->body, \%refs );
        delete @refs{ keys %locals };
        return \%refs;
    }

    # The anonymous subs directly reachable in a body, in source order. A nested anonymous sub is not descended
    # into: the hoisting pass handles it when it recurses into its parent's synthesized function.
    method _closure_collect_anons( $node, $list ) {
        return unless defined $node && ref $node;
        if ( $node->isa('Brocken::Katsuro::AST::Expr::AnonSub') ) { push @$list, $node; return; }
        $self->_closure_collect_anons( $_, $list ) for $self->_closure_children($node);
        return;
    }

    # An inline `sub { ... }` passed directly to `isolate_create`/`thread_create` is a static worker body, not a
    # closure value. Record its explicit capture arguments before the hoist pass so the body can be synthesized as a
    # normal function with those names as parameters instead of environment cells. Fibers are deliberately absent:
    # their capture restriction stays exactly as it was.
    method _mark_worker_bodies($decls) {
        for my $stmt (@$decls) {
            $self->_mark_worker_bodies_in($stmt);
        }
        return;
    }

    method _mark_worker_bodies_in($node) {
        return unless defined $node && ref $node;
        if ( $node->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') ) {
            my $kind = $node->name eq 'isolate_create' ? 'isolate' : $node->name eq 'thread_create' ? 'thread' : undef;
            if ($kind) {
                my $args = $node->args;
                if ( @$args && $args->[0]->isa('Brocken::Katsuro::AST::Expr::AnonSub') ) {
                    my $anon = $args->[0];
                    Carp::croak( "Inline $kind worker bodies do not take parameters at " . $self->_loc($anon) ) if $anon->params->@*;
                    $worker_bodies->{ refaddr($anon) } = { kind => $kind, args => [ @$args[ 1 .. $#$args ] ] };
                }
            }
        }
        $self->_mark_worker_bodies_in($_) for $self->_closure_children($node);
        return;
    }

    # Hoist every anonymous sub in `$body` to a synthesized top-level function and record which of `$func_name`'s
    # names must live in a cell. `$available` is the name -> Brocken type map the enclosing function can supply;
    # a free variable that appears there is captured, anything else is a reference to a global and is left alone.
    method _hoist_closures( $body, $func_name, $available, $new_decls, $class = undef ) {
        my @anons;
        $self->_closure_collect_anons( $body, \@anons );
        for my $anon (@anons) {
            if ( grep { defined $_->{default} } $anon->params->@* ) {
                Carp::croak( "Default parameter values on an anonymous sub are not supported at " . $self->_loc($anon) );
            }
            my $free           = $self->_closure_free($anon);
            my $worker         = $worker_bodies->{ refaddr($anon) };
            my %free_available = map { $_ => $available->{$_} } grep { exists $available->{$_} } keys %$free;
            my @captures;
            if ($worker) {
                my %seen;
                for my $arg ( $worker->{args}->@* ) {
                    my $is_scalar_var = $arg->isa('Brocken::Katsuro::AST::Expr::Var') && $arg->sigil eq '$';
                    Carp::croak( "Inline $worker->{kind} worker captures must name a lexical scalar at " . $self->_loc($arg) ) unless $is_scalar_var;
                    my $name = $arg->name;
                    Carp::croak( "Inline $worker->{kind} worker capture '\$$name' is not used by the body at " . $self->_loc($arg) )
                        unless exists $free_available{$name};
                    Carp::croak( "Inline $worker->{kind} worker capture '\$$name' is passed more than once at " . $self->_loc($arg) )
                        if $seen{$name}++;
                    push @captures, { name => $name, sigil => '$', type => $free_available{$name} };
                }
                for my $name ( sort keys %free_available ) {
                    Carp::croak( "Inline $worker->{kind} worker capture '\$$name' must be passed explicitly as a " .
                            "typed argument at " .
                            $self->_loc($anon) )
                        unless $seen{$name};
                }
            }
            else {
                push @captures, { name => $_, sigil => '$', type => $available->{$_} } for sort keys %free_available;
            }
            my $hidden = $worker ? '__inline_' . $worker->{kind} . '_' . $anon_counter++ : '__closure_' . $anon_counter++;
            $anon->set_closure( $hidden, $worker ? [] : \@captures );
            if ( !$worker ) {
                $closure_cells->{$func_name}{ $_->{name} } = 1 for @captures;
            }

            # Inside the hidden function the same names are visible: its own locals, its parameters, and the names it
            # binds from its environment (so a nested closure can close over a transitive capture). An ordinary
            # anonymous sub is called through a value whose static signature the caller does not know, so its own
            # parameters are uniform boxed `Any`. An inline worker is called directly by its synthesized wrapper,
            # so its explicit captures keep their declared types and it returns the worker's raw `i64` word.
            my @hidden_params = $worker ? map { { name => $_->{name}, sigil => '$', type => $_->{type}, default => undef } }
                @captures : map { $_->{sigil} eq '$' ? { %$_, type => 'Any' } : $_ } $anon->params->@*;
            my %inner;
            $self->_closure_locals( $anon->body, \%inner );
            $inner{ $_->{name} } = $_->{type} // 'Any' for grep { $_->{sigil} eq '$' } @hidden_params;
            if ( !$worker ) {
                $inner{ $_->{name} } = $_->{type} for @captures;
            }
            push @$new_decls,
                Brocken::Katsuro::AST::Stmt::SubDecl->new(
                file        => $anon->file,
                line        => $anon->line,
                col         => $anon->col,
                package     => undef,
                name        => $hidden,
                params      => \@hidden_params,
                return_type => $worker ? 'i64' : 'Any',
                body        => $anon->body,
                closure_env => $worker ? 0  : 1,
                captures    => $worker ? [] : \@captures,
                class       => $class
                );
            $self->_hoist_closures( $anon->body, $hidden, \%inner, $new_decls, $class );
        }
        return;
    }

    # Walk every function and method body, hoisting anonymous subs and recording the cells each function must mint.
    method hoist_all_closures($decls) {
        my @new_decls;
        for my $stmt ( $decls->@* ) {
            if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::SubDecl') ) {
                next if $stmt->prototype;
                my $name  = $self->_qualify( $stmt->name, $stmt->package );
                my %avail = map { $_->{name} => ( $_->{type} // 'Any' ) } grep { $_->{sigil} eq '$' } $stmt->params->@*;
                $self->_closure_locals( $stmt->body, \%avail );
                $self->_hoist_closures( $stmt->body, $name, \%avail, \@new_decls );
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::ClassDecl') ) {
                my $class = $self->_qualify( $stmt->name, $stmt->package );
                for my $m ( $stmt->methods->@* ) {
                    my $full  = $class . '::' . $m->name;
                    my %avail = ( self => 'ptr' );
                    $avail{ $_->{name} } = $_->{type} // 'Any' for grep { $_->{sigil} eq '$' } $m->params->@*;
                    $self->_closure_locals( $m->body, \%avail );
                    $self->_hoist_closures( $m->body, $full, \%avail, \@new_decls, $class );
                }
            }
        }
        return @new_decls;
    }

    # Collect every persistent declaration in the program and index each one by the stable slot the parser stamped on
    # it. `state` owns one slot per source declaration; `our` declarations that name the same package global share one
    # slot, so repeating `our $x` in several functions never resets the value. This runs before closure hoisting
    # duplicates anonymous-sub bodies, so one source declaration keeps exactly one slot. The declaration site
    # allocates and zeroes the table lazily.
    method _collect_state_decls( $roots, $explicit_match_state = 0 ) {
        $state_decls      = {};
        $state_slot_count = 0;
        $global_slots     = {};
        $uses_io_handles  = 0;
        $io_handle_slots  = {};
        $uses_match_state = $explicit_match_state ? 1 : $self->_ast_uses_match_state($roots);
        $match_state_slot = undef;
        my @queue = @$roots;

        while (@queue) {
            my $node = shift @queue;
            next unless defined $node && ref $node;
            if ( $node->isa('Brocken::Katsuro::AST::Expr::Call') && $node->handle ) {
                $uses_io_handles = 1;
            }
            if ( $node->isa('Brocken::Katsuro::AST::Stmt::VarDecl') ) {
                my $storage = $node->storage // 'my';
                if ( $storage eq 'state' || $storage eq 'our' ) {
                    my $slot = $node->state_slot;
                    Carp::croak( "A $storage declaration has no slot at " . $self->_loc($node) ) unless defined $slot;
                    my $key = $storage eq 'our' ? $self->_qualify( $node->name, $node->package ) : undef;
                    if ( defined $key && exists $global_slots->{$key} ) {
                        $node->set_state_slot( $global_slots->{$key} );
                    }
                    else {
                        if ( $state_decls->{$slot} ) {
                            Carp::croak( "Two persistent declarations share slot $slot at " . $self->_loc($node) );
                        }
                        $state_decls->{$slot} = { ast => $node, type => $node->type // 'Any', global_key => $key };
                        $global_slots->{$key} = $slot     if defined $key;
                        $state_slot_count     = $slot + 1 if $slot + 1 > $state_slot_count;
                    }
                }
            }
            push @queue, $self->_closure_children($node);
        }

        # Standard-handle singletons live in the same per-isolate state table as `state`/`our`. Appending their slots
        # after the source declarations keeps every parser-stamped slot number stable. The table is only created when a
        # program actually selects a handle, so ordinary programs keep their existing IR shape.
        if ($uses_io_handles) {
            for my $handle (qw[STDIN STDOUT STDERR]) {
                my $slot = $state_slot_count++;
                $state_decls->{$slot}       = { type => 'ptr', hidden => 1, handle => $handle };
                $io_handle_slots->{$handle} = $slot;
            }
        }

        # Match variables are isolate state, not lexical state: one hidden pointer cell holds the match record the
        # runtime allocates lazily. Keeping it after the handle slots leaves every parser-stamped source slot stable.
        if ($uses_match_state) {
            $match_state_slot = $state_slot_count++;
            $state_decls->{$match_state_slot} = { type => 'ptr', hidden => 1, match => 1 };
        }
        return;
    }

    # The folded bare names of `$1`..`$9`, `$&`, `` $` ``, `$'`, and `$+`. All six read the same committed match record.
    method _is_match_special_name($name) {
        return 1 if $name =~ /^[1-9]$/;
        return 1 if $name eq '&' || $name eq q{'} || $name eq '`' || $name eq '+';
        return 0;
    }

    # Whether any node in a program needs the hidden match record. The parser stamps this while parsing, but manually
    # assembled ASTs (and runtime snapshots) do not, so the pre-pass checks the nodes themselves as well.
    method _ast_uses_match_state($roots) {
        my @queue = @$roots;
        my %seen;
        while (@queue) {
            my $node = shift @queue;
            next unless ref $node && blessed($node);
            next if $seen{ refaddr($node) }++;

            # Any runtime matcher call needs a real heap base and state cell: `regex_match` takes both as pointer slots,
            # and a null heap base is not a valid helper argument even when no capture is read. Only capture and match
            # variable programs need the record's committed half, but reserving the cell for every matcher is what keeps
            # the helper's pointer conventions uniform.
            return 1 if $node->isa('Brocken::Katsuro::AST::Expr::Regex') && ( ( $node->capture_count // 0 ) > 0 || $node->needs_matcher );

            # A compiled descriptor is matched through the runtime helper, which always owns the hidden record so its
            # captures and match variables are available at the later `=~` site. A scalar RHS is the same case when the
            # scalar holds a descriptor, so reserve the cell there too (and reject non-pointer values at lowering).
            return 1 if $node->isa('Brocken::Katsuro::AST::Expr::Match') && !$node->regex->isa('Brocken::Katsuro::AST::Expr::Regex');
            return 1 if $node->isa('Brocken::Katsuro::AST::Expr::CompiledRegex');

            # A substitution needs the committed byte range even when its pattern is a plain literal, so it always
            # reserves the hidden match record.
            return 1 if $node->isa('Brocken::Katsuro::AST::Expr::Substitution');
            return 1 if $node->isa('Brocken::Katsuro::AST::Expr::Var') && $node->sigil eq '$' && $self->_is_match_special_name( $node->name );
            push @queue, $self->_closure_children($node);
        }
        return 0;
    }

    # Find explicit Pod6 runtime-table uses before lowering any declaration. This keeps the old literal-only diagnostics
    # for `pod_data($dynamic)` unless the program also asked for the table via `$=pod`, `pod_blocks`, `pod_for`,
    # `pod_block_field`, or `pod_block_text`.
    method _pod_uses_runtime_table( $node, $seen = {} ) {
        return 0 unless ref $node;
        if ( ref($node) eq 'ARRAY' ) {
            for my $child (@$node) {
                return 1 if $self->_pod_uses_runtime_table( $child, $seen );
            }
            return 0;
        }
        if ( ref($node) eq 'HASH' ) {
            for my $child ( values %$node ) {
                return 1 if $self->_pod_uses_runtime_table( $child, $seen );
            }
            return 0;
        }
        return 0 unless blessed($node);
        my $addr = refaddr($node);
        return 0 if $seen->{$addr}++;
        return 1 if $node->isa('Brocken::Katsuro::AST::Expr::PodTable');
        if ( $node->isa('Brocken::Katsuro::AST::Expr::Call') ) {
            my $name = $node->func_name // '';
            return 1 if $name =~ /\A(?:pod_blocks|pod_for|pod_block_field|pod_block_text)\z/;
        }
        for my $accessor (
            qw[
            statements body then elsif else expr args lhs rhs target init cond code obj hash array key index indices
            keys elements pairs list block params fields methods adjusts destroys adjoins captures default size_expr
            postfix from to try_body catch_body finally_body callee operand subscripts
            ]
        ) {
            next unless $node->can($accessor);
            my $child = eval { $node->$accessor() };
            next     if $@;
            return 1 if $self->_pod_uses_runtime_table( $child, $seen );
        }
        return 0;
    }

    # Main entry point
    method lower_program($ast) {

        # Reset per Program: the runtime snapshot is lowered with its own AST first, and only the user AST can carry a
        # Pod6 document. Without this reset a stale document could leak into a later compile on a reused lowerer.
        $pod_document        = $ast->pod;
        $pod_table_requested = $pod_document && $self->_pod_uses_runtime_table($ast) ? 1 : 0;
        $pod_table_value     = undef;
        $features            = $ast->features // {};
        $source_types        = {};
        $worker_bodies       = {};
        my @decls;
        my @top_stmts;
        my @role_decls;
        $self->collect_decls( $ast->statements, \@decls, \@top_stmts, \@role_decls );

        # User modules own a hidden GC class whose destructor releases the process-owned stack/FCB block allocated by
        # native `fiber_create`. It is synthesized before class registration so it gets the normal layout, dense id,
        # reclaim thunk, and GC destroy dispatch. The core snapshot is lowered separately and must not carry it.
        if ($add_fiber_record_class) {
            push @decls, $self->_build_fiber_record_class;
        }

        # Roles are compile-time fragments. Register and flatten them before any other pass reads a class body, so
        # role fields participate in layout and constructor generation and role methods take part in closure hoisting
        # and return-type inference exactly like methods written directly in the class.
        $self->register_roles( \@role_decls );
        $self->flatten_roles($_) for grep { $_->isa('Brocken::Katsuro::AST::Stmt::ClassDecl') } @decls;

        # `state` slots are program-wide, so every declaration must be known before any body (including the synthesized
        # entry) is lowered. Walking the original AST -- before closure hoisting duplicates anonymous-sub bodies -- keeps
        # one slot per source declaration.
        $self->_collect_state_decls( [ @decls, @top_stmts ], $ast->uses_match_state );
        if ( @top_stmts || $state_slot_count ) {
            my $main_body = Brocken::Katsuro::AST::Stmt::Block->new( statements => \@top_stmts );
            my $main_sub
                = Brocken::Katsuro::AST::Stmt::SubDecl->new( name => '_BROCKEN_ENTRY', return_type => 'i64', params => [], body => $main_body );
            unshift @decls, $main_sub;
        }

        # Inline isolate/thread worker bodies are static handoff sites, not closure values. Mark them before the
        # generic hoist so their explicit captures become typed parameters instead of private-heap environment cells.
        $self->_mark_worker_bodies( \@decls );

        # Pass 0.4: Hoist every anonymous sub to a synthesized top-level function and record, per function, which of
        # its locals and parameters must live in a heap cell so a closure outlives the scope that declared it. Runs
        # before registration so the hidden functions are registered alongside the named ones; the entry body is
        # included, since a top-level `my $f = sub { ... }` closes over the entry's own locals.
        push @decls, $self->hoist_all_closures( \@decls );

        # Pass 0.5: infer reference-parameter shapes from Perl-style bracketed calls (`Mutex[i64]`). This must see the
        # hoisted functions too, and must run before registration so an inferred reference shape changes both the
        # callee's IR parameter type and the call-site shape check.
        $self->_infer_bracket_call_ref_params( \@decls );

        # Pass 0: collect every class name before any declaration is registered, so a class-typed field or parameter
        # may name a class declared later in the file. `type_from_name` consults this set to treat the name as `ptr`.
        $known_class_names->{ $self->_qualify( $_->name, $_->package ) } = 1 for grep { $_->isa('Brocken::Katsuro::AST::Stmt::ClassDecl') } @decls;

        # A prototype and the definition it stands for share one name, and only one function may own it. Minting an
        # IR function for each produced two entries under the same name: the later registration replaced the symbol,
        # so a `sub f();` written after its definition captured that body and left the definition empty, and a Wasm
        # link then exported the name twice and rejected the module. A prototype whose name has a definition anywhere
        # in the program is therefore left out; a lone prototype still registers and becomes a declare.
        my %has_definition;
        for my $stmt (@decls) {
            next unless $stmt->isa('Brocken::Katsuro::AST::Stmt::SubDecl');
            next if $stmt->prototype;
            $has_definition{ $self->_qualify( $stmt->name, $stmt->package ) } = 1;
        }

        # Pass 1: Register all declarations
        for my $stmt (@decls) {
            if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::ClassDecl') ) {
                $self->register_class($stmt);
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::SubDecl') ) {
                if ( my $affix = $self->attr_rec( $stmt->attrs, 'affix' ) ) {
                    $self->register_foreign_function( $stmt, $affix );
                    next;
                }
                next if $stmt->prototype && $has_definition{ $self->_qualify( $stmt->name, $stmt->package ) };
                $self->register_function($stmt);
            }
        }

        # Pass 1.4: Re-infer the return type of every unannotated sub now that all callees are registered. Pass 1
        # registers in source order, so a body whose final expression calls a function declared later saw an
        # unresolvable callee and treated the call as value-producing; with the whole function table in hand the call's
        # real `void` (or value) type decides whether the body has an implicit return at all. The pass iterates to a
        # fixpoint so a chain of void wrappers settles: a body that only calls another void wrapper is itself void. The
        # inferred type only ever moves toward `void`, so the declaration count bounds the rounds.
        {
            my %settled;
            my $changed = 1;
            my $rounds  = 0;
            my $limit   = 1 + scalar @decls;
            while ( $changed && $rounds++ < $limit ) {
                $changed = 0;
                for my $stmt (@decls) {
                    next unless $stmt->isa('Brocken::Katsuro::AST::Stmt::SubDecl');
                    next if $stmt->prototype;
                    next if defined $stmt->return_type;    # an annotation is authoritative; nothing to infer
                    my $name = $self->_qualify( $stmt->name, $stmt->package );
                    my ( $ret_class, $ir_name ) = $self->_resolved_inferred_return($stmt);
                    next if defined $settled{$name} && $settled{$name} eq $ir_name;
                    $settled{$name}                 = $ir_name;
                    $changed                        = 1;
                    $function_return_class->{$name} = $ret_class;
                    $functions->{$name}->set_return_type( $self->type_from_name($ir_name) );
                }
            }
        }

        # Pass 1.5: Resolve `:isa` and lay out each class's field block over its ancestor chain. Both wait until
        # every class is registered so a parent may be declared after its child.
        $self->resolve_inheritance;
        $self->validate_role_field_layout;
        $self->_layout_class($_) for keys %$classes;

        # Pass 1.55: A dense class id per class, assigned by sorted name so it does not depend on declaration
        # order. The id travels in the object header's auxiliary bits and is what the runtime's cycle collector
        # hands to the generated class scan/restore dispatch (see `generate_gc_dispatch`). Id 0 is reserved for
        # "not a class instance" -- the value a boxed `ptr` carries -- so the shared tag byte never collides.
        {
            my @names = grep { $_ ne '__BrockenFiberRecord' } sort keys %$classes;
            push @names, '__BrockenFiberRecord' if exists $classes->{'__BrockenFiberRecord'};
            my $id = 1;
            for my $name (@names) {
                $classes->{$name}{id} = $id++;
            }
        }

        # Pass 1.6: Classify every dynamic-returning function's return ownership before any body is lowered, so a call
        # site knows whether the callee hands back an owned reference (+1) or a borrowed one (+0). Bodies are still AST,
        # so this reads them directly; it must run before Pass 2/3 so forward and cross-class calls see the answer. The
        # same pass classifies class-returning functions, whose returned instance may be an owned fresh construction or
        # a borrow of `$self`, a parameter, or a field (see `_classify_class_return_ownership`).
        for my $stmt (@decls) {
            if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::SubDecl') && !$stmt->prototype ) {
                my $name = $self->_qualify( $stmt->name, $stmt->package );
                my $ret  = $stmt->return_type // $self->_infer_return_type($stmt);
                $self->_classify_return_ownership( $name, $ret, $stmt->params, $stmt->body );
                $self->_classify_class_return_ownership( $name, $function_return_class->{$name}, $stmt->params, $stmt->body );
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::ClassDecl') ) {
                my $class  = $self->_qualify( $stmt->name, $stmt->package );
                my $cd     = $classes->{$class};
                my %fields = map { $_->{name} => 1 } ( $cd && $cd->{fields} ? $cd->{fields}->@* : () );
                for my $m ( $stmt->methods->@* ) {
                    my $ret  = $m->return_type // $self->_infer_return_type($m);
                    my $full = $class . '::' . $m->name;
                    $self->_classify_return_ownership( $full, $ret, $m->params, $m->body, \%fields );

                    # Method return classes are resolved as written against the global class map, matching
                    # `register_function_raw` (which registers them later, in Pass 2). A tuple annotation is an array
                    # reference, not a class name.
                    my $ret_class = !ref($ret) && $classes->{$ret} ? $ret : undef;
                    $self->_classify_class_return_ownership( $full, $ret_class, $m->params, $m->body );
                }
            }
        }

        # Pass 2: Generate class runtimes ancestors-first so an inherited method is registered before a descendant's
        # body tries to call it (static dispatch resolves against $functions).
        my @class_decls = grep { $_->isa('Brocken::Katsuro::AST::Stmt::ClassDecl') } @decls;
        @class_decls = sort {
            $self->_class_depth( $self->_qualify( $a->name, $a->package ) ) <=> $self->_class_depth( $self->_qualify( $b->name, $b->package ) )
        } @class_decls;

        # Pre-register every class's reclaim thunk (`__destroy`) so a class-typed field whose class is declared
        # later still has a resolvable child destructor when the referring class's own cascade is lowered below.
        for my $stmt (@class_decls) {
            my $cn = $self->_qualify( $stmt->name, $stmt->package );
            $self->register_method( $cn, '__destroy', 'void', [] ) unless $functions->{ $cn . '::__destroy' };
        }
        for my $stmt (@class_decls) {
            $self->generate_class_runtime($stmt);
        }
        $self->validate_role_requirements;

        # Pass 2.5: Emit the id -> class layout dispatch the runtime's cycle collector calls. The runtime cannot see a
        # class's field layout, so `gc_scan_obj`/`gc_restore_refs` hand a class instance here and this selects the
        # class's owned-field offset table by the id in the header, passing it to the generic `gc_scan_instance` /
        # `gc_restore_instance` walker. A direct-call chain keeps the runtime free of indirect calls; it is emitted
        # before Pass 3 so the runtime's calls resolve against it.
        $self->generate_gc_dispatch;

        # Pass 3: Lower sub and method bodies
        for my $stmt (@decls) {
            if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::SubDecl') ) {
                $self->lower_function($stmt);
            }
        }
        return $module;
    }

    # The runtime AST is identical for every compile in a process, yet lowering its 4,000-odd lines is the single
    # largest cost of a compile. Capture the front-end state produced by that one lowering so later compiles can seed
    # a fresh lowerer with the runtime's symbols instead of lowering the AST again.
    #
    # IR functions are shared rather than copied: the back ends already cache one emitted blob per runtime function
    # per platform. The class-dispatch thunks are the exception -- their bodies depend on the user's classes, so they
    # are left out here and regenerated by every lower_program call.
    method core_snapshot($core_module) {
        my $is_dispatch        = qr/^Brocken::Runtime::gc_(?:scan|restore|destroy)_class$/;
        my @core_functions     = grep { $_->name !~ $is_dispatch } $core_module->functions->@*;
        my @dispatch_functions = grep { $_->name =~ $is_dispatch } $core_module->functions->@*;
        my %functions          = %$functions;
        delete @functions{ grep { $_ =~ $is_dispatch } keys %functions };

        # Keep the template module alive for the process and mark the whole prefix as shared. Perceus and later passes
        # use that boundary to leave snapshot runtime IR untouched; lifetime is handled by ordinary refcounting.
        $core_module->retain_first( scalar $core_module->functions->@* );
        return {
            module                    => $core_module,
            module_functions          => \@core_functions,
            # Keep the old dispatch thunks alive: core runtime calls (e.g. gc_scan_obj) may hold weakened refs to them.
            # They are not restored into the module/functions map; generate_gc_dispatch() rebuilds fresh ones.
            dispatch_functions        => \@dispatch_functions,
            functions                 => \%functions,
            classes                   => {%$classes},
            known_class_names         => {%$known_class_names},
            roles                     => {},
            class_roles               => {},
            class_requirements        => {},
            package_versions          => {%$package_versions},
            rodata                    => {%$rodata},
            writer_map                => {%$writer_map},
            function_return_class     => {%$function_return_class},
            function_tuple_returns    => {%$function_tuple_returns},
            function_tuple_type_names => {%$function_tuple_type_names},
            function_param_types      => {%$function_param_types},
            param_defaults            => {%$param_defaults},
            param_ref_shapes          => {%$param_ref_shapes},
            returns_owned             => {%$returns_owned},
            class_returns_owned       => {%$class_returns_owned},
            variadic_functions        => {%$variadic_functions},
            named_params              => {%$named_params},
            closure_cells             => {%$closure_cells},
            var_class                 => {%$var_class},
            array_elem_types          => {%$array_elem_types},
            array_counts              => {%$array_counts},
            block_id                  => $block_id,
            value_id                  => $value_id,
            anon_counter              => $anon_counter,
            builder_id                => $builder->id_counter,
            uses_process_state        => $uses_process_state,
            platform                  => $platform,
            target_is_wasm            => $target_is_wasm,
            target_platform           => $target_platform,
            fuel                      => $fuel,
            mem_limit                 => $mem_limit,
            capabilities              => $capabilities
        };
    }

    # Seed this lowerer with the runtime state captured above. The caller supplies a fresh module through the
    # constructor; the runtime functions are added first so their positions (and the shared prefix) match the function
    # order a single merged compile used to produce.
    method restore_core_snapshot($snap) {
        $functions                 = { %{ $snap->{functions} } };
        $classes                   = { %{ $snap->{classes} } };
        $known_class_names         = { %{ $snap->{known_class_names} } };
        $roles                     = {};
        $class_roles               = {};
        $class_requirements        = {};
        $package_versions          = { %{ $snap->{package_versions} } };
        $rodata                    = { %{ $snap->{rodata} } };
        $writer_map                = { %{ $snap->{writer_map} } };
        $function_return_class     = { %{ $snap->{function_return_class} } };
        $function_tuple_returns    = { %{ $snap->{function_tuple_returns} } };
        $function_tuple_type_names = { %{ $snap->{function_tuple_type_names} } };
        $function_param_types      = { %{ $snap->{function_param_types} } };
        $param_defaults            = { %{ $snap->{param_defaults} } };
        $param_ref_shapes          = { %{ $snap->{param_ref_shapes} } };
        $returns_owned             = { %{ $snap->{returns_owned} } };
        $class_returns_owned       = { %{ $snap->{class_returns_owned} } };
        $variadic_functions        = { %{ $snap->{variadic_functions} } };
        $named_params              = { %{ $snap->{named_params} } };
        $closure_cells             = { %{ $snap->{closure_cells} } };
        $var_class                 = { %{ $snap->{var_class} } };
        $state_decls               = {};
        $state_slot_count          = 0;
        $state_var                 = {};
        $global_slots              = {};
        $state_table_slot          = undef;
        $uses_io_handles           = 0;
        $io_handle_slots           = {};
        $uses_match_state          = 0;
        $match_state_slot          = undef;
        $array_elem_types          = { %{ $snap->{array_elem_types} } };
        $array_counts              = { %{ $snap->{array_counts} } };
        $block_id                  = $snap->{block_id};
        $value_id                  = $snap->{value_id};
        $anon_counter              = $snap->{anon_counter};
        $builder->set_id_counter( $snap->{builder_id} );
        $uses_process_state = $snap->{uses_process_state} ? 1 : 0;
        $module->add_function($_) for $snap->{module_functions}->@*;
        $module->retain_first( scalar $snap->{module_functions}->@* );
        return $self;
    }
    method set_uses_process_state($value) { $uses_process_state = $value ? 1 : 0 }

    # Flatten the program's top-level statements. A `package NAME { ... }` block is a container, not a runtime
    # statement: its declarations join the program's declaration list and its loose statements join the entry, in
    # source order. The parser already stamped the package onto each node, so this only has to descend.
    method collect_decls( $stmts, $decls, $top_stmts, $role_decls ) {
        for my $stmt ( $stmts->@* ) {
            if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::PackageDecl') ) {
                $package_versions->{ $stmt->name } = $stmt->version                              if defined $stmt->version;
                $self->collect_decls( $stmt->body->statements, $decls, $top_stmts, $role_decls ) if $stmt->body;
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::RoleDecl') ) {
                push @$role_decls, $stmt;
            }
            elsif ( $stmt->isa('Brocken::Katsuro::AST::Stmt::ClassDecl') || $stmt->isa('Brocken::Katsuro::AST::Stmt::SubDecl') ) {
                push @$decls, $stmt;
            }
            else {
                push @$top_stmts, $stmt;
            }
        }
    }

    # === Compile-time role flattening ====================================================
    #
    # Roles are parsed as declaration fragments and registered here, but they never enter `$classes`: no class id,
    # no struct layout, no GC dispatch, and no `Role::method` symbol. Flattening appends their fields and methods to
    # each consuming class before every other pass, so the existing class pipeline does the real work.
    method register_roles($role_decls) {
        for my $r ( $role_decls->@* ) {
            my $full     = $self->_qualify( $r->name, $r->package );
            my $existing = $roles->{$full};

            # A bare `role NAME;` is a forward declaration. It neither replaces a definition nor emits anything.
            if ( $existing && !$self->_role_has_members($r) )        {next}
            if ( $existing && !$self->_role_has_members($existing) ) { $roles->{$full} = $r; next }
            Carp::croak( "Duplicate role '$full' at " . $self->_loc($r) ) if $existing;
            $self->_validate_role($r);
            $roles->{$full} = $r;
        }
    }

    method _role_has_members($r) {
        return $r->adjoins->@* || $r->fields->@* || $r->methods->@* || $r->requires->@*;
    }

    # A role body may be shared by several classes, so nothing in it may be mutated by closure hoisting or state-slot
    # collection. Anonymous subs and persistent lexicals both rewrite their AST nodes, and are rejected with a direct
    # message rather than silently binding to the first class that happens to adjoin the role.
    method _validate_role_ast($node) {
        return unless defined $node && ref $node;
        if ( $node->isa('Brocken::Katsuro::AST::Expr::AnonSub') ) {
            Carp::croak( 'Anonymous subs are not supported in role bodies at ' . $self->_loc($node) );
        }
        if ( $node->isa('Brocken::Katsuro::AST::Stmt::VarDecl') && ( $node->storage // 'my' ) eq 'state' ) {
            Carp::croak( 'Persistent state is not supported in role bodies at ' . $self->_loc($node) );
        }
        $self->_validate_role_ast($_) for $self->_closure_children($node);
        return;
    }

    method _validate_role($r) {
        for my $f ( $r->fields->@* ) {
            $self->_validate_role_ast( $f->default )   if defined $f->default;
            $self->_validate_role_ast( $f->size_expr ) if defined $f->size_expr;
        }
        $self->_validate_role_ast( $_->body ) for $r->methods->@*;
        return;
    }

    method _resolve_role_ident( $name, $package ) {
        return $name if $roles->{$name};
        if ( defined $package && length $package && index( $name, '::' ) < 0 ) {
            my $qualified = $package . '::' . $name;
            return $qualified if $roles->{$qualified};
        }
        return undef;
    }

    # Role members keep the package stamp they were parsed with, and a role AST is shared by every consumer. Re-stamping
    # it per consumer would make the last class win, so cross-package composition is rejected until members can be
    # cloned. A bare role and a bare class in the same package, or both at file scope, work normally.
    method _check_role_package( $role_name, $role_pkg, $consumer, $consumer_pkg ) {
        my $from = $role_pkg     // '';
        my $to   = $consumer_pkg // '';
        Carp::croak("Role '$role_name' is declared in package '$from' and cannot be adjoined by '$consumer' in package '$to'") if $from ne $to;
        return;
    }

    # Append one role's members (and the members of roles it adjoins) into the consuming class's lists. `$active`
    # detects cycles; `$visited` makes a diamond composition include a shared base role exactly once.
    method _collect_role_members( $role_name, $active, $visited, $fields, $methods, $requires, $consumer ) {
        Carp::croak("Cyclic role composition involving '$role_name'") if $active->{$role_name};
        return                                                        if $visited->{$role_name}++;
        local $active->{$role_name} = 1;
        my $role = $roles->{$role_name} or Carp::croak("Unknown role '$role_name' adjoined by '$consumer'");
        $self->_check_role_package( $role_name, $role->package, $consumer, $role->package );
        push @$fields,   $role->fields->@*;
        push @$methods,  $role->methods->@*;
        push @$requires, map { [ $role_name, $_ ] } $role->requires->@*;

        for my $adj ( $role->adjoins->@* ) {
            my $nested = $self->_resolve_role_ident( $adj->name, $role->package // $adj->package );
            Carp::croak( "Unknown role '" . $adj->name . "' adjoined by role '$role_name' at " . $self->_loc($adj) ) unless $nested;
            $self->_collect_role_members( $nested, $active, $visited, $fields, $methods, $requires, $role_name );
        }
        return;
    }

    method flatten_roles($class_ast) {
        my $class = $self->_qualify( $class_ast->name, $class_ast->package );
        return unless $class_ast->adjoins->@*;
        my @fields  = $class_ast->fields->@*;
        my @methods = $class_ast->methods->@*;
        my @requires;
        my @applied;
        my %active;
        my %visited;
        my %direct_roles;

        for my $adj ( $class_ast->adjoins->@* ) {
            my $role = $self->_resolve_role_ident( $adj->name, $class_ast->package // $adj->package );
            Carp::croak( "Unknown role '" . $adj->name . "' adjoined by class '$class' at " . $self->_loc($adj) ) unless $role;
            Carp::croak( "Class '$class' adjoins role '$role' more than once at " . $self->_loc($adj) ) if $direct_roles{$role}++;
            $self->_check_role_package( $role, $roles->{$role}->package, $class, $class_ast->package );
            push @applied, $role;
            $self->_collect_role_members( $role, \%active, \%visited, \@fields, \@methods, \@requires, $class );
        }
        $class_roles->{$class}        = \@applied;
        $class_requirements->{$class} = \@requires;
        $self->_validate_flattened_members( $class, $class_ast, \@fields, \@methods );

        # ClassDecl exposes setters because the field/method arrays are otherwise reader-only; replacing them keeps
        # every later pass (state collection, closure hoisting, layout, runtime generation) on the same AST objects.
        $class_ast->set_fields( \@fields );
        $class_ast->set_methods( \@methods );
        return;
    }

    method _validate_flattened_members( $class, $ast, $fields, $methods ) {
        my %field_names;
        for my $f ( $fields->@* ) {
            Carp::croak( "Role flattening into class '$class' produced duplicate field '" . $f->name . "' at " . $self->_loc($f) )
                if $field_names{ $f->name }++;
        }
        my %method_names = map { $_->name => 1 } $methods->@*;
        for my $m ( $methods->@* ) {
            Carp::croak( "Role flattening into class '$class' produced duplicate method '" . $m->name . "' at " . $self->_loc($m) )
                if $method_names{ $m->name }++ > 1;
        }

        # Generated readers and writers are real Class::method symbols, so they take part in the same conflict check.
        for my $f ( $fields->@* ) {
            my @generated;
            if ( $self->has_attr( $f->attrs, 'reader' ) || $self->has_attr( $f->attrs, 'accessor' ) ) {
                push @generated,
                    $self->attr_arg( $f->attrs, 'reader' ) // $self->attr_arg( $f->attrs, 'accessor' ) // $self->strip_underscore( $f->name );
            }
            if ( $self->has_attr( $f->attrs, 'writer' ) || $self->has_attr( $f->attrs, 'accessor' ) ) {
                my $base = $self->attr_arg( $f->attrs, 'accessor' ) // $self->strip_underscore( $f->name );
                push @generated, $self->attr_arg( $f->attrs, 'writer' ) // 'set_' . $base;
            }
            for my $name (@generated) {
                Carp::croak( "Role flattening into class '$class' produced conflicting method '$name' at " . $self->_loc($f) )
                    if $method_names{$name}++;
            }
        }
        return;
    }

    # A role field shadowing an inherited field would make constructor named arguments and lexical field access
    # ambiguous. Normal inheritance already reserves those names, so only classes that adjoint roles are checked.
    method validate_role_field_layout() {
        for my $class ( sort keys %$class_roles ) {
            my $cd = $classes->{$class};
            next unless $cd;
            my %inherited;
            for my $ancestor ( $self->_ancestors($class) ) {
                next if $ancestor eq $class;
                my $acd = $classes->{$ancestor};
                next unless $acd;
                $inherited{ $_->{name} } = 1 for $acd->{fields}->@*;
            }
            for my $f ( $cd->{own_fields}->@* ) {
                Carp::croak("Role field '$f->{name}' conflicts with an inherited field of class '$class'") if $inherited{ $f->{name} };
            }
        }
        return;
    }

    # Requirements are checked only after class runtimes are generated, so a requirement may be satisfied by an
    # explicit method, an inherited method, or a generated reader/writer. No runtime vtable is involved.
    method validate_role_requirements() {
        for my $class ( sort keys %$class_requirements ) {
            for my $entry ( $class_requirements->{$class}->@* ) {
                my ( $role, $req ) = @$entry;
                my $full = $self->_resolve_method( $class, $req->name );
                my $fn   = $full ? $functions->{$full} : undef;
                Carp::croak( "Class '$class' does not satisfy role '$role': required method '" . $req->name . "' is missing at " . $self->_loc($req) )
                    unless $fn;
                next unless $req->has_signature;

                # A variadic implementation accepts any argument list, so it satisfies a signature requirement. Tuple
                # result slots are appended after the user parameters and are not arguments either.
                next if $variadic_functions->{$full};
                my $tuple_slots = scalar @{ $function_tuple_returns->{$full} // [] };
                my $want_args   = scalar $req->params->@*;
                my $got_args    = scalar $fn->params->@* - 3 - $tuple_slots;
                Carp::croak( "Class '$class' does not satisfy role '$role': required method '" .
                        $req->name .
                        "' expects $want_args argument(s), got $got_args at " .
                        $self->_loc($req) )
                    if $want_args != $got_args;
                for my $i ( 0 .. $want_args - 1 ) {
                    my $want = $self->type_from_name( $req->params->[$i]{type} );
                    my $got  = $fn->params->[ $i + 3 ]->type;
                    Carp::croak( "Class '$class' does not satisfy role '$role': argument " .
                            ( $i + 1 ) . " of '" .
                            $req->name .
                            "' has the wrong type at " .
                            $self->_loc($req) )
                        unless $got == $want;
                }
                if ( defined $req->return_type ) {
                    my $want = $self->type_from_name( $req->return_type );
                    Carp::croak( "Class '$class' does not satisfy role '$role': required method '" .
                            $req->name .
                            "' has the wrong return type at " .
                            $self->_loc($req) )
                        unless $fn->return_type == $want;
                }
            }
        }
        return;
    }

    method generate_class_runtime($ast) {
        my $class_name    = $self->_qualify( $ast->name, $ast->package );
        my $saved_package = $current_package;
        $current_package = $ast->package;
        $current_class   = $class_name;
        my $class_data = $classes->{$class_name};

        # Lower the ADJUST blocks if present, in declaration order.
        if ( $ast->adjusts->@* ) {
            $self->register_method( $class_name, 'ADJUST', 'void', [] );
            $self->lower_adjust( $class_name, $ast->adjusts );
        }

        # Register DESTROY up front (so a method or accessor can call it) but lower its body last (so it can call
        # this class's own methods and accessors, which are generated below).
        my $has_destroy = $ast->destroys->@* ? 1 : 0;
        $self->register_method( $class_name, 'DESTROY', 'void', [] ) if $has_destroy;

        # The reclaim thunk the compiled release sites call: it runs the (chained) DESTROY, tears down the managed
        # fields, and frees the instance. It is separate from DESTROY because DESTROY is an ordinary method a user may
        # call more than once, while the reclaim must run exactly once, when the refcount reaches zero. It is usually
        # pre-registered in `lower_program` so a forward-referenced class can resolve it; only register if absent.
        $self->register_method( $class_name, '__destroy', 'void', [] ) unless $functions->{ $class_name . '::__destroy' };

        # Lower explicit methods
        for my $m ( $ast->methods->@* ) {
            my $ret_type = $m->return_type;
            if ( !defined $ret_type ) {
                $ret_type = $self->_infer_return_type($m);
            }
            $self->register_method( $class_name, $m->name, $ret_type, $m->params, $m->variadic );
            $self->lower_method( $class_name, $m );
        }

        # Auto-generate :reader methods (:accessor is reader + writer). The method name is the custom
        # :reader(name) payload if one was given, otherwise the field name with one leading underscore
        # removed, so `field $_x :reader` generates `x()`. An array/hash field's reader is a `ptr`: the
        # element/hash base for an array, the hash pointer for a hash.
        for my $f ( $ast->fields->@* ) {
            if ( $self->has_attr( $f->attrs, 'reader' ) || $self->has_attr( $f->attrs, 'accessor' ) ) {
                my $mname = $self->attr_arg( $f->attrs, 'reader' ) // $self->attr_arg( $f->attrs, 'accessor' ) // $self->strip_underscore( $f->name );
                my $ret   = $f->kind eq 'scalar' ? $f->type : 'ptr';
                $self->register_method( $class_name, $mname, $ret, [] );
                $self->generate_reader( $class_name, $f, $mname );
            }
        }

        # Auto-generate :writer methods (:accessor is reader + writer). Writers return $self so that
        # calls can be chained: $obj->set_x(1)->set_y(2). As in Perl, the default name is set_ plus the
        # field name with one leading underscore removed (`$_x` -> `set_x`), unless :writer(name) says
        # otherwise. An inline array field has no whole-value writer -- its elements are set in place.
        for my $f ( $ast->fields->@* ) {
            next if $f->kind eq 'array' && $f->inline;
            if ( $self->has_attr( $f->attrs, 'writer' ) || $self->has_attr( $f->attrs, 'accessor' ) ) {
                my $base   = $self->attr_arg( $f->attrs, 'accessor' ) // $self->strip_underscore( $f->name );
                my $mname  = $self->attr_arg( $f->attrs, 'writer' )   // 'set_' . $base;
                my $ptype  = $f->kind eq 'scalar' ? $f->type : 'ptr';
                my @params = ( { type => $ptype, sigil => '$', name => 'value' } );
                $self->register_method( $class_name, $mname, 'ptr', \@params );
                $writer_map->{ $class_name . '::' . $mname } = $class_name;
                $self->generate_writer( $class_name, $f, $mname );
            }
        }

        # Lower DESTROY last: its body may call this class's own methods and accessors, all now registered. The
        # generated body runs its own code then chains to the nearest ancestor's Class::DESTROY (derived-to-root).
        $self->lower_destroy( $class_name, $ast->destroys ) if $has_destroy;
        $self->lower_class_destroy($class_name);
        $current_class   = undef;
        $current_package = $saved_package;
    }

    # Register built-in FFI functions
    method _puts_name() {
        return $self->platform && $self->platform->is_windows ? '_puts' : 'puts';
    }

    method _crt_name($name) {
        return $self->platform && $self->platform->is_windows ? '_' . $name : $name;
    }

    method _stringify( $val, $line, $col ) {
        return $val if $val->type->kind eq 'ptr';
        my $type = $val->type;
        my $kind = $type->kind;

        # Spec 4.2 gives a Bool its own rendering: `"1"` or `""`. It is the one integer type whose text is not the
        # integer value, so it is selected from two literals rather than routed through the integer helpers (which
        # would render `false` as either "0" or, with a sign-extending widening, "-1"). All three backends materialise
        # a rodata pointer in a `select` arm, which is what the dynamic path already relies on.
        if ( $kind eq 'int' && $type->bits == 1 ) {
            if ( $val->isa('Brocken::Lindsay::IR::Constant') ) {
                return $self->_reflect_rodata( $val->value ? '1' : '' );
            }
            my $t = $self->_reflect_rodata('1');
            my $f = $self->_reflect_rodata('');
            return $builder->build_select( $val, $t, $f, undef, $line, $col );
        }

        # A 128-bit value is one IR value that the backends split into a register pair. Handing it to i64_to_str keeps
        # only the low word, so route it through the full-width runtime helpers instead.
        if ( $kind eq 'int' && $type->bits == 128 ) {
            my $helper = $type->is_signed ? 'i128_to_str' : 'u128_to_str';
            my $to_str = $functions->{"Brocken::Runtime::$helper"};
            Carp::croak("Runtime function $helper not found") unless $to_str;
            my $hb
                = $symbols->{'__heap_base'} ?
                $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col ) :
                undef;
            Carp::croak("_stringify requires __heap_base for 128-bit int conversion at line $line, col $col") unless $hb;

            # The helper takes the two 64-bit halves as separate scalar arguments. A single 128-bit argument would be
            # split by the native backends but left as one i32 slot by Wasm, so the call sites would disagree about the
            # callee's signature. Narrowing here produces an i64-typed mask instruction for each half, which every
            # backend can pass as an ordinary scalar.
            my $i64_ty = Brocken::Lindsay::IR::Type::i64();
            my $lo     = $self->maybe_convert_type( $val, $i64_ty, $line, $col );
            my $shift  = Brocken::Lindsay::IR::Constant->new( type => $type, value => 64 );
            my $hi128  = $builder->build_lshr( $val, $shift, undef, $line, $col );
            my $hi     = $self->maybe_convert_type( $hi128, $i64_ty, $line, $col );
            return $builder->build_call( $to_str, [ $hb, $lo, $hi ], undef, $line, $col );
        }
        if ( $kind eq 'int' ) {
            my $sprintf_arg = $val;
            my $to_str_fn;

            # A narrow signed int is sign-extended so its value survives the widening.
            if ( $type->is_signed ) {
                if ( $type->bits < 64 ) {
                    $sprintf_arg = $builder->build_sext( $val, Brocken::Lindsay::IR::Type::i64(), undef, $line, $col );
                }
                $to_str_fn = $functions->{'Brocken::Runtime::i64_to_str'};
                Carp::croak("Runtime function i64_to_str not found") unless $to_str_fn;
            }
            else {
                if ( $type->bits < 64 ) {
                    $sprintf_arg = $builder->build_zext( $val, Brocken::Lindsay::IR::Type::i64(), undef, $line, $col );
                }
                $to_str_fn = $functions->{'Brocken::Runtime::u64_to_str'};
                Carp::croak("Runtime function u64_to_str not found") unless $to_str_fn;
            }
            my $hb
                = $symbols->{'__heap_base'} ?
                $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col ) :
                undef;
            Carp::croak("_stringify requires __heap_base for int conversion at line $line, col $col") unless $hb;
            return $builder->build_call( $to_str_fn, [ $hb, $sprintf_arg ], undef, $line, $col );
        }
        my $buf         = $builder->build_alloca( Brocken::Lindsay::IR::Type::i8(), undef, 64, $line, $col );
        my $sprintf_arg = $val;
        my $fmt_str;
        if ( $kind eq 'float' ) {
            $fmt_str = "%.1f\0";

            # This will print 6 decimal places (1.000000) like C. Perl's compact float format (1.0) requires I change
            # this to "%.15g\0" or "%g\0" or even "%.1f\0".
        }
        else {
            Carp::croak("Cannot concatenate value of type '$kind' at line $line, col $col");
        }
        my ( $fmt_label, $fmt_bytes ) = $self->_intern_rodata($fmt_str);
        my $fmt_ref    = Brocken::Lindsay::IR::RodataRef->new( label => $fmt_label, bytes => $fmt_bytes, type => Brocken::Lindsay::IR::Type::ptr() );
        my $sprintf_fn = Brocken::Lindsay::IR::Function->new(
            name        => $self->_crt_name('sprintf'),
            return_type => Brocken::Lindsay::IR::Type::i32(),
            variadic    => 1,
            params      => [
                Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr() ),
                Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr() )
            ]
        );
        $builder->build_call( $sprintf_fn, [ $buf, $fmt_ref, $sprintf_arg ], undef, $line, $col );
        return $buf;
    }

    # Stringify an arbitrary value to a String pointer -- the conversion `say`, `print`, and `builtin::stringify` all
    # need. `_stringify` already covers a String (identity), an int, and a float; a boxed `Any` is read through its
    # header tag: tag 3 is a float, tag 4 is a String pointer (the payload is the characters themselves, so stringify
    # is the identity on the unboxed pointer), tag 6 is an i128, and anything else renders through the integer payload.
    #
    # `select` evaluates both arms, so the float route -- `unbox_f64` widened through `sprintf("%f")` -- is built for a
    # String or integer box too. That arm's value is discarded, but the `sprintf` call itself still runs, so any value
    # it can carry has to be safe to format. The i128 helper likewise checks the tag before reading its two-word
    # payload, so the eager call is safe for every box shape. The fix for the `%f` result living there is in the
    # x86-64 call lowering (`al` for a variadic call); this method is deliberately left as a flat `select` so no
    # extra block is introduced.
    method _stringify_value( $val, $ast, $line, $col ) {
        return $self->_stringify( $val, $line, $col ) unless $val->type->kind eq 'dynamic';
        my $tag      = $self->_reflect_box_tag( $val, $line, $col );
        my $is_undef = $self->_icmp_eq_i64( $tag, 0, $line, $col );
        my $is_float = $self->_icmp_eq_i64( $tag, 3, $line, $col );
        my $is_str   = $self->_icmp_eq_i64( $tag, 4, $line, $col );
        my $is_wide  = $self->_icmp_eq_i64( $tag, 6, $line, $col );
        my $fstr = $self->_stringify( $builder->build_call( $self->_reflect_runtime( 'unbox_f64', $ast, $line, $col ), [$val], undef, $line, $col ),
            $line, $col );
        my $istr = $self->_stringify( $builder->build_call( $self->_reflect_runtime( 'unbox_i64', $ast, $line, $col ), [$val], undef, $line, $col ),
            $line, $col );
        my $pstr = $builder->build_call( $self->_reflect_runtime( 'unbox_ptr', $ast, $line, $col ), [$val], undef, $line, $col );
        my $wstr = $istr;

        if ( $functions->{'Brocken::Runtime::i128_box_to_str'} && $symbols->{'__heap_base'} ) {
            my $hb = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
            $wstr = $builder->build_call( $functions->{'Brocken::Runtime::i128_box_to_str'}, [ $hb, $val, $tag ], undef, $line, $col );
        }
        my $num = $builder->build_select( $is_float, $fstr, $istr, undef, $line, $col );
        $num = $builder->build_select( $is_wide, $wstr, $num, undef, $line, $col );
        my $str = $builder->build_select( $is_str, $pstr, $num, undef, $line, $col );

        # undef renders as the empty string (Perl's behaviour), and it is the one box left with tag 0.
        return $builder->build_select( $is_undef, $self->_reflect_rodata(''), $str, undef, $line, $col );
    }

    method register_intrinsics() {
        my $puts_name = $self->_puts_name;
        for my $name (qw[say print]) {
            my $fn = Brocken::Lindsay::IR::Function->new(
                name        => $puts_name,
                return_type => Brocken::Lindsay::IR::Type::void(),
                params      => [ Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr() ) ]
            );
            $module->add_function($fn);
            $functions->{$name} = $fn;
        }
    }

    # The element count of an inline array field must be a compile-time constant, because the struct's size and each
    # element's byte offset are computed before any function body is lowered.
    method field_array_count($f) {
        my $sz = $f->size_expr;
        if ( $sz && $sz->isa('Brocken::Katsuro::AST::Expr::Const') && $sz->type eq 'Int' ) {
            return $sz->value;
        }
        Carp::croak( "Inline array field '" . $f->name . "' needs a constant element count (e.g. field [i64; 4] \$" . $f->name . ")" );
    }

    # Pass 1: Register declarations
    method register_class($ast) {
        my $full_name = $self->_qualify( $ast->name, $ast->package );

        # A body-less `class NAME;` is a forward declaration. It never clobbers a definition that already
        # registered (a definition may be written first); it only supplies metadata the earlier one lacked.
        my $existing = $classes->{$full_name};
        if ( $existing && !$ast->adjoins->@* && !$ast->fields->@* && !$ast->methods->@* && !$ast->adjusts->@* && !$ast->destroys->@* ) {
            $existing->{version} //= $ast->version;
            push $existing->{attrs}->@*, $ast->attrs->@*;
            return;
        }

        # Only the field kinds and their sizes are decided here. Slot indices and byte offsets depend on the whole
        # ancestor chain, so `_layout_class` assigns them once every class (and its `:isa`) is known.
        my @own_fields;
        for my $f ( $ast->fields->@* ) {
            my $kind   = $f->kind // 'scalar';
            my $inline = $kind eq 'array' && $f->inline ? 1 : 0;

            # The IR type of the storage slot, the element type (arrays), and how many struct slots the field spans.
            # A scalar or pointer slot is one slot; an inline array claims one slot per element so a struct GEP at
            # slot_idx + i lands on element i.
            my ( $ir_type, $elem_ir_type, $span, $size );
            if ( $kind eq 'array' ) {
                $elem_ir_type = $self->type_from_name( $f->elem_type );
                if ($inline) {
                    my $count = $self->field_array_count($f);
                    ( $ir_type, $span, $size ) = ( $elem_ir_type, $count, $count * $self->type_size($elem_ir_type) );
                }
                else {
                    ( $ir_type, $span, $size ) = ( Brocken::Lindsay::IR::Type::ptr(), 1, 8 );
                }
            }
            elsif ( $kind eq 'hash' ) {
                ( $ir_type, $span, $size ) = ( Brocken::Lindsay::IR::Type::ptr(), 1, 8 );
            }
            else {
                $ir_type = $self->type_from_name( $f->type );
                ( $span, $size ) = ( 1, $self->type_size($ir_type) );
            }

            # A scalar field whose declared type names a class holds an owned instance pointer. The class is resolved
            # here (allowing a forward reference through the pre-scanned set) so the field store, the scan/restore
            # hooks, and the reclaim cascade all know which instance they move.
            my $field_class;
            if ( $kind eq 'scalar' && $self->is_class_type_name( $f->type ) ) {
                $field_class = $f->type;
                if ( !$classes->{$field_class} &&
                    !$known_class_names->{$field_class} &&
                    defined $ast->package               &&
                    length $ast->package                &&
                    index( $field_class, '::' ) < 0 ) {
                    my $qualified = $ast->package . '::' . $field_class;
                    $field_class = $qualified if $classes->{$qualified} || $known_class_names->{$qualified};
                }
            }
            if ( $inline && $self->has_attr( $f->attrs, 'param' ) ) {
                Carp::croak(
                    "Inline array field '" . $f->name . "' cannot be :param; use a pointer array (field " . $f->elem_type . " \@" . $f->name . ")" );
            }
            push @own_fields,
                {
                name         => $f->name,
                type         => $f->type,
                kind         => $kind,
                inline       => $inline,
                ir_type      => $ir_type,
                elem_ir_type => $elem_ir_type,
                field_class  => $field_class,
                span         => $span,
                size         => $size,
                align        => $self->type_align( $inline ? $elem_ir_type : $ir_type ),
                idx          => $#own_fields + 1,
                default      => $f->default,
                default_op   => $f->default_op,
                attrs        => [ $f->attrs->@* ],
                param        => $self->has_attr( $f->attrs, 'param' ) ? 1 : 0,
                param_name   => $self->has_attr( $f->attrs, 'param' ) ?
                    ( $self->attr_arg( $f->attrs, 'param' ) // $self->strip_underscore( $f->name ) ) : undef,
                weak => $self->has_attr( $f->attrs, 'weak' ) ? 1 : 0
                };
        }
        $classes->{$full_name} = {
            name       => $full_name,
            own_fields => \@own_fields,
            fields     => \@own_fields,                       # replaced with the ancestor chain by _layout_class
            methods    => [],
            package    => $ast->package,
            version    => $ast->version,
            attrs      => [ $ast->attrs->@* ],
            roles      => $class_roles->{$full_name} // [],
            parent     => undef,                              # set by resolve_inheritance
        };
    }

    # Resolve each class's `:isa(PARENT)` once every class is registered, so a parent may be declared after its
    # child. A single superclass, named in the same compilation unit.
    method resolve_inheritance() {
        for my $name ( keys %$classes ) {
            my $cd  = $classes->{$name};
            my @isa = grep { $_->{name} eq 'isa' } $cd->{attrs}->@*;
            Carp::croak("Class '$name' has more than one :isa attribute") if @isa > 1;
            next unless @isa;
            my $parent = $isa[0]{arg};
            if ( !$classes->{$parent} && defined $cd->{package} && length $cd->{package} ) {
                my $qualified = $cd->{package} . '::' . $parent;
                $parent = $qualified if $classes->{$qualified};
            }
            Carp::croak("Unknown superclass '$parent' of class '$name'") unless $classes->{$parent};
            Carp::croak("Class '$name' cannot inherit from itself") if $parent eq $name;
            $cd->{parent} = $parent;
        }

        # A cycle would make _layout_class recurse forever; reject it up front.
        for my $name ( keys %$classes ) {
            my %seen;
            my $cursor = $name;
            while ( defined( $cursor = $classes->{$cursor}{parent} ) ) {
                Carp::croak("Inheritance cycle involving class '$name'") if $seen{$cursor}++;
            }
        }
    }

    # The ancestor chain of a class, root first and the class itself last.
    method _ancestors($name) {
        my @chain;
        my $cursor = $name;
        while ( defined $cursor ) {
            unshift @chain, $cursor;
            $cursor = $classes->{$cursor} ? $classes->{$cursor}{parent} : undef;
        }
        return @chain;
    }

    # Number of ancestors a class has, for ordering class-runtime generation ancestors-first.
    method _class_depth($name) {
        my $depth  = 0;
        my $cursor = $classes->{$name} ? $classes->{$name}{parent} : undef;
        while ( defined $cursor ) {
            $depth++;
            $cursor = $classes->{$cursor} ? $classes->{$cursor}{parent} : undef;
        }
        return $depth;
    }

    # Assign absolute slot indices and byte offsets over the whole chain: the parent's field block, then this class's
    # own fields. An inherited method keeps addressing its own fields at the same offsets because that prefix is
    # identical. Idempotent, and recurses into the parent so layout does not depend on declaration order.
    method _layout_class($name) {
        my $cd = $classes->{$name} or return;
        return if $cd->{struct_type};
        my ( @chain, @field_types, @field_names, @field_offsets );
        my $offset    = 8;
        my $max_align = 8;
        my $slot_base = 0;
        if ( $cd->{parent} ) {
            my $parent = $cd->{parent};
            $self->_layout_class($parent);
            my $pd = $classes->{$parent};
            @chain         = @{ $pd->{fields} };
            @field_types   = @{ $pd->{struct_type}->field_types };
            @field_names   = @{ $pd->{struct_type}->field_names };
            @field_offsets = @{ $pd->{struct_type}->_field_offsets };
            $offset        = $pd->{total_size};
            $max_align     = $pd->{max_align};
            $slot_base     = scalar @field_types;
        }
        for my $f ( $cd->{own_fields}->@* ) {
            my $align = $f->{align};
            $offset        = $self->_align_up( $offset, $align );
            $max_align     = $align if $align > $max_align;
            $f->{slot_idx} = $slot_base;
            $f->{offset}   = $offset;
            for my $k ( 0 .. $f->{span} - 1 ) {
                push @field_types,   $f->{inline} ? $f->{elem_ir_type} : $f->{ir_type};
                push @field_names,   $f->{name};
                push @field_offsets, $offset + $k * ( $f->{inline} ? $self->type_size( $f->{elem_ir_type} ) : $f->{size} );
            }
            $slot_base += $f->{span};
            $f->{chain_idx} = scalar @chain;
            push @chain, $f;
            $offset += $f->{size};
        }
        $offset            = $self->_align_up( $offset, $max_align );
        $cd->{fields}      = \@chain;
        $cd->{struct_type} = Brocken::Lindsay::IR::Type->new(
            kind           => 'struct',
            struct_name    => $name,
            field_types    => \@field_types,
            field_names    => \@field_names,
            _field_offsets => \@field_offsets,
            bits           => $offset * 8,
            signed         => 0
        );
        $cd->{total_size} = $offset;
        $cd->{max_align}  = $max_align;
    }

    # The nearest class at or above `$class_name` (walking the ancestor chain) that defines `$method`, as a
    # `Class::method` function name, or undef.
    method _resolve_method( $class_name, $method ) {
        return undef unless defined $class_name;
        my $cursor = $class_name;
        while ( defined $cursor ) {
            my $full = $cursor . '::' . $method;
            return $full if $functions->{$full};
            $cursor = $classes->{$cursor} ? $classes->{$cursor}{parent} : undef;
        }
        return undef;
    }

    # Record a signature's named parameters (`:i64 $port`) as a name -> user-parameter-index map, used at a call
    # site to route a trailing fat-comma pair (`port => 9000`) to the matching slot.
    method _record_named_params( $name, $params_ast ) {
        my %named;
        my $di = 0;
        for my $p ( $params_ast->@* ) {
            $named{ $p->{name} } = $di if $p->{named};
            $di++;
        }
        $named_params->{$name} = \%named if %named;
    }

    # A reference annotation describes the shape of a raw pointer, so an annotated parameter travels as `ptr` even
    # when its surface type is `Any`: boxing the pointer would hide it behind a dynamic value that no postderef can
    # interpret.
    method _param_ir_type_name($param) { return $param->{ref} ? 'ptr' : $param->{type} }

    # Normalize a parameter's reference annotation into the metadata shape a postderef reads. `:ref_array(T)` with no
    # count means a heap/runtime-sized array; with a count it means a fixed array of that many elements.
    method _normalize_ref_shape($param) {
        my $ref = $param->{ref} // return undef;
        Carp::croak("A reference annotation requires a ptr or Any parameter '\$$param->{name}'")
            unless $param->{type} eq 'ptr' || $param->{type} eq 'Any';
        if ( $ref->{sigil} eq '$' ) {
            return { sigil => '$', ir_type => $self->type_from_name( $ref->{type} // 'Any' ) };
        }
        if ( $ref->{sigil} eq '@' ) {
            my $elem_type = $self->type_from_name( $ref->{elem_type} // 'Any' );
            my $kind      = $elem_type->kind eq 'float' && $elem_type->bits == 64 ? 1 : $elem_type->kind eq 'dynamic' ? 2 : 0;
            my $count     = defined $ref->{count} ? $ref->{count} + 0 : undef;
            return { sigil => '@', elem_type => $elem_type, kind => $kind, count => $count, is_heap => defined($count) ? 0 : 1 };
        }
        if ( $ref->{sigil} eq '%' ) {
            return { sigil => '%' };
        }
        return undef;
    }

    method _record_param_ref_shapes( $name, $params_ast ) {
        my @shapes = map { $self->_normalize_ref_shape($_) } $params_ast->@*;
        $param_ref_shapes->{$name} = \@shapes if grep { defined $_ } @shapes;
    }

    # Declarations have a source type but the IR function only carries pointer bits. Keep the declared spelling so a
    # call site can reject a managed value entering a `shared` parameter, just as a declaration/assignment can.
    method _record_param_source_types( $name, $params_ast ) {
        $function_param_types->{$name} = [ map { $_->{type} // 'Any' } $params_ast->@* ];
    }

    # Seed a callee's reference-variable metadata from its annotated parameters. The shape is compile-time metadata on
    # the pointer, not a runtime tag, so a parameter that will be postdereferenced must start the body already knowing
    # what its pointer addresses.
    method _seed_param_ref_info( $name, $params_ast ) {
        my $shapes = $param_ref_shapes->{$name} // return;
        for my $di ( 0 .. $#$shapes ) {
            my $shape = $shapes->[$di]     // next;
            my $param = $params_ast->[$di] // next;
            $ref_info->{ $param->{name} } = $shape;
        }
    }

    # Register an Affix-style `sub name(...) :returns(T) :affix(library, symbol);` as a blockless extern. It keeps the
    # source name as the call target in `%functions`, while the IR function carries the real symbol and library so the
    # native linker can route the fixup. Unlike an ordinary prototype it has no hidden Brocken parameters.
    method register_foreign_function( $ast, $affix ) {
        my @affixes = grep { $_->{name} eq 'affix' } $ast->attrs->@*;
        Carp::croak( "An :affix declaration must appear exactly once at " . $self->_loc($ast) ) unless @affixes == 1;
        Carp::croak( "An :affix declaration cannot have a body at " . $self->_loc($ast) )       unless $ast->prototype;
        Carp::croak( "An :affix declaration cannot be variadic at " . $self->_loc($ast) ) if $ast->variadic;
        Carp::croak( "An :affix declaration needs an explicit :returns type at " . $self->_loc($ast) )
            unless defined $ast->return_type && !ref $ast->return_type;
        my $name = $self->_qualify( $ast->name, $ast->package );
        Carp::croak( "Function '$name' is declared more than once at " . $self->_loc($ast) ) if exists $functions->{$name};
        my $return_type = $self->type_from_name( $ast->return_type );
        Carp::croak( "An :affix declaration cannot return '" . $return_type->as_string . "' at " . $self->_loc($ast) )
            unless $return_type->kind =~ /\A(?:void|int|float|ptr)\z/;
        my @params;

        for my $p ( $ast->params->@* ) {
            Carp::croak( "Affix parameter '$p->{name}' cannot be named, defaulted, or a reference at " . $self->_loc($ast) )
                if $p->{named} || $p->{default} || $p->{ref};
            my $type = $self->type_from_name( $p->{type} );
            Carp::croak( "Affix parameter '$p->{name}' cannot have type '" . $type->as_string . "' at " . $self->_loc($ast) )
                unless $type->kind =~ /\A(?:int|float|ptr)\z/;
            push @params, Brocken::Lindsay::IR::Value->new( type => $type, name => '%' . $p->{name} );
        }
        my $symbol  = defined $affix->{arg}     && length $affix->{arg}     ? $affix->{arg}     : $ast->name;
        my $library = defined $affix->{library} && length $affix->{library} ? $affix->{library} : 'libc';
        Carp::croak( "An :affix symbol or library cannot contain a NUL byte at " . $self->_loc($ast) ) if $symbol =~ /\0/ || $library =~ /\0/;
        my $fn = Brocken::Lindsay::IR::Function->new(
            name            => $symbol,
            return_type     => $return_type,
            params          => \@params,
            is_foreign      => 1,
            foreign_library => $library
        );
        $module->add_function($fn);
        $functions->{$name}             = $fn;
        $function_return_class->{$name} = undef;
        $self->_record_param_source_types( $name, $ast->params );
        return $fn;
    }

    method register_function($ast) {
        my $name          = $self->_qualify( $ast->name, $ast->package );
        my $ret_type_name = $ast->return_type;
        if ( !defined $ret_type_name ) {
            $ret_type_name = $self->_infer_return_type($ast);
        }
        my $ret_type;
        if ( ref $ret_type_name ) {
            Carp::croak( "A tuple return needs at least two types at " . $self->_loc($ast) ) if $ret_type_name->@* < 2;
            my ( $tuple_types, $tuple_names ) = $self->_resolve_tuple_return_types( $ret_type_name, $ast );
            $function_tuple_returns->{$name}    = $tuple_types;
            $function_tuple_type_names->{$name} = $tuple_names;
            $function_return_class->{$name}     = undef;
            $ret_type                           = Brocken::Lindsay::IR::Type::void();
        }
        else {
            my ( $ret_class, $ir_ret_name ) = $self->_resolve_return_type( $ret_type_name, $ast );
            $function_return_class->{$name} = $ret_class;
            $ret_type = $self->type_from_name($ir_ret_name);
        }
        my @params;
        unless ( $name =~ /^Brocken::Runtime::/ ) {
            push @params, Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr(), name => '%__heap_base' );
            unless ( $name eq '_BROCKEN_ENTRY' ) {
                push @params, Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::i64(), name => '%__want' );
            }

            # A hidden closure receives its captured cells through an environment record: a pointer at offset 0 (the
            # code address, used by the closure value) followed by one cell pointer per capture. The parameter sits
            # after the fixed hidden ones so the user parameters keep their usual positions.
            if ( $ast->closure_env ) {
                push @params, Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr(), name => '%__env' );
            }

            # A sub written without a parameter list (`sub f { ... }`) is variadic: its arguments travel as one hidden
            # tag-9 array pointer (`%__args`), which the prologue binds to `@_`. It is appended after the other hidden
            # parameters and before any user parameters (there are none -- variadic and a declared list are exclusive).
            if ( $ast->variadic ) {
                push @params, Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr(), name => '%__args' );
                $variadic_functions->{$name} = 1;
            }
        }
        for my $p ( $ast->params->@* ) {
            push @params,
                Brocken::Lindsay::IR::Value->new( type => $self->type_from_name( $self->_param_ir_type_name($p) ), name => '%' . $p->{name} );
        }

        # A tuple's result slots come last so every existing hidden and user parameter keeps its position. The caller
        # allocates one stack cell per result and passes its address; the callee stores into them before returning void.
        if ( my $tuple_types = $function_tuple_returns->{$name} ) {
            for my $i ( 0 .. $#$tuple_types ) {
                push @params, Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr(), name => '%__ret' . $i );
            }
        }
        $self->_record_named_params( $name, $ast->params );
        $self->_record_param_ref_shapes( $name, $ast->params );
        $self->_record_param_source_types( $name, $ast->params );

        # Only a callable with at least one default needs its parameter names bound while its arguments are lowered, so
        # that a later default can read an earlier argument. Seeding the list for a default-less callable made the
        # binding loop shadow a caller variable that happened to share a parameter's name (`f($x, $x)` crashed).
        $param_defaults->{$name} = [ map { { name => $_->{name}, default => $_->{default} } } $ast->params->@* ]
            if grep { defined $_->{default} } $ast->params->@*;
        my $fn = Brocken::Lindsay::IR::Function->new( name => $name, return_type => $ret_type, params => \@params );
        $fn->set_native_eh(1) if $self->_native_eh_active;
        $module->add_function($fn);
        $functions->{$name} = $fn;
    }

    # The tuple types recorded for a function, or undef for an ordinary single-value function. The IR function itself
    # returns `void` for a tuple; its results arrive through hidden `%__ret0..N` pointer parameters at the end of the
    # parameter list.
    method _tuple_return_types($name) { return $function_tuple_returns->{$name} }

    # Resolve every type in a `:returns(A, B, ...)` annotation with the same class-aware rules as a single return.
    method _resolve_tuple_return_types( $type_names, $ast ) {
        my ( @types, @names );
        for my $type_name ( $type_names->@* ) {
            my ( undef, $ir_name )
                = $ast ? $self->_resolve_return_type( $type_name, $ast ) : ( $classes->{$type_name} ? ( $type_name, 'ptr' ) : ( undef, $type_name ) );
            push @types, $self->type_from_name($ir_name);
            push @names, $type_name;
        }
        return ( \@types, \@names );
    }

    # Resolve a return type name as `register_function` records it: the class the name denotes (or undef) and the IR
    # type name it maps to (`ptr` for a class). A class name written inside a package resolves against the global
    # class map, matching the qualified spelling.
    method _resolve_return_type( $ret_type_name, $ast ) {
        my $resolved_ret = $ret_type_name;
        if ( defined $ret_type_name && $ast ) {
            my $qualified = $self->_qualify( $ret_type_name, $ast->package );
            $resolved_ret = $qualified if $classes->{$qualified};
        }
        my $ret_class = $classes->{$resolved_ret} ? $resolved_ret : undef;
        $ret_type_name = 'ptr' if $ret_class;
        return ( $ret_class, $ret_type_name );
    }

    # Resolve an inferred return type to the pair `register_function` records. The re-inference pass uses this to
    # refresh a function's return type after every callee is registered.
    method _resolved_inferred_return($ast) {
        return $self->_resolve_return_type( $self->_infer_return_type($ast), $ast );
    }

    method register_method( $class_name, $method_name, $return_type_name, $params_ast, $variadic = 0 ) {
        my $full_name = $class_name . '::' . $method_name;
        $self->register_function_raw( $full_name, $return_type_name, $params_ast, $variadic );
    }

    method register_function_raw( $name, $return_type_name, $params_ast, $variadic = 0 ) {
        my $ret_type;
        if ( ref $return_type_name ) {
            Carp::croak("A tuple return needs at least two types at $name") if $return_type_name->@* < 2;
            my ( $tuple_types, $tuple_names ) = $self->_resolve_tuple_return_types( $return_type_name, undef );
            $function_tuple_returns->{$name}    = $tuple_types;
            $function_tuple_type_names->{$name} = $tuple_names;
            $function_return_class->{$name}     = undef;
            $ret_type                           = Brocken::Lindsay::IR::Type::void();
        }
        else {
            my $ir_ret_type_name = $classes->{$return_type_name} ? 'ptr' : $return_type_name;
            $function_return_class->{$name} = $classes->{$return_type_name} ? $return_type_name : undef;
            $ret_type = $self->type_from_name($ir_ret_type_name);
        }
        my @params = (
            Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr(), name => '%__heap_base' ),
            Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::i64(), name => '%__want' ),
            Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr(), name => '%self' )
        );
        for my $p ( $params_ast->@* ) {
            push @params,
                Brocken::Lindsay::IR::Value->new( type => $self->type_from_name( $self->_param_ir_type_name($p) ), name => '%' . $p->{name} );
        }
        $self->_record_named_params( $name, $params_ast );
        $self->_record_param_ref_shapes( $name, $params_ast );
        $self->_record_param_source_types( $name, $params_ast );

        # A method written without a parameter list (`method f { ... }`) is variadic like a free sub: the arguments
        # travel as a hidden `%__args` array pointer after `$self`, and the prologue binds them to `@_`.
        if ($variadic) {
            push @params, Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr(), name => '%__args' );
            $variadic_functions->{$name} = 1;
        }
        if ( my $tuple_types = $function_tuple_returns->{$name} ) {
            for my $i ( 0 .. $#$tuple_types ) {
                push @params, Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr(), name => '%__ret' . $i );
            }
        }
        $param_defaults->{$name} = [ map { { name => $_->{name}, default => $_->{default} } } $params_ast->@* ]
            if grep { defined $_->{default} } $params_ast->@*;
        my $fn = Brocken::Lindsay::IR::Function->new( name => $name, return_type => $ret_type, params => \@params );
        $fn->set_native_eh(1) if $self->_native_eh_active;
        $module->add_function($fn);
        $functions->{$name} = $fn;
    }

    # Lower a function or method body, honouring Perl's implicit last-expression return: when the body falls off its
    # end and its final statement is a value-producing expression, that expression is the function's value. The
    # trailing expression is not also lowered as a discarded statement -- that would evaluate its side effects twice --
    # so the statements before it are lowered first and the expression is handed to `lower_return`, which owns the
    # return-conversion, reference-count, and handler-pop bookkeeping a `return EXPR` would get.
    #
    # A `void` function discards the trailing expression instead: it is lowered for its side effects and the default
    # void return follows. `_BROCKEN_ENTRY` never takes an implicit return, because its value is the process exit code
    # and a top-level statement must not set it by accident.
    method _lower_function_body($body) {
        my $implicit = $self->_implicit_return_expr($body);
        my $is_tuple = $self->_tuple_return_types( $current_func->name ) ? 1 : 0;
        my $returns_value
            = defined $implicit &&
            $current_func->name ne '_BROCKEN_ENTRY' &&
            ( $is_tuple || ( $current_func->return_type && $current_func->return_type->kind ne 'void' ) );
        if ( !$returns_value ) {
            $self->lower_block_body($body);
            return;
        }
        my @stmts = $body->statements->@*;
        my $tail  = pop @stmts;
        push $_dyn_scope_stack->@*, {};
        $self->lower_block_statements( Brocken::Katsuro::AST::Stmt::Block->new( statements => \@stmts ) );
        unless ( $current_block && $current_block->terminator ) {
            $current_package = $tail->package if defined $tail->package;
            my $ret = Brocken::Katsuro::AST::Stmt::Return->new(
                file    => $tail->file,
                line    => $tail->line,
                col     => $tail->col,
                package => $tail->package,
                expr    => $tail
            );
            $self->lower_return($ret);
        }
        pop $_dyn_scope_stack->@*;
    }

    # Pass 2: Lower function bodies
    method lower_function($ast) {
        $fuel_exit_block = undef;

        # A prototype (`sub f();`) has no body to lower -- the definition that follows supplies it. An empty *body*
        # (`sub f() {}`) is a real function and must still get a definition, or every call to it fails at link time
        # with an undefined symbol (F16); it falls through and emits the default return below.
        return if $ast->prototype;

        # A function's dynamic saves and exception-handler bookkeeping cannot outlive its body. Clearing here also keeps
        # a stale entry from a terminated branch in one function from being visible while the next function is lowered.
        # `_try_handler_depth` in particular must be zero at function entry: a `local` installs a hidden cleanup handler
        # and increments it for `return` to pop, and a `return` never decrements the compile-time counter, so without
        # this reset the next function's `return` pops a handler it never pushed.
        $_try_cleanup_stack          = [];
        $_try_handler_depth          = 0;
        $_local_active_flags         = {};
        $_local_unwind_records       = [];
        $_local_unwind_handler       = 0;
        $_local_unwind_landing_block = undef;
        $_active_lock_depth          = 0;
        $_mutex_lowered_handles      = {};
        $_rwlock_lowered_handles     = {};
        $_active_lock_handles        = [];
        $_lock_order_edges           = {};
        $_lock_order_labels          = {};
        $_cancel_tokens              = [];
        $_thread_consumers           = {};
        $_thread_aliases             = {};
        my $name = $self->_qualify( $ast->name, $ast->package );
        $current_package = $ast->package;

        # A closure hoisted out of a method keeps that method's class, so a field access through the captured `$self`
        # (`$self->field`) still resolves its class layout while the hidden function is lowered.
        $current_class = $ast->class;
        $builder->set_current_file( $ast->file // '' );
        $current_func     = $functions->{$name};
        $symbols          = {};
        $needs_rc         = {};
        $rc_owner         = {};
        $borrowed_params  = {};
        $class_owned      = {};
        $class_escaped    = {};
        $weak_var         = {};
        $growable_arrays  = {};
        $array_owned_elem = {};
        $hash_var         = {};
        $hash_value_type  = {};
        $ref_info         = {};
        $state_var        = {};
        $state_table_slot = undef;
        $self->_seed_param_ref_info( $name, $ast->params );

        # Names the closure pre-pass found captured by a nested anonymous sub. They are stored in heap cells rather
        # than stack slots (see `lower_var_decl`) and their scope-exit release is suppressed (see `_emit_rc_release`),
        # because the cell, not the frame, owns the value.
        $captured_cell = { %{ $closure_cells->{$name} || {} } };
        $promote_any
            = $self->_scan_promotions( $ast->body, { map { $_->{name} => ( $_->{ref} ? 'ptr' : ( $_->{type} // 'Any' ) ) } $ast->params->@* } );
        $self->_scan_escapes( $ast->body );
        $current_func->set_blocks( [] );
        my $entry = $current_func->append_block('entry');
        $builder->position_at_end($entry);
        $current_block = $entry;

        # Allocate one active flag per `local` declaration before any user code runs. The hidden cleanup landing reads
        # these flags, so a save made after the throw point (or on a branch never taken) is never restored.
        my @local_decl_nodes;
        $self->_collect_local_decl_nodes( $ast->body, \@local_decl_nodes );
        for my $node (@local_decl_nodes) {
            my $flag = $builder->build_alloca( Brocken::Lindsay::IR::Type::i64(), $self->unique_value_name('%local.active'), undef, 0, 0 );
            $builder->build_store( Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 ), $flag );
            $_local_active_flags->{ refaddr($node) } = $flag;
        }
        my $has_hidden_heap_base = $current_func->params->@* && $current_func->params->[0]->name eq '%__heap_base';
        my $has_hidden_want = $current_func->params->@* >= 2 && defined $current_func->params->[1] && $current_func->params->[1]->name eq '%__want';
        my $has_hidden_env
            = $has_hidden_heap_base            &&
            $current_func->params->@* >= 3     &&
            defined $current_func->params->[2] &&
            $current_func->params->[2]->name eq '%__env';

        # A variadic sub's hidden argument-array pointer is the last hidden parameter (variadic and a declared parameter
        # list are exclusive, so no user parameters follow it).
        my $hidden_before_args = ( $has_hidden_heap_base ? 1 : 0 ) + ( $has_hidden_want ? 1 : 0 ) + ( $has_hidden_env ? 1 : 0 );
        my $has_hidden_args
            = $current_func->params->@* > $hidden_before_args &&
            defined $current_func->params->[$hidden_before_args] &&
            $current_func->params->[$hidden_before_args]->name eq '%__args';
        my $hidden_count = $hidden_before_args + ( $has_hidden_args ? 1 : 0 );
        {
            if ($has_hidden_heap_base) {
                my $heap_base_param  = $current_func->params->[0];
                my $heap_base_alloca = $builder->build_alloca( Brocken::Lindsay::IR::Type::ptr(), '%__heap_base.addr' );
                $builder->build_store( $heap_base_param, $heap_base_alloca );
                $symbols->{'__heap_base'} = $heap_base_alloca;
            }
        }
        {
            my $want_alloca = $builder->build_alloca( Brocken::Lindsay::IR::Type::i64(), '%__want.addr' );
            if ($has_hidden_want) {
                my $want_param = $current_func->params->[ $has_hidden_heap_base ? 1 : 0 ];
                $builder->build_store( $want_param, $want_alloca );
            }
            else {
                my $default_want = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 );
                $builder->build_store( $default_want, $want_alloca );
            }
            $symbols->{'__want'} = $want_alloca;
        }

        # Bind the captured names a hidden closure reads from its environment. Each capture is one cell pointer at
        # `env + 8*(i+1)` (offset 0 is the code address); the cell's payload is at offset 0, so a CellRef bound to the
        # cell pointer reads and writes the shared value exactly like an alloca would.
        if ($has_hidden_env) {
            my $env_param = $current_func->params->[2];
            my $i         = 0;
            for my $cap ( $ast->captures ? $ast->captures->@* : () ) {
                my $cap_name = $cap->{name};
                my $off      = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 8 * ( $i + 1 ) );
                my $slot     = $builder->build_add( $env_param, $off );
                my $cellptr  = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $slot );
                my $payload  = $self->_cell_payload_type( $cap->{type} // 'Any' );
                $symbols->{$cap_name} = Brocken::Lindsay::IR::CellRef->new(
                    type           => Brocken::Lindsay::IR::Type::ptr(),
                    name           => $cellptr->name,
                    allocated_type => $payload
                );
                $captured_cell->{$cap_name} = 1;
                $self->_note_rc($cap_name) if $payload->kind eq 'dynamic';
                $i++;
            }
        }

        # A variadic sub receives its arguments as one heap array and binds it to `@_`. The array's elements are boxes
        # the callee now owns, so it is RC-tracked like any managed-element heap array and released at scope exit.
        $self->_bind_variadic_args( $current_func->params->[$hidden_before_args] ) if $has_hidden_args;
        if ( $current_func->name eq '_BROCKEN_ENTRY' ) {
            my $heap_base = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );

            # The main ICB owns its allocator state: seed SHARED_HEAP to zero before _init so allocator accessors alias
            # the ICB itself. A future shared worker seeds this field earlier and calls _init only on its shared block.
            my $hb_shared   = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
            my $shared_off  = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::SHARED_HEAP );
            my $shared_addr = $builder->build_add( $hb_shared, $shared_off );
            my $zero        = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
            $builder->build_store( $zero, $shared_addr );
            my $_init_fn = $functions->{'Brocken::Runtime::_init'};
            if ($_init_fn) {
                my $heap_size = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::HEAP_SIZE );
                $builder->build_call( $_init_fn, [ $heap_base, $heap_size ], undef );
            }

            # Initialize fuel at [hb+FUEL] to default_fuel. This has to happen before the process containers are built:
            # their construction loops are fuel-guarded, and _init deliberately leaves fuel at zero.
            my $fuel_const = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $fuel );
            my $hb_fuel    = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
            my $fuel_off   = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::FUEL );
            my $fuel_addr  = $builder->build_add( $hb_fuel, $fuel_off );
            $builder->build_store( $fuel_const, $fuel_addr );

            # Initialize memory_limit at [hb+MEMORY_LIMIT]
            #
            # A Wasm module declares its linear memory once, so the Immix arena has to stop at the frame region instead
            # of growing into it. Native heaps grow with the mmap and keep the unlimited (0) default, but a Wasm link
            # caps the arena at the heap size it reserved just below the frames.
            my $effective_mem_limit = $mem_limit;
            $effective_mem_limit = Brocken::ICB::HEAP_SIZE if !$effective_mem_limit && $platform && $platform->can('is_wasm') && $platform->is_wasm;
            my $mem_limit_const = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $effective_mem_limit );

            # Route through the runtime setter so Wasm/main ICBs and future shared heap blocks agree on where the heap
            # ceiling lives; fuel and capabilities above stay private to the ICB view.
            my $set_mem_limit_fn = $functions->{'Brocken::Runtime::set_memory_limit'};
            if ($set_mem_limit_fn) {
                $builder->build_call( $set_mem_limit_fn, [ $heap_base, $mem_limit_const ], undef );
            }

            # Initialize capabilities at [hb+CAPABILITIES]
            my $caps_const = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $capabilities );
            my $hb_caps    = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
            my $caps_off   = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::CAPABILITIES );
            my $caps_addr  = $builder->build_add( $hb_caps, $caps_off );
            $builder->build_store( $caps_const, $caps_addr );

            # _init deliberately leaves the raw process fields alone, so the argc/argv/environment the linker stored in
            # the ICB are still intact here. Windows has to fill them from msvcrt first; POSIX and Wasm were already
            # written by their entry stubs. The managed containers are built lazily by their getters, so a program that
            # never reads @ARGV or %ENV pays nothing for them.
            $self->_capture_windows_process_state($heap_base) if $uses_process_state;
        }
        for my $i ( 0 .. $ast->params->@* - 1 ) {
            my $p     = $current_func->params->[ $i + $hidden_count ];
            my $pname = $ast->params->[$i]{name};
            my $ptype = $self->_param_ir_type_name( $ast->params->[$i] ) // 'Any';
            $source_types->{$pname} = $ptype;
            if ( $captured_cell->{$pname} ) {

                # The parameter's storage is shared with a nested closure, so it lives in a heap cell that outlives
                # the frame. The cell's payload type is derived from the declared type (`_cell_payload_type`), so a
                # native parameter is boxed and a pointer parameter stays a raw pointer; the cell takes its own
                # reference to a boxed value.
                my $cell_type = $self->_cell_payload_type($ptype);
                my $cell      = $self->_emit_cell_alloc( $cell_type, 0, 0 );
                my $boxed     = $self->maybe_convert_type( $p, $cell_type, 0, 0 );
                $symbols->{$pname} = $cell;
                if ( $cell_type->kind eq 'dynamic' ) {
                    $self->_build_incref( $boxed, 0, 0 );
                    $self->_note_rc($pname);
                }
                $builder->build_store( $boxed, $cell, 0, 0 );
                $borrowed_params->{$pname} = 1 if $ptype eq 'Any';
                next;
            }

            # A parameter the promotion scan found to be handed a value its declared kind cannot hold is stored in a
            # boxed slot from entry, exactly like a promoted local: the caller still passes the declared type, but the
            # callee boxes that value once so a later widening assignment does not truncate it to the declared width.
            my $promoted  = $promote_any->{$pname} && $p->type->kind ne 'dynamic' ? 1                                     : 0;
            my $slot_type = $promoted                                             ? Brocken::Lindsay::IR::Type::dynamic() : $p->type;
            my $alloca    = $builder->build_alloca( $slot_type, '%' . $pname . '.addr', undef, 0, 0, $pname, $ptype );
            my $initial   = $promoted ? $self->maybe_convert_type( $p, $slot_type, 0, 0 ) : $p;
            $builder->build_store( $initial, $alloca );
            $symbols->{$pname} = $alloca;
            $self->_note_rc($pname) if $promoted;

            if ( $ptype eq 'Any' ) {

                # Caller-Borrows: an Any argument is not incref'd by the caller, so the callee must not decref it on
                # exit. Track it as borrowed, not owned; a store into the slot (or an escape) takes its own reference.
                $borrowed_params->{$pname} = 1;
            }
        }

        # A runtime helper reaches the heap base through an explicit `ptr $hb` / `ptr $heap_base` parameter rather than
        # the implicit `%__heap_base` the compiler injects into ordinary functions (`register_function` skips the hidden
        # parameters for `Brocken::Runtime::*`). Bind that parameter under the hidden name as well, so a construct
        # inside the helper that needs the heap base -- a closure call, boxing, a string conversion -- uses the
        # helper's own argument instead of a null.
        if ( !$has_hidden_heap_base && $name =~ /^Brocken::Runtime::/ && $ast->params->@* ) {
            my $p0 = $ast->params->[0];
            if ( $p0->{sigil} eq '$' && ( $p0->{name} eq 'hb' || $p0->{name} eq 'heap_base' ) ) {
                $symbols->{'__heap_base'} = $symbols->{ $p0->{name} };
            }
        }

        # The isolate's state table is shared across calls, but a function caches its address in a stack slot for the
        # duration of one call so the lazy allocation check only has to be emitted once per declaration site. The slot
        # starts null on every call; a non-null ICB field makes the next call take the ready path immediately.
        if ($state_slot_count) {
            $state_table_slot = $builder->build_alloca( Brocken::Lindsay::IR::Type::ptr(), '%__state_table.addr' );
            $builder->build_store( Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 ), $state_table_slot );
        }
        my $body_block = $current_func->append_block( $self->unique_block_name('entry_body') );
        if ($has_hidden_heap_base) {
            if ( $current_func->name ne '_BROCKEN_ENTRY' ) {
                my $hb_fuel    = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
                my $fuel_off   = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::FUEL );
                my $fuel_addr  = $builder->build_add( $hb_fuel, $fuel_off );
                my $fuel_val   = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $fuel_addr );
                my $one        = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 );
                my $fuel_after = $builder->build_sub( $fuel_val, $one );
                $builder->build_store( $fuel_after, $fuel_addr );
                my $zero_const = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
                my $exhausted  = $builder->build_icmp( 'sle', $fuel_after, $zero_const );
                $fuel_exit_block = $current_func->append_block( $self->unique_block_name('entry_fuel_exit') );
                $builder->build_cond_br( $exhausted, $fuel_exit_block, $body_block );
            }
            else {
                # _BROCKEN_ENTRY: no prologue check, but create exit block for call-site use
                $fuel_exit_block = $current_func->append_block( $self->unique_block_name('entry_fuel_exit') );
                $builder->build_br($body_block);
            }
        }
        else {
            $builder->build_br($body_block);
        }
        $builder->position_at_end($body_block);
        $current_block = $body_block;
        my $local_guard_start = $body_block;
        if (%$_local_active_flags) {
            $local_guard_start = $self->_setup_local_unwind_handler( $body_block, $ast->line, $ast->col );
        }
        my $function_local_base = scalar @$_try_cleanup_stack;
        $self->_lower_function_body( $ast->body );
        my @function_local_cleanups = $self->_take_local_cleanups($function_local_base);

        # Capture the hidden landing's protected range before appending the landing block itself. A resumed unwind from
        # the landing must not land here again; nested try/catch/finally blocks do belong in the range because a throw
        # from one of them must restore any still-active locals in this frame.
        my @local_unwind_body_blocks;
        if ( %$_local_active_flags && $self->_native_eh_active ) {
            my $in_body = 0;
            for my $block ( $current_func->blocks->@* ) {
                $in_body = 1 if $block == $local_guard_start;
                next unless $in_body;
                next if defined $fuel_exit_block && $block->name eq $fuel_exit_block->name;
                push @local_unwind_body_blocks, $block->name;
            }
        }
        unless ( $current_block && $current_block->terminator ) {
            $self->_emit_local_cleanups( $ast->line, $ast->col, @function_local_cleanups );
            $self->_emit_local_handler_pop( $ast->line, $ast->col ) if $_local_unwind_handler;
            my $decref_hb = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
            for my $name ( sort keys %$needs_rc ) {
                $self->_emit_rc_release( $name, $decref_hb );
            }
            if ( $current_func->return_type->kind eq 'void' ) {
                $builder->build_ret();
            }
            else {
                my $zero = Brocken::Lindsay::IR::Constant->new( type => $current_func->return_type, value => 0 );
                $builder->build_ret($zero);
            }
        }
        if (%$_local_active_flags) {
            $self->_emit_local_unwind_landing( $ast, \@local_unwind_body_blocks );
        }
        if ( defined $fuel_exit_block ) {
            $builder->position_at_end($fuel_exit_block);
            $current_block = $fuel_exit_block;
            my $hb_fuel       = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
            my $err_off72     = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 72 );
            my $err_code_addr = $builder->build_add( $hb_fuel, $err_off72 );
            my $cur_err       = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $err_code_addr );
            my $zero_i64      = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
            my $still_ok      = $builder->build_icmp( 'eq', $cur_err, $zero_i64 );
            my $no_fuel_val   = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 2 );
            my $final_err     = $builder->build_select( $still_ok, $no_fuel_val, $cur_err );
            $builder->build_store( $final_err, $err_code_addr );

            if ( $current_func->return_type->kind eq 'void' ) {
                $builder->build_ret();
            }
            else {
                my $zero = Brocken::Lindsay::IR::Constant->new( type => $current_func->return_type, value => 0 );
                $builder->build_ret($zero);
            }
        }
    }

    # Block lowering
    method lower_block_body($block_ast) {
        push $_dyn_scope_stack->@*, {};
        $self->lower_block_statements($block_ast);
        pop $_dyn_scope_stack->@*;
    }

    # Lower a block's statements without opening a dynamic-stack scope.  The caller owns the scope (e.g. a loop
    # body, which needs its scope recognizable for last/next cleanup).
    method lower_block_statements($block_ast) {
        for my $stmt ( $block_ast->statements->@* ) {

            # Restore the namespace each statement was parsed in. A synthesized block (the entry body) carries
            # statements from several packages, and a `package NAME { ... }` block's statements were stamped inside
            # it, so the statement is the authority on the current package while it lowers.
            $current_package = $stmt->package         if defined $stmt->package;
            $builder->set_current_file( $stmt->file ) if defined $stmt->file && length $stmt->file;
            $self->lower_statement($stmt);
        }
    }

    # Bind a variadic call's hidden argument array to `@_`. The pointer arrives as the `%__args` parameter and is
    # stashed in a slot so `@_` behaves exactly like a growable managed-element local array: `$_[i]` seeks past the
    # tag-9 header, `shift`/`pop`/`push`/`unshift` route through the array mutators, and the scope-exit release walks
    # the elements before the block. The caller built the array with refcount 1 and incref'd every element it stored,
    # so the array is the callee's to free -- ownership transfers at the call.
    method _bind_variadic_args($args_param) {
        my $ptr  = Brocken::Lindsay::IR::Type::ptr();
        my $slot = $builder->build_alloca( $ptr, '%@_.addr' );
        $builder->build_store( $args_param, $slot );
        $symbols->{'@_'}          = $slot;
        $growable_arrays->{'@_'}  = 'Any';
        $array_owned_elem->{'@_'} = 1;
        $array_elem_types->{'@_'} = Brocken::Lindsay::IR::Type::dynamic();
        $self->_note_rc('@_');
        return;
    }

    # Register an RC-tracked variable, recording the innermost dynamic (block/loop) scope that declares it.  The
    # owning scope lets loop cleanup tell apart a variable the loop body itself owns (still live on the fall-through
    # back edge) from one declared in a nested block that has already closed on that path.
    method _note_rc($name) {
        $needs_rc->{$name} = 1;
        $rc_owner->{$name} = @$_dyn_scope_stack ? $_dyn_scope_stack->[-1] : undef;
    }

    # Register an owned class-instance variable: it is RC-tracked like an `Any`, but its release runs the instance's
    # destructor instead of a plain decref.
    method _note_class( $name, $class ) {
        $class_owned->{$name} = $class;
        $self->_note_rc($name);
    }

    # Drop an RC-tracked variable from scope tracking (after it has been decref'd, or when a path no longer needs it).
    method _forget_rc($name) {
        delete $needs_rc->{$name};
        delete $rc_owner->{$name};
        delete $class_owned->{$name};
    }

    # Release one RC-tracked variable: load its slot and hand the value to the right release path. An owned class
    # instance goes through its destructor; everything else (an `Any` box) is a plain decref.
    method _emit_rc_release( $name, $heap_base ) {

        # A captured variable's value lives in an immortal heap cell that the closure, not this frame, owns. Releasing
        # it here would drop a reference the closure still needs, so every release path is suppressed. The cell's own
        # reference is deliberately never dropped -- the cell may outlive the frame, and a leak is safer than a dangle.
        return if $captured_cell->{$name};

        # A `state` slot is owned for the life of the isolate, not the life of this frame. It is tracked in `needs_rc`
        # only so ordinary assignment code uses owned stores; every scope-exit/return release path is suppressed here.
        return if $state_var->{$name};
        my $addr = $symbols->{$name} or return;

        # A heap array of owned (`Any`) boxes releases each element before the block: array_release walks the count and
        # decrefs every element, then the array itself. A plain decref would recycle the block and leak the boxes.
        if ( $array_owned_elem->{$name} ) {
            my $loaded = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $addr );
            my $hb     = $heap_base;
            if ( !defined $hb && $symbols->{'__heap_base'} ) {
                $hb = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
            }
            $hb = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 ) unless defined $hb;
            my $release = $functions->{'Brocken::Runtime::array_release'};
            $builder->build_call( $release, [ $hb, $loaded ] ) if $release;
            return;
        }

        # A local hash holds a table rather than a plain box: hash_release drops its stored values and then the
        # table itself, which a plain decref would skip.
        if ( $hash_var->{$name} ) {
            my $loaded = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $addr );
            my $hb     = $heap_base;
            if ( !defined $hb && $symbols->{'__heap_base'} ) {
                $hb = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
            }
            $hb = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 ) unless defined $hb;
            my $release = $functions->{'Brocken::Runtime::hash_release'};
            $builder->build_call( $release, [ $hb, $loaded ] ) if $release;
            return;
        }
        my $loaded = $builder->build_load( $addr->allocated_type // Brocken::Lindsay::IR::Type::i64(), $addr );
        my $class  = $class_owned->{$name};
        if ( $class && !$class_escaped->{$name} ) {
            my $hb = $heap_base;
            if ( !defined $hb && $symbols->{'__heap_base'} ) {
                $hb = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
            }
            $self->_emit_obj_release( $loaded, $class, $hb );
        }
        else {
            $builder->build_decref( $loaded, 0, 0, $heap_base );
        }
    }

    # Drop one reference to an owned class instance and, exactly when that was the last one, run the instance's
    # destructor. The runtime decref is split so the statically-known `Class::__destroy` can be called here rather
    # than dispatched from inside the runtime.
    method _emit_obj_release( $loaded, $class, $heap_base ) {
        my $decref  = $functions->{'Brocken::Runtime::decref_obj'};
        my $destroy = $functions->{ $class . '::__destroy' };
        if ( !$decref || !$destroy ) {

            # Without the split runtime (or a generated destructor) fall back to a plain decref: the memory is
            # reclaimed but no user DESTROY runs. This only happens for an internal class with no generated runtime.
            $builder->build_decref( $loaded, 0, 0, $heap_base );
            return;
        }
        my $hbi      = defined $heap_base ? $heap_base : Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
        my $rc       = $builder->build_call( $decref, [ $loaded, $hbi ] );
        my $zero_i64 = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
        my $null_ptr = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
        my $rc_zero  = $builder->build_icmp( 'eq', $rc,     $zero_i64 );
        my $not_null = $builder->build_icmp( 'ne', $loaded, $null_ptr );
        my $is_dead  = $builder->build_and( $rc_zero, $not_null );
        my $func     = $current_func;
        my $dtor     = $func->append_block( $self->unique_block_name('obj_destroy') );
        my $done     = $func->append_block( $self->unique_block_name('obj_release_end') );
        $builder->position_at_end($current_block);
        $builder->build_cond_br( $is_dead, $dtor, $done );
        $builder->position_at_end($dtor);
        $current_block = $dtor;
        my $want = $symbols->{'__want'} ? $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $symbols->{'__want'} ) :
            Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 );
        $builder->build_call( $destroy, [ $hbi, $want, $loaded ] );
        $builder->build_br($done);
        $builder->position_at_end($done);
        $current_block = $done;
    }

    # Lower a block with block-scoped RC cleanup.
    # Variables declared as `Any` inside the block are decref'd at block exit, not at function exit.  Early return,
    # last, or next from inside the block bypasses this cleanup; those paths rely on the function-scoped decref loop.
    method lower_block($block_ast) {
        my @saved_keys   = sort keys %$needs_rc;
        my $cleanup_base = scalar @$_try_cleanup_stack;
        $self->lower_block_body($block_ast);

        # Drop this block's saves even when the block terminates. A `return`/`last`/`next` already emitted its own
        # restore through `_emit_cleanup_chain`; leaving the entry behind would let a sibling branch restore a saving
        # whose alloca was never executed on that path.
        my @local_cleanups = $self->_take_local_cleanups($cleanup_base);
        my %saved;
        @saved{@saved_keys} = (1) x @saved_keys;
        my @to_clean;
        for my $name ( sort keys %$needs_rc ) {
            push @to_clean, $name unless exists $saved{$name};
        }
        return if $current_block->terminator;
        if (@to_clean) {
            my $decref_hb = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
            for my $name (@to_clean) {
                $self->_emit_rc_release( $name, $decref_hb );
                $self->_forget_rc($name);
            }
        }
        $self->_emit_local_cleanups( $block_ast->line, $block_ast->col, @local_cleanups );
    }

    # Remove and return the `local` restoration entries added after `$base`, innermost last. The caller decides which
    # control-flow paths emit them; a single source-level `local` may have both a normal and an exception path.
    method _take_local_cleanups($base) {
        my @indexes
            = grep { $_ >= $base && $_ < @$_try_cleanup_stack && ( $_try_cleanup_stack->[$_]->{kind} // '' ) eq 'local'; } 0 .. $#$_try_cleanup_stack;
        my @entries;
        for my $idx ( reverse @indexes ) {
            unshift @entries, splice @$_try_cleanup_stack, $idx, 1;
        }
        return @entries;
    }

    # Emit a chain of restoration blocks for the supplied entries. Each entry gets its own block so a restoration that
    # splits the current block cannot confuse the branch that follows it.
    method _emit_local_cleanups( $line, $col, @entries ) {
        for my $entry ( reverse @entries ) {
            my $block = $current_func->append_block( $self->unique_block_name('local_restore') );
            $builder->build_br( $block, $line, $col ) unless $current_block->terminator;
            $builder->position_at_end($block);
            $current_block = $block;
            $entry->{restore}->();
        }
        return;
    }

    # Run and drop the `local` restoration entries this scope added. Return/last/next paths run them through
    # `_emit_cleanup_chain` instead and terminate the block, so a terminated block only discards the entries.
    method _finish_block_local_cleanups( $base, $line, $col ) {
        my @entries = $self->_take_local_cleanups($base);
        return if $current_block && $current_block->terminator;
        $self->_emit_local_cleanups( $line, $col, @entries );
        return;
    }

    # Statement lowering
    method lower_statement($stmt) {
        return unless defined $stmt;
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::VarDecl') )     { return $self->lower_var_decl($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::ArrayDecl') )   { return $self->lower_array_decl($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Assign') )      { return $self->lower_assign($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::ListVarDecl') ) { return $self->lower_list_var_decl($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Return') )      { return $self->lower_return($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Throw') )       { return $self->lower_throw($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Exit') )        { return $self->lower_exit($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Warn') )        { return $self->lower_warn($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Die') )         { return $self->lower_die($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::TryCatch') )    { return $self->lower_trycatch($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Lock') )        { return $self->lower_lock($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Once') )        { return $self->lower_once($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Permit') )      { return $self->lower_permit($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::If') )          { return $self->lower_if($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::While') )       { return $self->lower_while($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::For') )         { return $self->lower_for($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Break') )       { return $self->lower_break($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Continue') )    { return $self->lower_continue($stmt); }
        if ( $stmt->isa('Brocken::Katsuro::AST::Stmt::Block') )       { return $self->lower_block($stmt); }

        if ( $stmt->isa('Brocken::Katsuro::AST::Expr::Call') ) {

            # An expression statement discards its result: an owned `Any` return is a reference nobody keeps.
            my $val = $self->lower_call_expr($stmt);
            $self->_release_owned_call_temp( $val, $stmt->line, $stmt->col );
            return;
        }
        if ( $stmt->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') ) { $self->lower_intrinsic($stmt); return; }

        # A bare `$x++` statement keeps no result, so an `Any` target steps its slot in place rather than materialising a
        # box that nobody would keep.
        if ( $stmt->isa('Brocken::Katsuro::AST::Expr::IncDec') ) {
            $self->lower_incdec( $stmt, 1 );
            return;
        }
        if ( $stmt->isa('Brocken::Katsuro::AST::Expr::Assign') ) {
            Carp::croak( "Assignment as expression not supported at " . $self->_loc($stmt) );
        }
        if ( $stmt->isa('Brocken::Katsuro::AST::Expr::BinOp') ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::UnOp')         ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::Var')          ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::Const')        ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::Paren')        ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::FieldAccess')  ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::ArrayIndex')   ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::ArraySlice')   ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::HashIndex')    ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::Exists')       ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::Defined')      ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::Delete')       ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::HashKeys')     ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::Each')         ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::Undef')        ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::UndefOp')      ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::ArrayOp')      ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::MethodCall')   ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::IndirectCall') ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::List')         ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::ListOp')       ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::Hash')         ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::Ternary')      ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::Match')        ||
            $stmt->isa('Brocken::Katsuro::AST::Expr::Substitution') ) {
            my $val = $self->lower_expression($stmt);

            # A bare method call as a statement has the same discarded-result shape as a call statement.
            $self->_release_owned_call_temp( $val, $stmt->line, $stmt->col );
            return;
        }
        Carp::croak( "Unknown statement type: " . ref($stmt) . " at " . $self->_loc($stmt) );
    }

    # Allocate a heap cell for a captured variable and return a CellRef naming it. The cell is a raw Immix block whose
    # payload sits at offset 0, so the returned reference reads and writes the payload with a plain load/store while
    # the cell itself outlives the frame. Cells are never released (see the runtime's `cell_alloc`).
    method _emit_cell_alloc( $payload_type, $line = 0, $col = 0 ) {
        my $hb  = $self->_hash_heap_base( $line, $col );
        my $fn  = $self->_reflect_runtime( 'cell_alloc', undef, $line, $col );
        my $ptr = $builder->build_call( $fn, [$hb], undef, $line, $col );
        return Brocken::Lindsay::IR::CellRef->new( type => Brocken::Lindsay::IR::Type::ptr(), name => $ptr->name, allocated_type => $payload_type );
    }

    # The IR type a captured variable's cell holds. A pointer-like value (`String`, a class, a raw `ptr`) stays a raw
    # pointer: boxing it would make `$self` unusable for field access and would round-trip a class through a tag-4 box
    # that a `String` also uses. A native scalar is boxed to `dynamic`, so a closure may assign it a value the declared
    # native type cannot hold without corrupting the cell. Every reader and writer of the cell derives the same type
    # from the declared name, so the declaring scope and every closure agree.
    method _cell_payload_type($type_name) {
        my $t = $self->type_from_name( $type_name // 'Any' );
        return $t if $t->kind eq 'ptr';
        return Brocken::Lindsay::IR::Type::dynamic();
    }

    # Load the isolate's state table from ICB.state_table, allocating and zeroing it on first use. The check lives at
    # each declaration instead of the entry prologue so an isolate worker (which never runs _BROCKEN_ENTRY) still gets
    # its own table: every isolate has its own ICB, and its freshly mapped memory starts with a null state_table field.
    #
    # The address is cached in a per-call stack slot rather than an SSA phi: the back ends have no phi lowering, and a
    # fresh load from the same slot on every path keeps the join trivial. Paths that find or create the table store its
    # address into the slot before branching to the shared ready block.
    method _emit_state_table_ptr( $line, $col ) {
        Carp::croak( "No state slots are declared at " . ( $line ? "line $line, col $col" : '' ) ) unless $state_slot_count;
        Carp::croak( "No state-table cache slot at " . ( $line   ? "line $line, col $col" : '' ) ) unless $state_table_slot;
        my $ptr_t      = Brocken::Lindsay::IR::Type::ptr();
        my $i64_t      = Brocken::Lindsay::IR::Type::i64();
        my $hb         = $self->_hash_heap_base( $line, $col );
        my $off        = Brocken::Lindsay::IR::Constant->new( type => $i64_t, value => Brocken::ICB::STATE_TABLE );
        my $table_addr = $builder->build_add( $hb, $off, undef, $line, $col );
        my $null       = Brocken::Lindsay::IR::Constant->new( type => $ptr_t, value => 0 );

        # A non-null cache means an earlier declaration in this very call already resolved the table.
        my $cached   = $builder->build_load( $ptr_t, $state_table_slot, undef, $line, $col );
        my $unseen   = $builder->build_icmp( 'eq', $cached, $null, undef, $line, $col );
        my $lookup_b = $current_func->append_block( $self->unique_block_name('state_table_lookup') );
        my $ready_b  = $current_func->append_block( $self->unique_block_name('state_table_ready') );
        $builder->build_cond_br( $unseen, $lookup_b, $ready_b, $line, $col );
        $builder->position_at_end($lookup_b);
        $current_block = $lookup_b;
        my $existing = $builder->build_load( $ptr_t, $table_addr, undef, $line, $col );
        my $missing  = $builder->build_icmp( 'eq', $existing, $null, undef, $line, $col );
        my $found_b  = $current_func->append_block( $self->unique_block_name('state_table_found') );
        my $alloc_b  = $current_func->append_block( $self->unique_block_name('state_table_alloc') );
        $builder->build_cond_br( $missing, $alloc_b, $found_b, $line, $col );
        $builder->position_at_end($found_b);
        $current_block = $found_b;
        $builder->build_store( $existing, $state_table_slot, $line, $col );
        $builder->build_br( $ready_b, $line, $col );
        $builder->position_at_end($alloc_b);
        $current_block = $alloc_b;
        my $bump = $functions->{'Brocken::Runtime::bump_alloc'} or
            Carp::croak("Runtime function bump_alloc not found while allocating state storage at line $line, col $col");
        my $size  = $self->_const_i64( 16 * $state_slot_count );
        my $table = $builder->build_call( $bump, [ $hb, $size ], undef, $line, $col );

        for my $slot ( sort { $a <=> $b } keys %$state_decls ) {
            my $guard = $builder->build_add( $table, $self->_const_i64( 16 * $slot ), undef, $line, $col );
            $builder->build_store( $self->_const_i64(0), $guard, $line, $col );
            my $value = $builder->build_add( $table, $self->_const_i64( 16 * $slot + 8 ), undef, $line, $col );
            my $type  = $self->type_from_name( $state_decls->{$slot}{type} );
            $builder->build_store( Brocken::Lindsay::IR::Constant->new( type => $type, value => 0 ), $value, $line, $col );
        }
        $builder->build_store( $table, $table_addr,       $line, $col );
        $builder->build_store( $table, $state_table_slot, $line, $col );
        $builder->build_br( $ready_b, $line, $col );
        $builder->position_at_end($ready_b);
        $current_block = $ready_b;
        return $builder->build_load( $ptr_t, $state_table_slot, undef, $line, $col );
    }

    # Allocate a 32-byte Brocken I/O descriptor and fill its four words. The first word is a leaf tag-4 box header, so
    # the collector already knows the object owns no references. The native fd is stored separately by the caller
    # (zero here, then overwritten for standard handles and `open`). The mode and error words are built by the caller;
    # a read handle packs its raw input-buffer pointer into the error word's upper bits so the mode word stays a plain
    # integer and the existing output IR shape is unchanged.
    method _emit_io_handle_skeleton( $mode_word, $error_word, $line, $col ) {
        my $hb   = $self->_hash_heap_base( $line, $col );
        my $bump = $functions->{'Brocken::Runtime::bump_alloc'} or
            Carp::croak("Runtime function bump_alloc not found while creating an I/O handle at line $line, col $col");
        $self->_emit_fuel_check( $line, $col );
        my $obj    = $builder->build_call( $bump, [ $hb, $self->_const_i64(32) ], undef, $line, $col );
        my $header = 1 | ( 4 << 16 ) | ( 4 << 24 );
        $builder->build_store( $self->_const_i64($header), $obj, $line, $col );
        $builder->build_store( $self->_const_i64(0),       $builder->build_add( $obj, $self->_const_i64(8),  undef, $line, $col ), $line, $col );
        $builder->build_store( $mode_word,                 $builder->build_add( $obj, $self->_const_i64(16), undef, $line, $col ), $line, $col );
        $builder->build_store( $error_word,                $builder->build_add( $obj, $self->_const_i64(24), undef, $line, $col ), $line, $col );
        return $obj;
    }

    method _emit_io_handle_object( $native, $mode_word, $error_word, $line, $col ) {
        my $obj = $self->_emit_io_handle_skeleton( $mode_word, $error_word, $line, $col );
        $builder->build_store( $native, $builder->build_add( $obj, $self->_const_i64(8), undef, $line, $col ), $line, $col );
        return $obj;
    }

    # The mode word stays a plain integer for every handle, preserving the output IR tests. Read-capable handles get a
    # raw side buffer allocated once with the descriptor; its pointer is shifted above the error byte, so the 32-byte
    # descriptor still has exactly four words and the error latch keeps its low bit.
    method _io_error_word( $mode_bits, $line, $col ) {
        return $self->_const_i64(0) unless $mode_bits & 1;
        my $state = $self->_emit_io_input_state( $line, $col );
        return $builder->build_shl( $state, $self->_const_i64($IO_STATE_SHIFT), undef, $line, $col );
    }

    # One malloc covers the state header and the read-ahead bytes. The buffer is raw rather than managed: the leaf
    # descriptor cannot be made to scan it, and a managed allocation could be collected while a handle still points at
    # it. `close` releases the whole block through the pointer stored in the descriptor's error word.
    method _emit_io_input_state( $line, $col ) {
        my $i64 = Brocken::Lindsay::IR::Type::i64();

        # The runtime helpers already import `malloc` with an i64 return, so keep that signature and widen the bits to
        # a pointer where the side record is addressed. The raw i64 is what gets packed into the error word.
        my $malloc = $self->_ensure_extern( 'malloc', $i64, [$i64] );
        $self->_emit_fuel_check( $line, $col );
        my $raw    = $builder->build_call( $malloc, [ $self->_const_i64( $IO_STATE_HEADER + $IO_BUFFER_SIZE ) ], undef, $line, $col );
        my $state  = $self->_io_raw_to_ptr( $raw, $line, $col );
        my $buffer = $builder->build_add( $state, $self->_const_i64($IO_STATE_HEADER), undef, $line, $col );
        $builder->build_store( $buffer, $state, $line, $col );
        $builder->build_store(
            $self->_const_i64($IO_BUFFER_SIZE),
            $builder->build_add( $state, $self->_const_i64(8), undef, $line, $col ),
            $line, $col
        );

        for my $offset ( 16, 24, 32 ) {
            $builder->build_store( $self->_const_i64(0), $builder->build_add( $state, $self->_const_i64($offset), undef, $line, $col ), $line, $col );
        }
        return $raw;
    }

    # Split the descriptor's error word back into the raw input-buffer pointer and the latched error bit.
    method _io_input_state_ptr( $handle, $line, $col ) {
        my $i64     = Brocken::Lindsay::IR::Type::i64();
        my $word    = $builder->build_load( $i64, $builder->build_add( $handle, $self->_const_i64(24), undef, $line, $col ), undef, $line, $col );
        my $shifted = $builder->build_and( $word, $self->_const_i64(-256), undef, $line, $col );
        my $raw     = $builder->build_lshr( $shifted, $self->_const_i64($IO_STATE_SHIFT), undef, $line, $col );
        return $self->_io_raw_to_ptr( $raw, $line, $col );
    }

    # Reinterpret the i64 malloc/word bits as a native pointer. The runtime helpers use the same alloca-and-reload
    # pattern because the IR has no ptrtoint/inttoptr op for these 64-bit targets; codegen moves the bits verbatim.
    method _io_raw_to_ptr( $raw, $line, $col ) {
        my $slot = $builder->build_alloca( Brocken::Lindsay::IR::Type::ptr(), $self->unique_value_name('%io_ptr.bits'), undef, $line, $col );
        $builder->build_store( $raw, $slot, $line, $col );
        return $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $slot, undef, $line, $col );
    }

    # Addresses of the five side-buffer fields. They are re-loaded on every use so branches and loops always see the
    # current values without needing phi nodes.
    method _io_input_fields( $state, $line, $col ) {
        return map { $builder->build_add( $state, $self->_const_i64($_), undef, $line, $col ) } ( 0, 8, 16, 24, 32 );
    }

    # Materialise a standard-handle singleton. The object is a 32-byte leaf box:
    #
    #   +0  header: RC 1, GC Leaf bit 2, tag 4 (ptr), aux 0 (no owned references)
    #   +8  fd
    #   +16 mode flags (1 = read, 2 = write)
    #   +24 error state (low byte 0 until an I/O operation fails; read handles pack their input buffer pointer above it)
    #
    # It lives in the isolate's state table, so every isolate owns its handles and the allocation guard makes repeated
    # uses of the same bareword share one object. Tag 4/aux 0 needs no new GC dispatch: the collector already treats it
    # as a boxed pointer with no children. This emits no functions, so the 307-function expectation is unchanged.
    method _emit_handle_ptr( $handle, $line, $col ) {
        my $layout = $IO_HANDLE_LAYOUT{$handle} or
            Carp::croak( "Brocken I/O: unknown standard handle '$handle' at " . ( $line ? "line $line, col $col" : '' ) );
        my $slot = $io_handle_slots->{$handle};
        Carp::croak( "Brocken I/O: no state slot for '$handle' at " . ( $line ? "line $line, col $col" : '' ) ) unless defined $slot;
        my $ptr_t     = Brocken::Lindsay::IR::Type::ptr();
        my $i64_t     = Brocken::Lindsay::IR::Type::i64();
        my $table     = $self->_emit_state_table_ptr( $line, $col );
        my $guard     = $builder->build_add( $table, $self->_const_i64( 16 * $slot ),     undef, $line, $col );
        my $value     = $builder->build_add( $table, $self->_const_i64( 16 * $slot + 8 ), undef, $line, $col );
        my $init_b    = $current_func->append_block( $self->unique_block_name('io_handle_init') );
        my $ready_b   = $current_func->append_block( $self->unique_block_name('io_handle_ready') );
        my $guard_val = $builder->build_load( $i64_t, $guard, undef, $line, $col );
        my $unseen    = $builder->build_icmp( 'eq', $guard_val, $self->_const_i64(0), undef, $line, $col );
        $builder->build_cond_br( $unseen, $init_b, $ready_b, $line, $col );
        $builder->position_at_end($init_b);
        $current_block = $init_b;
        my $obj = $self->_emit_io_handle_object(
            $self->_const_i64( $layout->{fd} ),
            $self->_const_i64( $layout->{mode} ),
            $self->_io_error_word( $layout->{mode}, $line, $col ),
            $line, $col
        );
        $builder->build_store( $obj,                 $value, $line, $col );
        $builder->build_store( $self->_const_i64(1), $guard, $line, $col );
        $builder->build_br( $ready_b, $line, $col );
        $builder->position_at_end($ready_b);
        $current_block = $ready_b;
        return $builder->build_load( $ptr_t, $value, undef, $line, $col );
    }

    # Address of the hidden state-table cell that holds the per-isolate match record pointer. The cell starts null;
    # `regex_match` allocates the record on the first match that needs it. A program that only reads match variables
    # gets a null record, which `match_var` renders as the empty string.
    method _emit_match_state_cell( $line, $col ) {
        Carp::croak( "Brocken match variables: no hidden state slot at " . ( $line ? "line $line, col $col" : '' ) ) unless defined $match_state_slot;
        my $table = $self->_emit_state_table_ptr( $line, $col );
        return $builder->build_add( $table, $self->_const_i64( 16 * $match_state_slot + 8 ), undef, $line, $col );
    }

    # Resolve a scalar name to a declared `our` slot. A bare name is qualified through the package in effect where the
    # reference was parsed; a fully-qualified name is looked up directly. Returns the canonical key or undef.
    method _global_key_for($name) {
        return $name if exists $global_slots->{$name};
        my $qualified = $self->_qualify( $name, $current_package );
        return $qualified if exists $global_slots->{$qualified};
        return undef;
    }

    # Bind an undeclared scalar reference to its package global's state-table cell. This is what lets a function read or
    # write `our $x` declared in another function: the collector knows every global before any body is lowered, and the
    # per-function state-table cache makes the cell address available without passing it explicitly.
    method _bind_global_symbol( $name, $line = 0, $col = 0 ) {
        return 1 if $symbols->{$name};
        my $key   = $self->_global_key_for($name) or return 0;
        my $slot  = $global_slots->{$key};
        my $decl  = $state_decls->{$slot} or return 0;
        my $table = $self->_emit_state_table_ptr( $line, $col );
        my $value = $builder->build_add( $table, $self->_const_i64( 16 * $slot + 8 ), undef, $line, $col );
        my $type  = eval { $self->type_from_name( $decl->{type} // 'Any' ) } // Brocken::Lindsay::IR::Type::dynamic();
        my $cell  = Brocken::Lindsay::IR::CellRef->new( type => Brocken::Lindsay::IR::Type::ptr(), name => $value->name, allocated_type => $type );
        $symbols->{$name}   = $cell;
        $symbols->{$key}    = $cell if $key ne $name;
        $state_var->{$name} = 1;
        $state_var->{$key}  = 1;
        $self->_note_rc($name) if $type->kind eq 'dynamic';
        return 1;
    }

    # Evaluate a state declaration's initializer and store it into its persistent value cell. Plain `=` arrives here
    # only on the first execution, when the cell is guaranteed to hold zero; `//=`/`||=` arrive here whenever the value
    # is absent/false, so a dynamic slot uses the owned-store path that releases the displaced box.
    method _emit_state_initial_value( $ast, $ir_type, $value, $op, $line, $col ) {
        if ( defined $ast->init ) {
            if ( defined $ast->type && $ast->type ne 'Any' && $self->is_class_type_name( $ast->type ) ) {
                $var_class->{ $ast->name } = $self->_resolve_class_ident( $ast->type );
            }
            if ( $ast->init->isa('Brocken::Katsuro::AST::Expr::MethodCall') &&
                $ast->init->method eq 'new' &&
                $ast->init->obj->isa('Brocken::Katsuro::AST::Expr::Ident') ) {
                $var_class->{ $ast->name } = $self->_resolve_class_ident( $ast->init->obj->name );
            }
            elsif ( my $owned_class = $self->_owned_class_call( $ast->init ) ) {
                $var_class->{ $ast->name } = $owned_class;
            }
            my $raw = $self->lower_expression( $ast->init );
            my $val = $self->maybe_convert_type( $raw, $ir_type, $line, $col, 1 );
            if ( $ir_type->kind ne 'dynamic' && $raw->type->kind eq 'dynamic' ) {
                $self->_emit_native_store_guard( $raw, $ir_type->kind, $ast->name, $ast->type, $line, $col );
            }
            if ( $op eq '=' ) {
                if ( $ir_type->kind eq 'dynamic' && $needs_rc->{ $ast->name } && !$self->_owned_call_result($val) ) {
                    $self->_build_incref( $val, $line, $col );
                }
                $builder->build_store( $val, $value, $line, $col );
            }
            elsif ( $ir_type->kind eq 'dynamic' && $needs_rc->{ $ast->name } ) {
                $self->_emit_owned_store( $val, $value, $ir_type, $line, $col );
            }
            else {
                $builder->build_store( $val, $value, $line, $col );
            }
            $self->_release_owned_call_temp( $raw, $line, $col ) if $ir_type->kind ne 'dynamic';
        }
        else {
            $builder->build_store( Brocken::Lindsay::IR::Constant->new( type => $ir_type, value => 0 ), $value, $line, $col );
        }
        return;
    }

    # Lower `local $global [= EXPR]`. Perl's `local` does not create a lexical: it saves the package global's current
    # value, writes the new one into the same cell so every caller sees it, and restores the saving when the enclosing
    # block is left. The global cell is the same state-table slot used by `our`, so a `local` in one function is visible
    # to every other function and closure. A boxed value gets its own reference in the hidden saving; the restore
    # transfers that reference back into the cell instead of taking a second one.
    #
    # Same-frame exits are covered by the cleanup chain. A hidden per-function landing also covers exceptions that
    # unwind out of this frame; it checks the active flag below so a save that was never executed is left alone.
    method lower_local_decl($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        Carp::croak( "'local' currently supports scalar variables only at " . $self->_loc($ast) )            if $ast->sigil ne '$';
        Carp::croak( "postfix modifiers on 'local' declarations are not supported at " . $self->_loc($ast) ) if $ast->postfix;
        Carp::croak( "compound initializer operators on 'local' are not supported at " . $self->_loc($ast) )
            if defined $ast->init_op && $ast->init_op ne '=';
        for my $a ( $ast->attrs->@* ) {
            Carp::croak( "Variable attribute ':" . $a->{name} . "' is not supported on 'local' at " . $self->_loc($ast) );
        }
        my $key = $self->_global_key_for( $ast->name ) or
            Carp::croak( "'local \$" . $ast->name . "' requires a declared 'our' package global at " . $self->_loc($ast) );
        my $slot           = $global_slots->{$key};
        my $decl           = $state_decls->{$slot} or Carp::croak( "Unknown package slot for '\$$key' at " . $self->_loc($ast) );
        my $decl_type_name = $decl->{type} // 'Any';
        if ( defined $ast->type && $ast->type ne 'Any' && $ast->type ne $decl_type_name ) {
            Carp::croak(
                "'local \$" . $ast->name . "' is declared '" . $ast->type . "' but the package global is '$decl_type_name' at " . $self->_loc($ast) );
        }
        my $type  = eval { $self->type_from_name($decl_type_name) } // Brocken::Lindsay::IR::Type::dynamic();
        my $table = $self->_emit_state_table_ptr( $line, $col );
        my $value = $builder->build_add( $table, $self->_const_i64( 16 * $slot + 8 ), undef, $line, $col );
        my $cell  = Brocken::Lindsay::IR::CellRef->new( type => Brocken::Lindsay::IR::Type::ptr(), name => $value->name, allocated_type => $type );
        if ( my $existing = $symbols->{ $ast->name } ) {
            my $same_global = ref($existing) && $existing->isa('Brocken::Lindsay::IR::CellRef') && !$captured_cell->{ $ast->name };
            Carp::croak( "Cannot localize lexical variable '\$" . $ast->name . "' at " . $self->_loc($ast) ) unless $same_global;
        }
        $symbols->{ $ast->name }   = $cell;
        $symbols->{$key}           = $cell;
        $state_var->{ $ast->name } = 1;
        $state_var->{$key}         = 1;
        $self->_note_rc( $ast->name ) if $type->kind eq 'dynamic';
        my $saved = $builder->build_alloca( $type, $self->unique_value_name( '%local.' . $ast->name . '.saved' ), undef, $line, $col );
        my $old   = $builder->build_load( $type, $cell, undef, $line, $col );
        $self->_build_incref( $old, $line, $col ) if $type->kind eq 'dynamic';
        $builder->build_store( $old, $saved, $line, $col );
        my $flag = $_local_active_flags->{ refaddr($ast) };

        if ($flag) {
            $builder->build_store( Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 ), $flag, $line, $col );
        }

        # Register the restoration before evaluating the initializer: a throw from the initializer must still put the
        # saved value back when this frame's try/catch unwinds. The same record feeds the hidden cross-frame landing.
        my $restore = sub { $self->_emit_local_restore( $cell, $saved, $type, $line, $col, $flag ) };
        push $_local_unwind_records->@*,
            { cell => $cell, saved => $saved, type => $type, line => $line, col => $col, flag => $flag, restore => $restore };
        push $_try_cleanup_stack->@*, { kind => 'local', line => $line, col => $col, restore => $restore };
        if ( defined $ast->init ) {
            my $raw = $self->lower_expression( $ast->init );
            my $val = $self->maybe_convert_type( $raw, $type, $line, $col, 1 );
            if ( $type->kind eq 'dynamic' ) {
                $self->_emit_owned_store( $val, $cell, $type, $line, $col );
            }
            else {
                $self->_emit_native_store_guard( $raw, $type->kind, $ast->name, $decl_type_name, $line, $col ) if $raw->type->kind eq 'dynamic';
                $builder->build_store( $val, $cell, $line, $col );
            }
        }
        else {
            my $zero = Brocken::Lindsay::IR::Constant->new( type => $type, value => 0 );
            if ( $type->kind eq 'dynamic' ) {
                $self->_emit_owned_store( $zero, $cell, $type, $line, $col );
            }
            else {
                $builder->build_store( $zero, $cell, $line, $col );
            }
        }
        return;
    }

    # Restore one saved package-global value. A dynamic saving already owns one reference: the cell takes that reference
    # over, so only the displaced value is released here. Taking a fresh reference for the saved value would leak it.
    # The active flag is cleared after a real restore, so a hidden unwind landing and a same-frame cleanup chain cannot
    # restore the same saving twice. A zero flag also skips saves that a throw reached before their declaration ran.
    method _emit_local_restore( $cell, $saved, $type, $line, $col, $flag = undef ) {
        my $active_block;
        my $done_block;
        if ($flag) {
            my $active = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $flag, undef, $line, $col );
            my $zero   = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
            my $live   = $builder->build_icmp( 'ne', $active, $zero, undef, $line, $col );
            $active_block = $current_func->append_block( $self->unique_block_name('local_restore_active') );
            $done_block   = $current_func->append_block( $self->unique_block_name('local_restore_done') );
            $builder->build_cond_br( $live, $active_block, $done_block, $line, $col );
            $builder->position_at_end($active_block);
            $current_block = $active_block;
        }
        my $saved_val = $builder->build_load( $type, $saved, undef, $line, $col );
        if ( $type->kind eq 'dynamic' ) {
            my $current = $builder->build_load( $type, $cell, undef, $line, $col );
            $builder->build_store( $saved_val, $cell, $line, $col );
            my $hb
                = $symbols->{'__heap_base'} ?
                $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col ) :
                undef;
            $builder->build_decref( $current, $line, $col, $hb ) if $hb;
            $builder->build_decref( $current, $line, $col ) unless $hb;
        }
        else {
            $builder->build_store( $saved_val, $cell, $line, $col );
        }
        if ($flag) {
            $builder->build_store( Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 ), $flag, $line, $col );
            $builder->build_br( $done_block, $line, $col ) unless $current_block->terminator;
            $builder->position_at_end($done_block);
            $current_block = $done_block;
        }
        return;
    }

    # Lower a persistent scalar declaration: `state TYPE $x [op EXPR]` or `our TYPE $x [op EXPR]`. Each declaration owns
    # one 16-byte cell in the isolate's state table: an i64 "initialized" guard at offset 0 and the typed value at
    # offset 8. The value slot is a CellRef so ordinary loads, stores, field access and owned `Any` assignment all use
    # the same paths as a local. An `our` cell is keyed by its qualified package name, so every declaration of the same
    # global (and every bare reference resolved through the global fallback) shares the one slot.
    #
    # A plain `=` initializer runs exactly once per isolate, even inside loops and recursive calls. The `//=` and `||=`
    # spellings keep the condition observable on every execution: the initializer is evaluated and stored only when the
    # persistent value is absent/false, so a later call can refill a state variable that was reset to zero.
    method lower_state_decl($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $slot = $ast->state_slot;
        Carp::croak( "A state declaration has no slot at " . $self->_loc($ast) ) unless defined $slot;
        Carp::croak( "Unknown state slot $slot at " . $self->_loc($ast) )        unless $state_decls->{$slot};
        for my $a ( $ast->attrs->@* ) {
            Carp::croak( "Unknown variable attribute ':" . $a->{name} . "' at " . $self->_loc($ast) ) unless $a->{name} eq 'weak';
        }
        my $is_weak = $self->has_attr( $ast->attrs, 'weak' ) ? 1 : 0;
        $weak_var->{ $ast->name } = 1 if $is_weak;
        my $op       = $ast->init_op // '=';
        my $promoted = $promote_any->{ $ast->name } ? 1 : 0;
        if ($promoted) {
            warn sprintf( "Brocken: '%s' is declared '%s' but is assigned a value that type cannot hold; promoting it to Any at %s\n",
                $ast->name, $ast->type, $self->_loc($ast) );
        }
        my $ir_type = $promoted ? Brocken::Lindsay::IR::Type::dynamic() : $self->type_from_name( $ast->type );

        # A state variable captured by a closure is read and written through the same CellRef the closure receives in
        # its environment, so its payload must match a captured local's: native scalars are boxed, pointers stay raw.
        if ( $ast->sigil eq '$' && $captured_cell->{ $ast->name } ) {
            $ir_type = $self->_cell_payload_type( $ast->type );
        }
        my $table = $self->_emit_state_table_ptr( $line, $col );
        my $guard = $builder->build_add( $table, $self->_const_i64( 16 * $slot ),     undef, $line, $col );
        my $value = $builder->build_add( $table, $self->_const_i64( 16 * $slot + 8 ), undef, $line, $col );
        my $cell  = Brocken::Lindsay::IR::CellRef->new( type => Brocken::Lindsay::IR::Type::ptr(), name => $value->name, allocated_type => $ir_type );
        $symbols->{ $ast->name } = $cell;
        if ( $state_decls->{$slot}{global_key} ) {
            my $key = $state_decls->{$slot}{global_key};
            $symbols->{$key}   = $cell if $key ne $ast->name;
            $state_var->{$key} = 1;
        }
        $state_var->{ $ast->name } = 1;
        $self->_note_rc( $ast->name ) if $ir_type->kind eq 'dynamic' && !$is_weak;
        $self->_lower_conditional_init(
            $ast,
            sub {
                my $init_b  = $current_func->append_block( $self->unique_block_name('state_init') );
                my $ready_b = $current_func->append_block( $self->unique_block_name('state_ready') );
                if ( $op eq '=' ) {
                    my $guard_val = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $guard, undef, $line, $col );
                    my $is_init   = $builder->build_icmp( 'ne', $guard_val, $self->_const_i64(0), undef, $line, $col );
                    $builder->build_cond_br( $is_init, $ready_b, $init_b, $line, $col );
                }
                else {
                    my $existing = $builder->build_load( $ir_type, $value, undef, $line, $col );
                    my $should   = $self->_orassign_should_store( $existing, $ir_type, $op, $line, $col );
                    $builder->build_cond_br( $should, $init_b, $ready_b, $line, $col );
                }
                $builder->position_at_end($init_b);
                $current_block = $init_b;
                $self->_emit_state_initial_value( $ast, $ir_type, $value, $op, $line, $col );
                $builder->position_at_end($current_block) if $builder->insert_block != $current_block;
                $builder->build_br( $ready_b, $line, $col );
                $builder->position_at_end($ready_b);
                $current_block = $ready_b;
                $builder->build_store( $self->_const_i64(1), $guard, $line, $col );
                return;
            }
        );
        return;
    }

    method lower_var_decl($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        return $self->_lower_hash_decl($ast) if $ast->sigil eq '%';
        return $self->lower_local_decl($ast) if ( $ast->storage // 'my' ) eq 'local';
        return $self->lower_state_decl($ast) if ( $ast->storage // 'my' ) eq 'state' || ( $ast->storage // 'my' ) eq 'our';

        # A native variable the promotion scan found to be handed a value its kind cannot hold is stored as a boxed
        # `Any` instead, so the value survives the assignment (see `_scan_promotions`). The warning names the
        # declaration; the offending assignment may be later in the body, but the promotion is what makes the
        # difference.
        my $promoted = $promote_any->{ $ast->name } ? 1 : 0;
        if ($promoted) {
            warn sprintf( "Brocken: '%s' is declared '%s' but is assigned a value that type cannot hold; promoting it to Any at %s\n",
                $ast->name, $ast->type, $self->_loc($ast) );
        }
        my $captured = ( $ast->sigil eq '$' && $captured_cell->{ $ast->name } ) ? 1 : 0;

        # A captured scalar lives in a heap cell whose payload type is derived from the declared name (see
        # `_cell_payload_type`): a pointer stays a pointer, a native scalar is boxed so a closure may assign it any
        # value without corrupting the cell.
        my $ir_type = $promoted ? Brocken::Lindsay::IR::Type::dynamic() : $self->type_from_name( $ast->type );
        $ir_type = $self->_cell_payload_type( $ast->type ) if $captured;
        my $alloca;

        # A scalar some nested anonymous sub closes over is stored in a heap cell rather than a stack slot, so the
        # storage outlives this frame and every closure shares the same value. The cell payload is at offset 0, so the
        # rest of this method stores into it exactly as it would an alloca.
        if ($captured) {
            $alloca = $self->_emit_cell_alloc( $ir_type, $line, $col );
        }
        else {
            $alloca = $builder->build_alloca( $ir_type, $self->unique_value_name( '%' . $ast->name . '.addr' ), undef, $line, $col, $ast->name,
                $ast->type );
        }
        $symbols->{ $ast->name }      = $alloca;
        $source_types->{ $ast->name } = $ast->type // 'Any';
        my $thread_key = refaddr($alloca);
        delete $_thread_consumers->{$thread_key};
        $self->_thread_clear_alias_group($thread_key);
        my $init_ast = $ast->init;
        if ( $init_ast &&
            $init_ast->isa('Brocken::Katsuro::AST::Expr::Var') &&
            ( $source_types->{ $init_ast->name } // '' ) eq 'thread' &&
            $symbols->{ $init_ast->name } ) {
            $self->_thread_alias_handles( $thread_key, refaddr( $symbols->{ $init_ast->name } ) );
        }
        $self->_note_regex_descriptor_slot( $ast->name, $ast->postfix ? undef : $ast->init, $alloca );
        for my $a ( $ast->attrs->@* ) {
            Carp::croak( "Unknown variable attribute ':" . $a->{name} . "' at " . $self->_loc($ast) ) unless $a->{name} eq 'weak';
        }
        my $is_weak = $self->has_attr( $ast->attrs, 'weak' ) ? 1 : 0;
        $weak_var->{ $ast->name } = 1 if $is_weak;
        if ( ( $ast->type eq 'Any' || $promoted || ( $captured && $ir_type->kind eq 'dynamic' ) ) && !$is_weak ) {
            $self->_note_rc( $ast->name );
        }
        if ( ( !defined $ast->init || $ast->postfix ) && ( $ir_type->kind eq 'dynamic' || $ir_type->kind eq 'ptr' || $ast->postfix ) ) {

            # A pointer-shaped slot starts out null, mirroring the Any box. That is what lets `//=`, `||=`, and the `//`
            # operator see an uninitialized `String` (or other ptr) as "undefined" instead of the garbage the fresh
            # stack slot happened to hold. A postfix modifier also zeroes native slots: the name is bound whether or
            # not the condition holds, so the skipped path must leave a deterministic value behind.
            my $zero = Brocken::Lindsay::IR::Constant->new( type => $ir_type, value => 0 );
            $builder->build_store( $zero, $alloca, $line, $col );
        }
        $self->_lower_conditional_init(
            $ast,
            sub {
                return unless defined $ast->init;
                my $fresh_class;

                # A local declared with a class type names that class (a non-owning raw pointer unless the initialiser
                # is a fresh construction), so later field/method access on it resolves.
                if ( defined $ast->type && $ast->type ne 'Any' && $self->is_class_type_name( $ast->type ) ) {
                    $var_class->{ $ast->name } = $self->_resolve_class_ident( $ast->type );
                }
                if ( $ast->init->isa('Brocken::Katsuro::AST::Expr::MethodCall') &&
                    $ast->init->method eq 'new' &&
                    $ast->init->obj->isa('Brocken::Katsuro::AST::Expr::Ident') ) {
                    $var_class->{ $ast->name } = $self->_resolve_class_ident( $ast->init->obj->name );
                    $fresh_class = $var_class->{ $ast->name } if $ir_type->kind eq 'ptr';
                }
                elsif ( my $owned_class = $self->_owned_class_call( $ast->init ) ) {

                    # A call the callee classified as handing back an owned instance transfers the reference its
                    # constructor already wrote, exactly like an inlined `Class->new`: record the class so later
                    # field/method access on the local resolves, and let the scope-exit release finalize it.
                    $var_class->{ $ast->name } = $owned_class;
                    $fresh_class = $owned_class if $ir_type->kind eq 'ptr' || $owned_class eq '__BrockenFiberRecord';
                }
                elsif ( $ast->init->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && $ast->init->name eq 'fiber_create' ) {

                    # The record is already a class instance even though its IR value is presented as `Any`, so an
                    # untyped local still owns it and must release it through the hidden class destructor.
                    $var_class->{ $ast->name } = '__BrockenFiberRecord';
                    $fresh_class = '__BrockenFiberRecord';
                }
                elsif ( $ast->init->isa('Brocken::Katsuro::AST::Expr::FieldAccess') ) {

                    # Reading a class-typed field borrows the instance the field owns; record the class so a chained
                    # method call or a further field access resolves, but take no ownership of the borrow.
                    my $field_class = eval { $self->_expr_class( $ast->init ) };
                    $var_class->{ $ast->name } = $field_class if defined $field_class;
                }
                my $raw_val = $self->lower_expression( $ast->init );
                $self->_shared_require_unmanaged( $ast->init, $raw_val ) if $self->_is_shared_source_type( $ast->type // '' );
                my $val = $self->maybe_convert_type( $raw_val, $ir_type, $line, $col, 1 );

                # A native slot handed a value whose static type is unknown (`Any`, a call, an element read) keeps its
                # fast unboxed storage; if the box turns out to hold something the slot cannot represent, warn at
                # runtime rather than silently truncating it (see `_emit_native_store_guard`).
                if ( $ir_type->kind ne 'dynamic' && $raw_val->type->kind eq 'dynamic' ) {
                    $self->_emit_native_store_guard( $raw_val, $ir_type->kind, $ast->name, $ast->type, $line, $col );
                }

                # A fresh instance already carries the reference the slot needs -- the constructor wrote a refcount of 1.
                # Track the local for release at scope exit only when nothing can reach it another way (the escape scan
                # above leaves it off the escaped set); otherwise it stays owned, which leaks rather than dangles. A
                # `:weak` local never takes that reference, so it is stored plainly and left untracked.
                if ( $fresh_class && !$class_escaped->{ $ast->name } && !$is_weak ) {
                    $self->_note_class( $ast->name, $fresh_class );
                    $builder->build_store( $val, $alloca, $line, $col );
                }
                else {
                    # An owned dynamic call result already carries the reference the slot needs (F13); take a second one
                    # only for values that arrive borrowed (a local, a parameter, a fresh box). A `:weak` slot owns nothing
                    # and so never takes a reference.
                    if ( $needs_rc->{ $ast->name } && !$self->_owned_call_result($val) ) {
                        $self->_build_incref( $val, $line, $col );
                    }
                    $builder->build_store( $val, $alloca, $line, $col );
                }

                # An owned call result converted into a non-dynamic slot was unboxed, so the box itself is not stored
                # anywhere; drop its reference. A dynamic slot keeps the box (it consumed the reference above).
                if ( $ir_type->kind ne 'dynamic' ) {
                    $self->_release_owned_call_temp( $raw_val, $line, $col );
                }
                $ref_info->{ $ast->name } = $ast->init if $ast->init->isa('Brocken::Katsuro::AST::Expr::Ref');
                $ref_info->{ $ast->name } = $ref_info->{ $ast->init->name }
                    if $ast->init->isa('Brocken::Katsuro::AST::Expr::Var') && $ast->init->sigil eq '$' && $ref_info->{ $ast->init->name };
                return;
            }
        );
        return;
    }

    # Store a dynamic (`Any`) value into an owned slot, taking a reference to the new value and releasing whatever the
    # slot held before. The displaced value is loaded and decref'd, so the slot must already hold a valid pointer --
    # null or a live box; fresh storage is nulled when it is created. Only dynamic slots are RC-tracked: native and
    # plain-pointer slots must use a plain store. `$heap_base`, when given, is an IR value to use for the decref (the
    # auto-generated accessors have no `__heap_base` symbol, so they pass their own parameter).
    method _emit_owned_store( $val, $addr, $ir_type, $line, $col, $heap_base = undef ) {
        my $old = $builder->build_load( $ir_type, $addr, undef, $line, $col );

        # A dynamic call result already carries an owned reference (F13); the slot consumes it rather than taking a
        # second one. Anything else -- a borrowed argument, an owned local, a fresh box -- needs its own reference.
        $self->_build_incref( $val, $line, $col ) unless $self->_owned_call_result($val);
        $builder->build_store( $val, $addr, $line, $col );
        my $hb = $heap_base;
        if ( !defined $hb && $symbols->{'__heap_base'} ) {
            $hb = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
        }
        $builder->build_decref( $old, $line, $col, $hb );
    }

    # Store an instance pointer into an owned class-typed field/slot: take a reference to the new instance (unless the
    # value already carries one, F13), store it, and release whatever the slot held before through the old instance's
    # own destructor. Mirrors `_emit_owned_store`, but the release is an obj release rather than a plain decref.
    # `$consumes` is set when the RHS already hands over an owned instance (a fresh `Class->new` or a call classified
    # as class-return-owned): the slot consumes that reference rather than taking a second one.
    method _emit_class_owned_store( $val, $addr, $old_class, $line, $col, $heap_base = undef, $consumes = 0 ) {
        my $old = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $addr, undef, $line, $col );
        $self->_build_incref( $val, $line, $col ) unless $consumes;
        $builder->build_store( $val, $addr, $line, $col );
        my $hb = $heap_base;
        if ( !defined $hb && $symbols->{'__heap_base'} ) {
            $hb = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
        }
        $self->_emit_obj_release( $old, $old_class, $hb ) if $old_class;
    }

    # Whether `$expr` hands over an owned class instance that an owned slot may consume: a fresh `Class->new`, or a
    # call the callee classified as class-return-owned. Everything else is a borrow the slot must incref.
    method _rhs_is_owned_instance($expr) {
        return 1 if $self->_is_fresh_construction($expr);
        return 1 if $self->_owned_class_call($expr);
        return 0;
    }

    # Store a constructor-supplied or default value into a field slot, honouring the field's ownership kind: a
    # dynamic (`Any`) field is a boxed owned store, a class-typed field is an instance owned store, and anything else
    # (native or plain pointer) is a plain store. The conversion unboxes an `Any` value bound for a class/ptr field.
    method _emit_field_value_store( $val, $field_ptr, $fd, $line, $col, $expr = undef ) {
        my $ir_type = $fd->{ir_type};
        if ( $fd->{field_class} && !$fd->{weak} ) {
            my $v        = $self->maybe_convert_type( $val, $ir_type, $line, $col, 1 );
            my $consumes = $expr ? $self->_rhs_is_owned_instance($expr) : 0;
            $self->_emit_class_owned_store( $v, $field_ptr, $fd->{field_class}, $line, $col, undef, $consumes );
        }
        elsif ( $ir_type->kind eq 'dynamic' && !$fd->{weak} ) {
            my $v = $self->maybe_convert_type( $val, $ir_type, $line, $col, 1 );
            $self->_emit_owned_store( $v, $field_ptr, $ir_type, $line, $col );
        }
        else {
            my $v = $self->maybe_convert_type( $val, $ir_type, $line, $col );
            $builder->build_store( $v, $field_ptr, $line, $col );
        }
        return;
    }

    # `//=`/`||=` on a dynamic (`Any`) slot is an owned store, but only when the slot is absent: a `select` cannot
    # express "incref the replacement only if it is chosen", so emit a real branch. When the slot is absent (null) the
    # RHS is stored through `_emit_owned_store`, which takes a reference to it and releases the null it displaces;
    # otherwise the slot keeps the box it already owns and no reference changes.
    method _emit_conditional_owned_store( $val, $addr, $ir_type, $line, $col, $op = '//=' ) {
        my $existing    = $builder->build_load( $ir_type, $addr, undef, $line, $col );
        my $is_absent   = $self->_orassign_should_store( $existing, $ir_type, $op, $line, $col );
        my $func        = $current_func;
        my $store_block = $func->append_block( $self->unique_block_name('rc_orassign') );
        my $merge_block = $func->append_block( $self->unique_block_name('rc_orassign_end') );
        $builder->position_at_end($current_block);
        $builder->build_cond_br( $is_absent, $store_block, $merge_block, $line, $col );
        $builder->position_at_end($store_block);
        $current_block = $store_block;
        $self->_emit_owned_store( $val, $addr, $ir_type, $line, $col );
        $builder->build_br( $merge_block, $line, $col );
        $builder->position_at_end($merge_block);
        $current_block = $merge_block;
    }

    # The branch condition shared by the two `//=`/`||=` dynamic-store paths. `//=` stores only into an undefined
    # (null) slot. `||=` stores into a slot that is false, so for a dynamic slot it is Perl truthiness -- a box
    # holding `0`, `0.0`, `""`, or `"0"` is replaced, not just a null box.
    method _orassign_should_store( $existing, $ir_type, $op, $line, $col ) {
        if ( $op eq '||=' && $ir_type->kind eq 'dynamic' ) {
            my $fn   = $functions->{'Brocken::Runtime::is_truthy'} or Carp::croak("Runtime function is_truthy not found at line $line, col $col");
            my $t    = $builder->build_call( $fn, [$existing], undef, $line, $col );
            my $zero = Brocken::Lindsay::IR::Constant->new( type => $t->type, value => 0 );
            return $builder->build_icmp( 'eq', $t, $zero, undef, $line, $col );
        }
        my $zero = Brocken::Lindsay::IR::Constant->new( type => $ir_type, value => 0 );
        return $builder->build_icmp( 'eq', $existing, $zero, undef, $line, $col );
    }

    # `//=`/`||=` on a borrowed `Any` parameter slot. The slot may end up keeping the caller's borrowed box, so it
    # cannot be released at exit without a matching reference: increment whichever value the test chooses (a no-op
    # balance for the borrowed box, a real reference for a freshly stored one) and store it; the caller promotes the
    # slot to owned afterwards, so the exit cleanup releases exactly the reference taken here.
    method _emit_conditional_borrowed_store( $val, $addr, $ir_type, $line, $col, $op = '//=' ) {
        my $existing  = $builder->build_load( $ir_type, $addr, undef, $line, $col );
        my $is_absent = $self->_orassign_should_store( $existing, $ir_type, $op, $line, $col );
        if ( $self->_owned_call_result($val) ) {

            # The RHS is a call result that already owns a reference, so the two outcomes need different references:
            # storing it consumes that reference, while keeping the slot's borrowed box needs a fresh one. A select
            # cannot express that, so branch.
            my $func        = $current_func;
            my $store_block = $func->append_block( $self->unique_block_name('rc_borrow_store') );
            my $keep_block  = $func->append_block( $self->unique_block_name('rc_borrow_keep') );
            my $merge_block = $func->append_block( $self->unique_block_name('rc_borrow_end') );
            $builder->position_at_end($current_block);
            $builder->build_cond_br( $is_absent, $store_block, $keep_block, $line, $col );
            $builder->position_at_end($store_block);
            $current_block = $store_block;
            $builder->build_store( $val, $addr, $line, $col );
            $builder->build_br( $merge_block, $line, $col );
            $builder->position_at_end($keep_block);
            $current_block = $keep_block;
            $self->_build_incref( $existing, $line, $col );
            $builder->build_br( $merge_block, $line, $col );
            $builder->position_at_end($merge_block);
            $current_block = $merge_block;
            return;
        }
        my $chosen = $builder->build_select( $is_absent, $val, $existing, undef, $line, $col );
        $self->_build_incref( $chosen, $line, $col );
        $builder->build_store( $chosen, $addr, $line, $col );
    }

    method lower_assign($ast) {
        my $target = $ast->target;
        my ( $line, $col ) = ( $ast->line, $ast->col );

        # A reference carries the pointee's static shape (element type, kind) on its AST node, so record which Ref a
        # `$` variable holds; a later postderef on that variable reads it back to interpret the raw pointer.
        $ref_info->{ $target->name } = $ast->expr
            if $ast->op eq '='                                  &&
            $ast->expr->isa('Brocken::Katsuro::AST::Expr::Ref') &&
            $target->isa('Brocken::Katsuro::AST::Expr::Var')    &&
            $target->sigil eq '$';
        $ref_info->{ $target->name } = $ref_info->{ $ast->expr->name }
            if $ast->op eq '='                                  &&
            $ast->expr->isa('Brocken::Katsuro::AST::Expr::Var') &&
            $ast->expr->sigil eq '$'                            &&
            $ref_info->{ $ast->expr->name }                     &&
            $target->isa('Brocken::Katsuro::AST::Expr::Var')    &&
            $target->sigil eq '$';

        # `@a[...] = ...` is an array slice store. A one-element subscript is the element `$a[i]`, so it reuses the
        # ordinary element assignment below (which also carries `+=`, `||=`, ...); a genuine slice takes its values in
        # order and supports only a plain `=`.
        if ( $target->isa('Brocken::Katsuro::AST::Expr::ArraySlice') ) {
            my $elem = $self->_array_slice_single_index($target);
            if ($elem) { $target = $elem; }
            else       { return $self->_lower_array_slice_store( $target, $ast->expr, $line, $col, $ast->op ); }
        }
        return $self->_lower_hash_store( $target, $ast->expr, $line, $col, $ast->op )       if $target->isa('Brocken::Katsuro::AST::Expr::HashIndex');
        return $self->_lower_hash_slice_store( $target, $ast->expr, $line, $col, $ast->op ) if $target->isa('Brocken::Katsuro::AST::Expr::HashSlice');

        # `%h = %g` / `%h = (%h, %g)` / `%h = (%g, a => 1)`: whole-table assignment. These are copies, not aliases:
        # the sources are merged, in order, into a fresh table that replaces the slot's old one. Only a plain `=` on a
        # local hash variable is intercepted; every other target shape keeps the generic store path below.
        if ( $ast->op eq '=' && $target->isa('Brocken::Katsuro::AST::Expr::Var') && $target->sigil eq '%' && $hash_var->{ $target->name } ) {
            return if $self->_lower_hash_assign( $target, $ast->expr, $line, $col );
        }
        if ( $target->isa('Brocken::Katsuro::AST::Expr::Var') &&
            $ast->expr->isa('Brocken::Katsuro::AST::Expr::MethodCall') &&
            $ast->expr->method eq 'new' &&
            $ast->expr->obj->isa('Brocken::Katsuro::AST::Expr::Ident') ) {
            $var_class->{ $target->name } = $self->_resolve_class_ident( $ast->expr->obj->name );
        }
        elsif ( $target->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            my $owned_class = $self->_owned_class_call( $ast->expr );
            $var_class->{ $target->name } = $owned_class if $owned_class;
        }

        # Address evaluation executed exactly ONCE
        my $addr;
        my $stored_type;
        my $is_field_target = 0;
        my $is_weak_field   = 0;
        my $field_rec;
        if ( $target->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            my $key = $target->sigil eq '@' ? '@' . $target->name : $target->name;
            $self->_bind_global_symbol( $target->name, $line, $col ) if $target->sigil eq '$';
            $addr = $symbols->{$key};
            Carp::croak( "Undefined variable '" . $target->name . "' at " . $self->_loc($target) ) unless $addr;
            if ( $addr->isa('Brocken::Lindsay::IR::Instruction::GetElementPtr') && $current_class ) {
                my $cd      = $classes->{$current_class};
                my ($field) = $cd ? grep { $_->{name} eq $target->name } $cd->{own_fields}->@* : ();
                $stored_type     = $field ? $field->{ir_type} : Brocken::Lindsay::IR::Type::i64();
                $is_field_target = 1;
                $is_weak_field   = 1 if $field && $field->{weak};
                $field_rec       = $field;
            }
            else {
                $stored_type = $addr->allocated_type;
            }
        }
        elsif ( $target->isa('Brocken::Katsuro::AST::Expr::FieldAccess') ) {
            $addr = $self->lower_field_addr($target);
            my $cls     = $self->resolve_class_name($target);
            my $cd      = $classes->{$cls};
            my ($field) = grep { $_->{name} eq $target->field } $cd->{own_fields}->@*;
            Carp::croak( "Unknown field '" . $target->field . "' in class '" . $cls . "' at " . $self->_loc($target) ) unless $field;
            $stored_type     = $field->{ir_type};
            $is_field_target = 1;
            $is_weak_field   = 1 if $field->{weak};
            $field_rec       = $field;
        }
        elsif ( $target->isa('Brocken::Katsuro::AST::Expr::ArrayIndex') ) {
            $addr        = $self->lower_array_addr($target);
            $stored_type = $addr->base_type;
        }
        elsif ( $target->isa('Brocken::Katsuro::AST::Expr::PostDeref') ) {
            my $meta = $self->_ref_meta_for($target);
            my $ptr  = $self->lower_expression( $target->operand );
            if ( $target->form eq '$*' ) {
                Carp::croak( "Only a scalar reference supports ->\$* at " . $self->_loc($target) ) unless $meta->{sigil} eq '$';
                $addr        = $ptr;
                $stored_type = $meta->{ir_type};
            }
            elsif ( $target->form eq '@[]' ) {
                Carp::croak( "Only an array reference supports ->\@[] at " . $self->_loc($target) ) unless $meta->{sigil} eq '@';
                my $indices = $self->_postderef_index_values( $target, $meta, $line, $col );
                Carp::croak( "A postderef slice store takes one index at " . $self->_loc($target) ) unless @$indices == 1;
                $addr        = $builder->build_gep( $meta->{elem_type}, $ptr, [ $indices->[0] ], undef, $line, $col );
                $stored_type = $meta->{elem_type};
            }
            else {
                Carp::croak( "Unsupported assignment target at " . $self->_loc($target) );
            }
        }
        else {
            Carp::croak( "Assignment target must be a variable, field access, or array index at " . $self->_loc($target) );
        }
        if ( $ast->op eq '=' && $target->isa('Brocken::Katsuro::AST::Expr::Var') && $target->sigil eq '$' && $addr && !$is_field_target ) {
            $self->_note_regex_descriptor_slot( $target->name, $ast->expr, $addr );
        }
        my $raw_val;
        if ( $ast->op eq '=' || $ast->op eq '//=' || $ast->op eq '||=' ) {
            $raw_val = $self->lower_expression( $ast->expr );
            if ( $target->isa('Brocken::Katsuro::AST::Expr::Var') &&
                $target->sigil eq '$' &&
                $self->_is_shared_source_type( $source_types->{ $target->name } // '' ) ) {
                $self->_shared_require_unmanaged( $ast->expr, $raw_val );
            }
        }
        else {
            # Single-evaluation compound assignment handling
            my $base_op = substr( $ast->op, 0, -1 );
            my $lhs_val = $builder->build_load( $stored_type, $addr, undef, $line, $col );
            my $rhs_val = $self->lower_expression( $ast->expr );
            $raw_val = $self->_emit_binop_ir( $lhs_val, $rhs_val, $base_op, $line, $col, $ast );
        }

        # A plain assignment installs a new handle in a typed thread slot, so the slot's consumption history starts over.
        # A self-assignment does not: it would otherwise launder a consumed handle back into an unconsumed one.
        if ( $ast->op eq '=' &&
            $target->isa('Brocken::Katsuro::AST::Expr::Var') &&
            $target->sigil eq '$' &&
            ( $source_types->{ $target->name } // '' ) eq 'thread' ) {
            my $key     = refaddr($addr);
            my $rhs_ast = $ast->expr;
            my $rhs_key
                = $rhs_ast->isa('Brocken::Katsuro::AST::Expr::Var') &&
                ( $source_types->{ $rhs_ast->name } // '' ) eq 'thread' &&
                $symbols->{ $rhs_ast->name } ? refaddr( $symbols->{ $rhs_ast->name } ) : undef;
            unless ( defined $rhs_key && $rhs_key == $key ) {
                delete $_thread_consumers->{$key};
                $self->_thread_clear_alias_group($key);
                $self->_thread_alias_handles( $key, $rhs_key ) if defined $rhs_key;
            }
        }
        my $val = $self->maybe_convert_type( $raw_val, $stored_type, $line, $col, 1 );

        # A native slot handed a value whose static type is unknown (`Any`, a call, an element read) keeps its fast
        # unboxed storage; if the box turns out to hold something the slot cannot represent, warn at runtime rather
        # than silently truncating it (see `_emit_native_store_guard`).
        if ( $stored_type->kind ne 'dynamic' && $raw_val->type->kind eq 'dynamic' && $target->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            $self->_emit_native_store_guard( $raw_val, $stored_type->kind, $target->name, $self->_native_type_label($stored_type), $line, $col );
        }
        my $is_rc          = $target->isa('Brocken::Katsuro::AST::Expr::Var') && $needs_rc->{ $target->name };
        my $is_borrowed    = $target->isa('Brocken::Katsuro::AST::Expr::Var') && $borrowed_params->{ $target->name };
        my $is_dyn_field   = $is_field_target                                 && $stored_type->kind eq 'dynamic' && !$is_weak_field;
        my $is_class_field = $is_field_target                                 && $field_rec && $field_rec->{field_class} && !$is_weak_field;
        my $is_owned_elem
            = $target->isa('Brocken::Katsuro::AST::Expr::ArrayIndex') &&
            $target->array->isa('Brocken::Katsuro::AST::Expr::Var')   &&
            $target->array->sigil eq '@'                              &&
            $array_owned_elem->{ '@' . $target->array->name };
        my $is_dyn_rc = $is_dyn_field || ( $stored_type->kind eq 'dynamic' && ( $is_rc || $is_borrowed || $is_owned_elem ) );
        if ( $target->isa('Brocken::Katsuro::AST::Expr::Var') && !$is_field_target && $ast->op eq '=' ) {
            my $rhs_class;
            if ( $stored_type->kind eq 'ptr' &&
                $ast->expr->isa('Brocken::Katsuro::AST::Expr::MethodCall') &&
                $ast->expr->method eq 'new' &&
                $ast->expr->obj->isa('Brocken::Katsuro::AST::Expr::Ident') ) {
                $rhs_class = $self->_resolve_class_ident( $ast->expr->obj->name );
            }
            else {
                $rhs_class = $self->_owned_class_call( $ast->expr );
            }
            my $tracked = $class_owned->{ $target->name };
            if ( $rhs_class && !$class_escaped->{ $target->name } ) {
                my $hb  = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
                my $old = $tracked ? $builder->build_load( $stored_type, $addr, undef, $line, $col ) : undef;
                $self->_note_class( $target->name, $rhs_class );
                $builder->build_store( $val, $addr, $line, $col );
                $self->_emit_obj_release( $old, $tracked, $hb ) if $tracked;
                return;
            }
            if ($tracked) {
                $self->_forget_rc( $target->name );
                $builder->build_store( $val, $addr, $line, $col );
                return;
            }
        }
        if ( $ast->op eq '//=' || $ast->op eq '||=' ) {
            my $is_nullable = $stored_type->kind eq 'ptr' || $stored_type->kind eq 'dynamic';
            if ($is_class_field) {
                my $existing  = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $addr, undef, $line, $col );
                my $null      = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
                my $is_absent = $builder->build_icmp( 'eq', $existing, $null, undef, $line, $col );
                my $func      = $current_func;
                my $store_b   = $func->append_block( $self->unique_block_name('rc_class_orassign') );
                my $merge_b   = $func->append_block( $self->unique_block_name('rc_class_orassign_end') );
                $builder->position_at_end($current_block);
                $builder->build_cond_br( $is_absent, $store_b, $merge_b, $line, $col );
                $builder->position_at_end($store_b);
                $current_block = $store_b;
                $self->_emit_class_owned_store( $val, $addr, $field_rec->{field_class},
                    $line, $col, undef, $self->_rhs_is_owned_instance( $ast->expr ) );
                $builder->build_br( $merge_b, $line, $col );
                $builder->position_at_end($merge_b);
                $current_block = $merge_b;
            }
            elsif ($is_dyn_rc) {
                if ($is_borrowed) {
                    $self->_emit_conditional_borrowed_store( $val, $addr, $stored_type, $line, $col, $ast->op );
                    delete $borrowed_params->{ $target->name };
                    $self->_note_rc( $target->name );
                }
                else {
                    $self->_emit_conditional_owned_store( $val, $addr, $stored_type, $line, $col, $ast->op );
                }
            }
            elsif ( $is_nullable || $ast->op eq '||=' ) {
                my $existing  = $builder->build_load( $stored_type, $addr, undef, $line, $col );
                my $zero      = Brocken::Lindsay::IR::Constant->new( type => $stored_type, value => 0 );
                my $is_absent = $builder->build_icmp( 'eq', $existing, $zero, undef, $line, $col );
                my $new_val   = $builder->build_select( $is_absent, $val, $existing, undef, $line, $col );
                $builder->build_store( $new_val, $addr, $line, $col );
            }
            else {
                $builder->build_store( $val, $addr, $line, $col );
            }
        }
        else {
            if ($is_class_field) {
                $self->_emit_class_owned_store( $val, $addr, $field_rec->{field_class},
                    $line, $col, undef, $self->_rhs_is_owned_instance( $ast->expr ) );
            }
            elsif ( $is_rc || $is_dyn_field || $is_owned_elem ) {
                $self->_emit_owned_store( $val, $addr, $stored_type, $line, $col );
            }
            elsif ($is_borrowed) {
                $self->_build_incref( $val, $line, $col ) unless $self->_owned_call_result($val);
                $builder->build_store( $val, $addr, $line, $col );
                delete $borrowed_params->{ $target->name };
                $self->_note_rc( $target->name );
            }
            else {
                $builder->build_store( $val, $addr, $line, $col );
            }
        }
        if ( $stored_type->kind ne 'dynamic' ) {
            $self->_release_owned_call_temp( $raw_val, $line, $col );
        }
    }

    # Pop `$count` exception handlers off the ICB stack. `return`/`last`/`next` reach for this so a non-local jump out
    # of a `try` body does not leave a stale marker pointing at a frame that is about to go away (F4). Under SJLJ the
    # node owns a live jmp_buf; under native EH every user `try` pushes a dispatch marker so `rt_native_throw` can
    # distinguish an active unwind scope from hidden cleanup-only regions. Each pop is the runtime's `rt_pop_handler`,
    # the same sequence `lower_trycatch` calls on its normal and exceptional exits. `__heap_base` is in scope whenever a
    # handler is on the stack, because only `try/catch` increments `$_try_handler_depth` and it requires `__heap_base`.
    method _emit_handler_pops( $count, $line, $col ) {
        return unless $count && $count > 0;
        my $hb_alloca = $symbols->{'__heap_base'} or return;
        my $rt_pop    = $self->_reflect_runtime('rt_pop_handler');
        for ( 1 .. $count ) {
            my $hb = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $hb_alloca, undef, $line, $col );
            $builder->build_call( $rt_pop, [$hb], undef, $line, $col );
        }
    }

    # Run active finalizers on `return`/`last`/`next` out of a try. Entries are stored innermost-last, so reverse the
    # requested suffix and chain each lowered body to the next. The final callback emits the original ret/branch from
    # whatever block the chain ends on.
    method _emit_cleanup_chain( $count, $line, $col, $final_cb, $handler_depth = 0 ) {
        my @entries              = $count > 0 ? reverse( @{$_try_cleanup_stack}[ -$count .. -1 ] ) : ();
        my @saved_stack          = @$_try_cleanup_stack;
        my $active_count         = scalar @saved_stack;
        my $handler_depth_before = $_try_handler_depth;
        my $next;
        $next = sub {
            my $entry = shift @entries;
            unless ( $entry && ( $entry->{finally} || $entry->{restore} ) ) {
                $final_cb->();
                return;
            }
            my $block = $current_func->append_block( $self->unique_block_name('nonlocal_finally') );
            $builder->build_br( $block, $line, $col ) unless $current_block->terminator;
            $builder->position_at_end($block);
            $current_block = $block;

            # The scope being finalized is already being left. Expose only the still-active outer scopes while lowering
            # its body: a `return`/`last`/`next` inside the finalizer must run those, not this one again, or the compiler
            # recurses through the same entry forever. Restore the real stack afterwards so the enclosing try lowering
            # still performs its own bookkeeping pop.
            $active_count--;
            my @stack_before = @$_try_cleanup_stack;
            @$_try_cleanup_stack = @saved_stack[ 0 .. $active_count - 1 ];
            $_try_handler_depth  = $handler_depth;
            if ( $entry->{finally} ) {
                $self->lower_block_body( $entry->{finally} );
            }
            else {
                $entry->{restore}->();
            }
            $_try_handler_depth  = $handler_depth_before;
            @$_try_cleanup_stack = @stack_before;
            $next->() unless $current_block->terminator;
        };
        $next->();
    }

    method lower_return($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );

        # A `return` at the top level has no subroutine to return from; it sets the process exit code (the entry
        # function's return value), which is a useful but easily-mistaken idiom, so it warns first. The diagnostic
        # goes through the `warn`/`die` `write(2, ...)` path, which needs a rodata reference the Wasm lowerer cannot
        # yet push, so the Wasm target stays silent (as `warn`/`die` already do).
        if ( $current_func->name eq '_BROCKEN_ENTRY' && !$target_is_wasm ) {
            $self->_emit_stderr_write( $self->_reflect_rodata('Brocken: return outside of a subroutine'), $line, $col );
        }

        # A tuple return writes one value into each hidden caller-provided slot and returns void. The slots are the
        # last parameters of the IR function, so the normal hidden/user parameter positions remain untouched.
        if ( my $tuple_types = $self->_tuple_return_types( $current_func->name ) ) {
            my $count = scalar @$tuple_types;
            my $expr  = $ast->expr;
            $expr = $expr->expr if $expr && $expr->isa('Brocken::Katsuro::AST::Expr::Paren');
            Carp::croak( "A tuple-returning sub must return exactly $count values at " . $self->_loc($ast) )
                unless $expr && $expr->isa('Brocken::Katsuro::AST::Expr::List') && $expr->elements->@* == $count;
            my @vals;
            for my $i ( 0 .. $count - 1 ) {
                my $raw = $self->lower_expression( $expr->elements->[$i] );
                if ( $raw->type->kind eq 'dynamic' ) {
                    $self->_build_incref( $raw, $line, $col ) unless $self->_owned_call_result($raw);
                }
                push @vals, $self->maybe_convert_type( $raw, $tuple_types->[$i], $line, $col, 1 );
            }
            my @rc_names = sort keys %$needs_rc;
            if (@rc_names) {
                my $hb = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
                $self->_emit_rc_release( $_, $hb ) for @rc_names;
            }

            # A finalizer called on the way out may clobber registers, so park each tuple element in a frame slot first.
            my @slots;
            for my $i ( 0 .. $count - 1 ) {
                my $slot = $builder->build_alloca( $vals[$i]->type, $self->unique_value_name( '%ret.tuple.' . $i ), undef, $line, $col );
                $builder->build_store( $vals[$i], $slot, $line, $col );
                push @slots, $slot;
            }
            $self->_emit_handler_pops( $_try_handler_depth, $line, $col );
            my $slot_base = $current_func->params->@* - $count;
            $self->_emit_cleanup_chain(
                scalar @$_try_cleanup_stack,
                $line, $col,
                sub {
                    for my $i ( 0 .. $count - 1 ) {
                        my $v = $builder->build_load( $vals[$i]->type, $slots[$i], undef, $line, $col );
                        $builder->build_store( $v, $current_func->params->[ $slot_base + $i ], $line, $col );
                    }
                    $builder->build_ret( undef, $line, $col );
                },
                0
            );
            return;
        }
        if ( defined $ast->expr ) {
            my $ret_type = $current_func->return_type;
            my $val      = $self->lower_expression( $ast->expr );

            # A `void` function discards the value: the expression is still evaluated for its side effects, but
            # nothing is handed back. `maybe_convert_type` has no `void` case and would leave the value untouched,
            # which would leave a value on the stack for a void signature to reject (Wasm) or corrupt the return
            # register (native), so drop it here. An owned call temp is released first, so a discarded dynamic call
            # does not strand its reference.
            if ( $ret_type && $ret_type->kind eq 'void' ) {
                $self->_release_owned_call_temp( $val, $line, $col );
                $val = undef;
            }
            else {
                $val = $self->maybe_convert_type( $val, $ret_type, $line, $col, 1 );
            }

            #~ warn sprintf '[%s] $val->type->kind: %s, $ret_type->kind: %s', $current_func->name, $val->type->kind, $ret_type->kind;
            my @rc_names = sort keys %$needs_rc;

            # Hand the caller an owned reference for a dynamic return. An owned-returning function (+1) increfs the
            # value unless it already carries a reference (a call result, F13); the cleanup below then releases its own
            # locals, so the returned box survives with exactly the caller's reference. The incref must also protect an
            # owned local that the cleanup is about to decref, which is why it runs even when the type test would have
            # said `dynamic` and an earlier rename once left it comparing against `any`.
            #
            # A function whose every dynamic return is a bare borrowed parameter (+0) is left alone: the box belongs to
            # the caller, who passed it in, and the caller increfs when it stores the result (F3).
            if ( $val && $val->type && $val->type->kind eq 'dynamic' && $returns_owned->{ $current_func->name } ) {
                $self->_build_incref( $val, $line, $col ) unless $self->_owned_call_result($val);
            }
            if (@rc_names) {
                my $hb = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
                for my $name (@rc_names) {
                    $self->_emit_rc_release( $name, $hb );
                }
            }
            $self->_emit_handler_pops( $_try_handler_depth, $line, $col );
            if ($val) {
                my $cleanup_count = scalar @$_try_cleanup_stack;
                if ($cleanup_count) {

                    # Park the return value before any finalizer runs; the cleanup chain may end in a new block whose
                    # incoming registers are not the ones holding $val.
                    my $ret_slot = $builder->build_alloca( $val->type, $self->unique_value_name('%ret.value'), undef, $line, $col );
                    $builder->build_store( $val, $ret_slot, $line, $col );
                    $self->_emit_cleanup_chain(
                        $cleanup_count,
                        $line, $col,
                        sub {
                            my $out = $builder->build_load( $val->type, $ret_slot, undef, $line, $col );
                            $builder->build_ret( $out, $line, $col );
                        },
                        0
                    );
                }
                else {
                    # No finalizer can split the return into another block, so keep the original direct-ret shape that
                    # the RC optimizer and several IR assertions rely on.
                    $builder->build_ret( $val, $line, $col );
                }
            }
            else {
                $self->_emit_cleanup_chain( scalar @$_try_cleanup_stack, $line, $col, sub { $builder->build_ret( undef, $line, $col ) }, 0 );
            }
        }
        else {
            my @rc_names = sort keys %$needs_rc;
            if (@rc_names) {
                my $decref_hb
                    = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
                for my $name (@rc_names) {
                    $self->_emit_rc_release( $name, $decref_hb );
                }
            }
            $self->_emit_handler_pops( $_try_handler_depth, $line, $col );
            $self->_emit_cleanup_chain(
                scalar @$_try_cleanup_stack,
                $line, $col,
                sub {
                    if ( $current_func->return_type && $current_func->return_type->kind ne 'void' ) {
                        my $ret_type = $current_func->return_type;
                        my $zero     = Brocken::Lindsay::IR::Constant->new( type => $ret_type, value => $ret_type->kind eq 'float' ? 0.0 : 0 );
                        $builder->build_ret( $zero, $line, $col );
                    }
                    else {
                        $builder->build_ret( undef, $line, $col );
                    }
                },
                0
            );
        }
    }

    # Run a declaration's initializer behind a postfix `if`/`unless` modifier. The declaration's storage and symbol
    # are lowered by the caller before this point, so later statements can still see the name; only the runtime work
    # in $body is conditional. The condition is always evaluated, even when the declaration has no initializer, so a
    # modifier with a side-effecting condition keeps its Perl meaning.
    method _lower_conditional_init( $ast, $body ) {
        my $postfix = $ast->postfix;
        return $body->() unless $postfix;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $cond       = $self->as_condition( $self->lower_expression( $postfix->{cond} ), $line, $col );
        my $then_block = $current_func->append_block( $self->unique_block_name('postfix_init') );
        my $merge      = $current_func->append_block( $self->unique_block_name('postfix_end') );
        my ( $on_true, $on_false ) = $postfix->{unless} ? ( $merge, $then_block ) : ( $then_block, $merge );
        $builder->position_at_end($current_block);
        $builder->build_cond_br( $cond, $on_true, $on_false, $line, $col );
        $builder->position_at_end($then_block);
        $current_block = $then_block;
        $body->();
        $builder->position_at_end($current_block) if $builder->insert_block != $current_block;

        unless ( $current_block->terminator ) {
            $builder->build_br( $merge, $line, $col );
        }
        $builder->position_at_end($merge);
        $current_block = $merge;
        return;
    }

    method lower_if($ast) {
        my $func = $current_func;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $then_block  = $func->append_block( $self->unique_block_name('then') );
        my $merge_block = $func->append_block( $self->unique_block_name('if_end') );
        my $else_block;
        my $has_else = defined $ast->else || $ast->elsif->@* > 0;
        my $cond     = $self->as_condition( $self->lower_expression( $ast->cond ), $line, $col );

        # Thread-consumption state must not leak from one arm into its sibling. Lower each arm from the same entry
        # snapshot and union the results at the merge, so a handle consumed on any incoming path stays consumed.
        my $thread_entry  = $self->_thread_state_snapshot();
        my $thread_merged = $self->_thread_state_snapshot();
        my $thread_elsif  = $self->_thread_state_snapshot();
        if ($has_else) {
            $else_block = $func->append_block( $self->unique_block_name('else') );
            $builder->position_at_end($current_block);
            $builder->build_cond_br( $cond, $then_block, $else_block, $line, $col );
        }
        else {
            $builder->position_at_end($current_block);
            $builder->build_cond_br( $cond, $then_block, $merge_block, $line, $col );
        }
        $builder->position_at_end($then_block);
        $current_block = $then_block;

        # Branch bodies are block-scoped, so they get the same cleanup a bare block does: an `Any` declared in the
        # branch is released when the branch ends rather than at function exit. Without this a branch inside a loop
        # leaks one box per iteration (F12).
        $self->lower_block( $ast->then );
        unless ( $current_block->terminator ) {
            $builder->build_br( $merge_block, $line, $col );
        }
        my $thread_then = $self->_thread_state_snapshot();
        $self->_thread_state_restore($thread_entry);
        if ($has_else) {
            $builder->position_at_end($else_block);
            $current_block = $else_block;
            if ( $ast->elsif->@* > 0 ) {

                # An `elsif` chain is a sequence of tests that share the one `else` arm. That arm, when the source has
                # one, is its own block, so the last test's false edge lands on it rather than on the merge; without an
                # `else` the chain simply falls through to the merge. (Falling straight through to the merge is what
                # used to happen even when an `else` was present, silently dropping the arm.)
                my $chain_end = $merge_block;
                if ( defined $ast->else ) {
                    $chain_end = $func->append_block( $self->unique_block_name('else_body') );
                }
                $self->lower_elsif_chain( $ast->elsif->[0], $merge_block, \@{ $ast->elsif }, 0, $chain_end );
                $thread_elsif = $self->_thread_state_snapshot();
                $self->_thread_state_restore($thread_entry);
                if ( defined $ast->else ) {
                    $builder->position_at_end($chain_end);
                    $current_block = $chain_end;
                    $self->lower_block( $ast->else );
                    unless ( $current_block->terminator ) {
                        $builder->build_br( $merge_block, $line, $col );
                    }
                }
            }
            elsif ( defined $ast->else ) {
                $self->lower_block( $ast->else );
            }
            unless ( $current_block->terminator ) {
                $builder->build_br( $merge_block, $line, $col );
            }
        }
        $self->_thread_state_merge( $thread_merged, $thread_then );
        $self->_thread_state_merge( $thread_merged, $thread_elsif );
        $self->_thread_state_merge( $thread_merged, $self->_thread_state_snapshot() );
        $self->_thread_state_restore($thread_merged);
        $builder->position_at_end($merge_block);
        $current_block = $merge_block;
    }

    # Lower one link of an `if`/`elsif` chain. $fallthrough is the block the last test's false edge reaches: an `else`
    # body when the source has one, otherwise the enclosing merge. The body of each link branches to $merge_block, so a
    # taken test skips the rest of the chain (including that else arm).
    method lower_elsif_chain( $pair, $merge_block, $all_pairs, $idx, $fallthrough ) {
        my ( $line, $col ) = ( $pair->[0]->line // 0, $pair->[0]->col // 0 );
        my $cond = $self->as_condition( $self->lower_expression( $pair->[0] ), $line, $col );

        # Each elsif link owns its own state path, just like the top-level if arm.
        my $thread_entry  = $self->_thread_state_snapshot();
        my $thread_merged = $self->_thread_state_snapshot();
        my $body          = $pair->[1];
        my $func          = $current_func;
        my $then          = $func->append_block( $self->unique_block_name('elsif_then') );
        my $next;
        my $next_idx = $idx + 1;

        if ( $next_idx < $all_pairs->@* ) {
            $next = $func->append_block( $self->unique_block_name('elsif_n') );
            $builder->position_at_end($current_block);
            $builder->build_cond_br( $cond, $then, $next, $line, $col );
        }
        else {
            $next = $fallthrough // $merge_block;
            $builder->position_at_end($current_block);
            $builder->build_cond_br( $cond, $then, $next, $line, $col );
        }
        $builder->position_at_end($then);
        $current_block = $then;
        $self->lower_block($body);
        unless ( $current_block->terminator ) {
            $builder->build_br( $merge_block, $line, $col );
        }
        my $thread_then = $self->_thread_state_snapshot();
        $self->_thread_state_restore($thread_entry);
        if ( $next_idx < $all_pairs->@* ) {
            $builder->position_at_end($next);
            $current_block = $next;
            $self->lower_elsif_chain( $all_pairs->[$next_idx], $merge_block, $all_pairs, $next_idx, $fallthrough );
        }
        $self->_thread_state_merge( $thread_merged, $thread_then );
        $self->_thread_state_merge( $thread_merged, $self->_thread_state_snapshot() );
        $self->_thread_state_restore($thread_merged);
    }

    method lower_while($ast) {
        my $func = $current_func;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $header = $func->append_block( $self->unique_block_name('while_header') );
        my $check  = $func->append_block( $self->unique_block_name('while_check') );
        my $body   = $func->append_block( $self->unique_block_name('while_body') );
        my $exit   = $func->append_block( $self->unique_block_name('while_end') );
        push $_loop_header_blocks->@*,  $header;
        push $_loop_check_blocks->@*,   $check;
        push $_loop_exit_blocks->@*,    $exit;
        push $_loop_handler_depths->@*, $_try_handler_depth;           # `last`/`next` pop only what a `try` inside this body pushed
        push $_loop_cleanup_depths->@*, scalar @$_try_cleanup_stack;
        $builder->build_br( $header, $line, $col );
        $builder->position_at_end($header);
        $current_block = $header;
        my $cond = $self->as_condition( $self->lower_expression( $ast->cond ), $line, $col );
        $builder->build_cond_br( $cond, $check, $exit, $line, $col );

        # Check block: decrement fuel at [hb+64]; bail if exhausted.
        # Skip fuel check if function lacks %__heap_base (e.g. runtime functions).
        $builder->position_at_end($check);
        $current_block = $check;
        $self->_emit_cancel_check( $line, $col );
        if ( $symbols->{'__heap_base'} ) {
            my $hb_for_fuel = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
            my $fuel_off    = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::FUEL );
            my $fuel_addr   = $builder->build_add( $hb_for_fuel, $fuel_off, undef, $line, $col );
            my $fuel_val    = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $fuel_addr, undef, $line, $col );
            my $one         = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 );
            my $fuel_after  = $builder->build_sub( $fuel_val, $one, undef, $line, $col );
            $builder->build_store( $fuel_after, $fuel_addr, $line, $col );
            my $zero      = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
            my $exhausted = $builder->build_icmp( 'sle', $fuel_after, $zero, undef, $line, $col );
            $builder->build_cond_br( $exhausted, $exit, $body, $line, $col );
        }
        else {
            $builder->build_br( $body, $line, $col );
        }
        $builder->position_at_end($body);
        $current_block = $body;
        my $loop_scope = { rc_pre => {%$needs_rc} };
        push $_dyn_scope_stack->@*,  $loop_scope;
        push $_loop_body_scopes->@*, $loop_scope;
        $self->lower_block_statements( $ast->body );
        pop $_loop_body_scopes->@*;
        pop $_dyn_scope_stack->@*;
        $self->_finish_block_local_cleanups( $_loop_cleanup_depths->[-1], $line, $col );

        # Free RC-tracked values the body created this iteration (arrays and Any) so a loop that re-declares a heap
        # array each pass reuses the freed slab instead of growing the arena.
        $self->_emit_loop_back_edge_rc_cleanup($loop_scope) unless $current_block->terminator;
        unless ( $current_block->terminator ) {
            $builder->build_br( $header, $line, $col );
        }
        pop $_loop_header_blocks->@*;
        pop $_loop_check_blocks->@*;
        pop $_loop_exit_blocks->@*;
        pop $_loop_handler_depths->@*;
        pop $_loop_cleanup_depths->@*;

        # The loop body's RC vars are scoped to the loop: every iteration path freed them (back edge, break, next).
        # Drop any still tracked for this loop so a later block/function exit does not decref a dead slot again.
        $self->_forget_rc($_) for grep { defined $rc_owner->{$_} && $rc_owner->{$_} == $loop_scope } keys %$needs_rc;
        $builder->position_at_end($exit);
        $current_block = $exit;
    }

    # `for`/`foreach my (TARGETS) (LIST) { ... }`. The list is evaluated once; the loop walks it a stride at a time,
    # where the stride is the number of loop variables, and binds each variable from the matching list slot before
    # running the body. It reuses the block shape of `lower_while` (header -> fuel check -> body -> back edge) so
    # `last`/`next` and the per-iteration RC cleanup behave the same.
    method lower_for($ast) {

        # `for my $i (0 .. N)` is a range, not a list: lower it to an induction loop (spec 4.5) rather than building
        # and walking a tag-7 list.
        if ( $ast->expr && $ast->expr->isa('Brocken::Katsuro::AST::Expr::Range') ) {
            return $self->lower_for_range($ast);
        }

        # `for my ($k, $v) (each %h)` is a cursor walk, not a list snapshot: lower it to a loop that calls hash_each each
        # pass rather than evaluating the iterable once.
        if ( $ast->expr && $ast->expr->isa('Brocken::Katsuro::AST::Expr::Each') ) {
            return $self->lower_for_each($ast);
        }
        my $func = $current_func;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $i64_type     = Brocken::Lindsay::IR::Type::i64();
        my $dynamic_type = Brocken::Lindsay::IR::Type::dynamic();
        my @targets      = $ast->targets->@*;
        Carp::croak( "for requires at least one loop variable at " . $self->_loc($ast) ) unless @targets;
        my $stride = scalar @targets;

        # The iterable is a tag-7 list: count at +8, one boxed element per eight-byte slot from +16. A call that
        # produces it must be told want=list, or the callee boxes a single scalar and the loop reads that scalar as if
        # it were a list pointer. The override is set just for the iterable, then the caller's own want is restored.
        my $saved_want = $_want_override;
        $_want_override = 2;
        my $saved_list_ctx = $_list_ctx;
        $_list_ctx = 1;
        my $list_ptr = $self->_lower_iterable( $ast->expr, $line, $col );
        $_list_ctx      = $saved_list_ctx;
        $_want_override = $saved_want;

        # Loop variables get their slots before the loop, so the body reads them across iterations and they are bound,
        # not re-declared, each pass. A slot borrows the box the list holds: it is deliberately *not* RC-tracked, since
        # releasing it here would free a box the list still points at (the same reason `lower_list_var_decl` is the only
        # place a list slot is increfed). The conservative result is that a box reachable only through a loop variable
        # stays alive to the end of the arena rather than risk a dangling free.
        my @slots;
        for my $t (@targets) {
            my $ir_type = $self->type_from_name( $t->{type} );
            my $alloca  = $builder->build_alloca( $ir_type, $self->unique_value_name( '%' . $t->{name} . '.addr' ), undef, $line, $col, $t->{name},
                $t->{type} );
            $symbols->{ $t->{name} } = $alloca;
            push @slots, $alloca;
        }
        my $cond  = $func->append_block( $self->unique_block_name('for_cond') );
        my $check = $func->append_block( $self->unique_block_name('for_check') );
        my $body  = $func->append_block( $self->unique_block_name('for_body') );
        my $incr  = $func->append_block( $self->unique_block_name('for_incr') );
        my $exit  = $func->append_block( $self->unique_block_name('for_end') );

        # `next` has to run the stride advance before the next test, so the increment block -- not the condition block --
        # is what the loop-control lowering treats as the loop header and jumps to. `last` still targets the exit.
        push $_loop_header_blocks->@*,  $incr;
        push $_loop_check_blocks->@*,   $check;
        push $_loop_exit_blocks->@*,    $exit;
        push $_loop_handler_depths->@*, $_try_handler_depth;           # `last`/`next` pop only what a `try` inside this body pushed
        push $_loop_cleanup_depths->@*, scalar @$_try_cleanup_stack;
        my $k_slot = $builder->build_alloca( $i64_type, $self->unique_value_name('%for.k'), undef, $line, $col );
        my $zero   = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 0 );
        $builder->build_store( $zero, $k_slot, $line, $col );
        $builder->build_br( $cond, $line, $col );

        # Condition: stop when fewer than a stride of elements remain (k + stride > count). The signed `sle` against
        # `count - stride` also skips the loop when the list is shorter than the stride, since the limit goes negative.
        $builder->position_at_end($cond);
        $current_block = $cond;
        my $count_addr = $builder->build_add( $list_ptr, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 8 ), undef, $line, $col );
        my $count      = $builder->build_load( $i64_type, $count_addr, undef, $line, $col );
        my $k          = $builder->build_load( $i64_type, $k_slot,     undef, $line, $col );
        my $limit = $builder->build_sub( $count, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => $stride ), undef, $line, $col );
        my $more  = $builder->build_icmp( 'sle', $k, $limit, undef, $line, $col );
        $builder->build_cond_br( $more, $check, $exit, $line, $col );

        # Fuel check, exactly as `while`: bail to the exit when the decrement drops to zero.
        $builder->position_at_end($check);
        $current_block = $check;
        $self->_emit_cancel_check( $line, $col );
        if ( $symbols->{'__heap_base'} ) {
            my $hb_for_fuel = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
            my $fuel_off    = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => Brocken::ICB::FUEL );
            my $fuel_addr   = $builder->build_add( $hb_for_fuel, $fuel_off, undef, $line, $col );
            my $fuel_val    = $builder->build_load( $i64_type, $fuel_addr, undef, $line, $col );
            my $one         = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 1 );
            my $fuel_after  = $builder->build_sub( $fuel_val, $one, undef, $line, $col );
            $builder->build_store( $fuel_after, $fuel_addr, $line, $col );
            my $exhausted = $builder->build_icmp( 'sle', $fuel_after, $zero, undef, $line, $col );
            $builder->build_cond_br( $exhausted, $exit, $body, $line, $col );
        }
        else {
            $builder->build_br( $body, $line, $col );
        }
        $builder->position_at_end($body);
        $current_block = $body;

        # Bind the stride's worth of slots for this pass. The boxes are read as dynamics, exactly as `lower_list_var_decl`
        # reads them, and converted to the declared target type. `k` is the element index of the stride's first slot, so
        # the row starts at byte `k * 8` and slot `j` sits `j * 8` further in.
        my $k_now   = $builder->build_load( $i64_type, $k_slot, undef, $line, $col );
        my $row_off = $builder->build_mul( $k_now, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 8 ), undef, $line, $col );
        for my $j ( 0 .. $stride - 1 ) {
            my $slot_off
                = $builder->build_add( $row_off, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 16 + $j * 8 ), undef, $line, $col );
            my $elem_addr = $builder->build_gep( Brocken::Lindsay::IR::Type::i8(), $list_ptr, [$slot_off], undef, $line, $col );
            my $elem_dyn  = $builder->build_load( $dynamic_type, $elem_addr, undef, $line, $col );
            my $t         = $targets[$j];
            my $ir_type   = $self->type_from_name( $t->{type} );

            # A `String`/class target wants the *payload* pointer, which lives at box + 8. A `dynamic -> ptr` conversion
            # is deliberately left alone by `maybe_convert_type` -- it is the box pointer the `ptr`-taking runtime
            # helpers read the header through -- so the payload is unboxed explicitly here, the same way `stringify`,
            # `trim`, and method dispatch already read a pointer out of a box.
            my $elem_val
                = $t->{type} eq 'Any'   ? $elem_dyn :
                $ir_type->kind eq 'ptr' ? $builder->build_unbox( $elem_dyn, $ir_type, undef, $line, $col ) :
                $self->maybe_convert_type( $elem_dyn, $ir_type, $line, $col );
            $builder->build_store( $elem_val, $slots[$j], $line, $col );
        }
        my $loop_scope = { rc_pre => {%$needs_rc} };
        push $_dyn_scope_stack->@*,  $loop_scope;
        push $_loop_body_scopes->@*, $loop_scope;
        $self->lower_block_statements( $ast->body );
        pop $_loop_body_scopes->@*;
        pop $_dyn_scope_stack->@*;
        $self->_finish_block_local_cleanups( $_loop_cleanup_depths->[-1], $line, $col );
        $self->_emit_loop_back_edge_rc_cleanup($loop_scope) unless $current_block->terminator;
        $builder->build_br( $incr, $line, $col )            unless $current_block->terminator;

        # Advance the stride and re-test. `next` jumps straight here.
        $builder->position_at_end($incr);
        $current_block = $incr;
        my $k_cur  = $builder->build_load( $i64_type, $k_slot, undef, $line, $col );
        my $k_next = $builder->build_add( $k_cur, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => $stride ), undef, $line, $col );
        $builder->build_store( $k_next, $k_slot, $line, $col );
        $builder->build_br( $cond, $line, $col );
        pop $_loop_header_blocks->@*;
        pop $_loop_check_blocks->@*;
        pop $_loop_exit_blocks->@*;
        pop $_loop_handler_depths->@*;
        pop $_loop_cleanup_depths->@*;
        $self->_forget_rc($_) for grep { defined $rc_owner->{$_} && $rc_owner->{$_} == $loop_scope } keys %$needs_rc;
        $builder->position_at_end($exit);
        $current_block = $exit;
    }

    # `for my ($k, $v) (each %h) { ... }` (spec 6.2): a cursor walk over the table. Unlike the list `for`, the iterable
    # is not a snapshot -- each pass calls `hash_each` for the next pair and the loop ends when it hands back an empty
    # list. Exactly two loop variables are required (the key and the value). The block shape mirrors `lower_for`
    # (header -> fuel check -> body -> back edge) so `last`/`next` and the per-iteration RC cleanup behave the same.
    method lower_for_each($ast) {
        my $func = $current_func;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $i64_type     = Brocken::Lindsay::IR::Type::i64();
        my $ptr_type     = Brocken::Lindsay::IR::Type::ptr();
        my $dynamic_type = Brocken::Lindsay::IR::Type::dynamic();
        my @targets      = $ast->targets->@*;
        Carp::croak( "for ... (each %h) takes exactly two loop variables (key and value) at " . $self->_loc($ast) ) unless @targets == 2;
        my $each = $ast->expr;
        my $arg  = $each->expr;
        Carp::croak( "each expects a hash variable like %h at " . $self->_loc($each) )
            unless $arg->isa('Brocken::Katsuro::AST::Expr::Var') && $arg->sigil eq '%';
        my $hash_slot = $symbols->{ '%' . $arg->name } // $symbols->{ $arg->name };
        Carp::croak( "Unknown hash variable '%" . $arg->name . "' at " . $self->_loc($each) ) unless $hash_slot;
        my $hb = $self->_hash_heap_base( $line, $col );

        # The loop variables get their slots before the loop, exactly as `lower_for` does, and are bound (not
        # re-declared) each pass. They are deliberately not RC-tracked: a slot borrows the box the pair list holds.
        my @slots;
        for my $t (@targets) {
            my $ir_type = $self->type_from_name( $t->{type} );
            my $alloca  = $builder->build_alloca( $ir_type, $self->unique_value_name( '%' . $t->{name} . '.addr' ), undef, $line, $col, $t->{name},
                $t->{type} );
            $symbols->{ $t->{name} } = $alloca;
            push @slots, $alloca;
        }
        my $cond  = $func->append_block( $self->unique_block_name('each_cond') );
        my $check = $func->append_block( $self->unique_block_name('each_check') );
        my $body  = $func->append_block( $self->unique_block_name('each_body') );
        my $exit  = $func->append_block( $self->unique_block_name('each_end') );

        # As in `lower_for`, `next` re-runs the header, which here is the `hash_each` call itself.
        push $_loop_header_blocks->@*,  $cond;
        push $_loop_check_blocks->@*,   $check;
        push $_loop_exit_blocks->@*,    $exit;
        push $_loop_handler_depths->@*, $_try_handler_depth;
        push $_loop_cleanup_depths->@*, scalar @$_try_cleanup_stack;

        # The pair pointer is stashed so the body can read it after the test. The hash pointer is reloaded from its slot
        # every pass rather than cached, so a table a grow moved is picked up (the cursor may then be stale, which is the
        # same undefined behaviour Perl has for mutating a hash mid-`each`).
        my $pair_slot = $builder->build_alloca( $ptr_type, $self->unique_value_name('%each.pair'), undef, $line, $col );
        $builder->build_br( $cond, $line, $col );

        # Header: fetch the next pair and stop once it is empty (count 0). A non-empty pair always has two slots.
        $builder->position_at_end($cond);
        $current_block = $cond;
        my $h    = $builder->build_load( $ptr_type, $hash_slot, undef, $line, $col );
        my $pair = $builder->build_call( $self->_reflect_runtime( 'hash_each', $each, $line, $col ), [ $hb, $h ], undef, $line, $col );
        $builder->build_store( $pair, $pair_slot, $line, $col );
        my $count_addr = $builder->build_add( $pair, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 8 ), undef, $line, $col );
        my $count      = $builder->build_load( $i64_type, $count_addr, undef, $line, $col );
        my $more = $builder->build_icmp( 'sgt', $count, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 0 ), undef, $line, $col );
        $builder->build_cond_br( $more, $check, $exit, $line, $col );

        # Fuel check, exactly as `for`: bail to the exit when the decrement reaches zero.
        $builder->position_at_end($check);
        $current_block = $check;
        $self->_emit_cancel_check( $line, $col );
        if ( $symbols->{'__heap_base'} ) {
            my $zero       = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 0 );
            my $hb_fuel    = $builder->build_load( $ptr_type, $symbols->{'__heap_base'}, undef, $line, $col );
            my $fuel_off   = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => Brocken::ICB::FUEL );
            my $fuel_addr  = $builder->build_add( $hb_fuel, $fuel_off, undef, $line, $col );
            my $fuel       = $builder->build_load( $i64_type, $fuel_addr, undef, $line, $col );
            my $fuel_after = $builder->build_sub( $fuel, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 1 ), undef, $line, $col );
            $builder->build_store( $fuel_after, $fuel_addr, $line, $col );
            my $exhausted = $builder->build_icmp( 'sle', $fuel_after, $zero, undef, $line, $col );
            $builder->build_cond_br( $exhausted, $exit, $body, $line, $col );
        }
        else {
            $builder->build_br( $body, $line, $col );
        }

        # Body: bind the key (slot 0) and value (slot 1) from the pair. A `String`/class target wants the box payload,
        # which lives at box + 8; `maybe_convert_type` leaves a `dynamic -> ptr` conversion alone, so it is unboxed
        # explicitly, exactly as the list `for` does.
        $builder->position_at_end($body);
        $current_block = $body;
        my $pair_now = $builder->build_load( $ptr_type, $pair_slot, undef, $line, $col );
        for my $j ( 0 .. 1 ) {
            my $t         = $targets[$j];
            my $ir_type   = $self->type_from_name( $t->{type} );
            my $slot_off  = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 16 + $j * 8 );
            my $elem_addr = $builder->build_gep( Brocken::Lindsay::IR::Type::i8(), $pair_now, [$slot_off], undef, $line, $col );
            my $elem_dyn  = $builder->build_load( $dynamic_type, $elem_addr, undef, $line, $col );
            my $elem_val
                = $t->{type} eq 'Any'   ? $elem_dyn :
                $ir_type->kind eq 'ptr' ? $builder->build_unbox( $elem_dyn, $ir_type, undef, $line, $col ) :
                $self->maybe_convert_type( $elem_dyn, $ir_type, $line, $col );
            $builder->build_store( $elem_val, $slots[$j], $line, $col );
        }
        my $loop_scope = { rc_pre => {%$needs_rc} };
        push $_dyn_scope_stack->@*,  $loop_scope;
        push $_loop_body_scopes->@*, $loop_scope;
        $self->lower_block_statements( $ast->body );
        pop $_loop_body_scopes->@*;
        pop $_dyn_scope_stack->@*;
        $self->_finish_block_local_cleanups( $_loop_cleanup_depths->[-1], $line, $col );
        $self->_emit_loop_back_edge_rc_cleanup($loop_scope) unless $current_block->terminator;
        $builder->build_br( $cond, $line, $col )            unless $current_block->terminator;
        pop $_loop_header_blocks->@*;
        pop $_loop_check_blocks->@*;
        pop $_loop_exit_blocks->@*;
        pop $_loop_handler_depths->@*;
        pop $_loop_cleanup_depths->@*;
        $self->_forget_rc($_) for grep { defined $rc_owner->{$_} && $rc_owner->{$_} == $loop_scope } keys %$needs_rc;
        $builder->position_at_end($exit);
        $current_block = $exit;
    }

    # `for my $i (LO .. HI)` as a zero-allocation induction loop (spec 4.5): `$i = LO; while ($i <= HI) { ...; $i++ }`.
    # Both bounds are evaluated once, and the loop variable is a native integer -- untyped (`Any`) means `i64`, and any
    # other declared type must be an integer, so nothing is boxed or allocated per pass. The range is inclusive at both
    # ends, so the test is `<=` (unsigned types use `ule`). Empty and descending ranges run zero times, because a
    # `[LO, HI]` with `LO > HI` fails the first test; like every other loop the induction is also fuel-guarded.
    method lower_for_range($ast) {
        my $func = $current_func;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $i64_type = Brocken::Lindsay::IR::Type::i64();
        my @targets  = $ast->targets->@*;
        Carp::croak( "a range loop takes exactly one variable at " . $self->_loc($ast) ) unless @targets == 1;
        my $t        = $targets[0];
        my $declared = $t->{type};
        my $ir_type  = $declared eq 'Any' ? $i64_type : $self->type_from_name($declared);
        Carp::croak( "a range loop variable must be an integer, not $declared at " . $self->_loc($ast) ) unless $ir_type->kind eq 'int';

        # Bounds first, so their values are live in the entry block and evaluated only once, then converted to the
        # induction type (a dynamic bound is unboxed to an integer here).
        my $from_val = $self->maybe_convert_type( $self->lower_expression( $ast->expr->from ), $ir_type, $line, $col );
        my $to_val   = $self->maybe_convert_type( $self->lower_expression( $ast->expr->to ),   $ir_type, $line, $col );
        my $slot
            = $builder->build_alloca( $ir_type, $self->unique_value_name( '%' . $t->{name} . '.addr' ), undef, $line, $col, $t->{name}, $t->{type} );
        $symbols->{ $t->{name} } = $slot;
        $builder->build_store( $from_val, $slot, $line, $col );
        my $cond  = $func->append_block( $self->unique_block_name('range_cond') );
        my $check = $func->append_block( $self->unique_block_name('range_check') );
        my $body  = $func->append_block( $self->unique_block_name('range_body') );
        my $incr  = $func->append_block( $self->unique_block_name('range_incr') );
        my $exit  = $func->append_block( $self->unique_block_name('range_end') );

        # As in `lower_for`, `next` runs the increment before re-testing, so the header it jumps to is the increment.
        push $_loop_header_blocks->@*,  $incr;
        push $_loop_check_blocks->@*,   $check;
        push $_loop_exit_blocks->@*,    $exit;
        push $_loop_handler_depths->@*, $_try_handler_depth;           # `last`/`next` pop only what a `try` inside this body pushed
        push $_loop_cleanup_depths->@*, scalar @$_try_cleanup_stack;
        $builder->build_br( $cond, $line, $col );
        $builder->position_at_end($cond);
        $current_block = $cond;
        my $pred = $ir_type->is_unsigned ? 'ule' : 'sle';
        my $i    = $builder->build_load( $ir_type, $slot, undef, $line, $col );
        my $more = $builder->build_icmp( $pred, $i, $to_val, undef, $line, $col );
        $builder->build_cond_br( $more, $check, $exit, $line, $col );

        # Fuel check, exactly as `while`/`for`: bail to the exit when the decrement reaches zero.
        $builder->position_at_end($check);
        $current_block = $check;
        $self->_emit_cancel_check( $line, $col );
        if ( $symbols->{'__heap_base'} ) {
            my $zero = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 0 );
            my $hb   = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
            my $fuel_addr
                = $builder->build_add( $hb, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => Brocken::ICB::FUEL ), undef, $line,
                $col );
            my $fuel       = $builder->build_load( $i64_type, $fuel_addr, undef, $line, $col );
            my $fuel_after = $builder->build_sub( $fuel, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 1 ), undef, $line, $col );
            $builder->build_store( $fuel_after, $fuel_addr, $line, $col );
            my $exhausted = $builder->build_icmp( 'sle', $fuel_after, $zero, undef, $line, $col );
            $builder->build_cond_br( $exhausted, $exit, $body, $line, $col );
        }
        else {
            $builder->build_br( $body, $line, $col );
        }
        $builder->position_at_end($body);
        $current_block = $body;
        my $loop_scope = { rc_pre => {%$needs_rc} };
        push $_dyn_scope_stack->@*,  $loop_scope;
        push $_loop_body_scopes->@*, $loop_scope;
        $self->lower_block_statements( $ast->body );
        pop $_loop_body_scopes->@*;
        pop $_dyn_scope_stack->@*;
        $self->_finish_block_local_cleanups( $_loop_cleanup_depths->[-1], $line, $col );
        $self->_emit_loop_back_edge_rc_cleanup($loop_scope) unless $current_block->terminator;
        $builder->build_br( $incr, $line, $col )            unless $current_block->terminator;
        $builder->position_at_end($incr);
        $current_block = $incr;
        my $i_cur  = $builder->build_load( $ir_type, $slot, undef, $line, $col );
        my $one    = Brocken::Lindsay::IR::Constant->new( type => $ir_type, value => 1 );
        my $i_next = $builder->build_add( $i_cur, $one, undef, $line, $col );
        $builder->build_store( $i_next, $slot, $line, $col );
        $builder->build_br( $cond, $line, $col );
        pop $_loop_header_blocks->@*;
        pop $_loop_check_blocks->@*;
        pop $_loop_exit_blocks->@*;
        pop $_loop_handler_depths->@*;
        pop $_loop_cleanup_depths->@*;
        $self->_forget_rc($_) for grep { defined $rc_owner->{$_} && $rc_owner->{$_} == $loop_scope } keys %$needs_rc;
        $builder->position_at_end($exit);
        $current_block = $exit;
    }

    # The iterable of a `for`, as a tag-7 list pointer. An omitted list is the empty list; a bare local array is
    # unrolled into its elements when its length folded to a constant; anything else must already lower to a list
    # pointer (an `Expr::List`, `builtin::indexed`, ...). A boxed iterable is unboxed to its pointer payload.
    method _lower_iterable( $expr, $line, $col ) {
        my $list_ast = Brocken::Katsuro::AST::Expr::List->new(
            file     => ( defined $expr ? $expr->file : '' ),
            line     => ( defined $expr ? $expr->line : $line ),
            col      => ( defined $expr ? $expr->col  : $col ),
            elements => []
        );
        return $self->lower_list_expr($list_ast) unless defined $expr;
        if ( $self->_is_local_array($expr) ) {
            my @elements = $self->_array_element_exprs( $expr, $line, $col );
            return $self->lower_list_expr(
                Brocken::Katsuro::AST::Expr::List->new( file => $expr->file, line => $expr->line, col => $expr->col, elements => \@elements ) );
        }
        my $val  = $self->lower_expression($expr);
        my $kind = $val->type->kind;
        return $builder->build_unbox( $val, Brocken::Lindsay::IR::Type::ptr(), undef, $line, $col ) if $kind eq 'dynamic';
        Carp::croak( "for expects a list, but the expression has type $kind at " . $self->_loc($expr) ) unless $kind eq 'ptr';
        return $val;
    }

    # Whether an expression names a local array variable (as opposed to a field array, whose elements this front end
    # does not unroll). A local array's symbol is its alloca or pointer slot; a field array's is a struct GEP.
    method _is_local_array($expr) {
        return 0 unless $expr->isa('Brocken::Katsuro::AST::Expr::Var') && $expr->sigil eq '@';
        my $sym = $symbols->{ '@' . $expr->name };
        return 0 unless $sym;
        return 0 if $sym->isa('Brocken::Lindsay::IR::Instruction::GetElementPtr') && $sym->base_type && $sym->base_type->kind eq 'struct';
        return 1;
    }

    # Unroll a compile-time-sized local array into one `@a[i]` expression per element. The index form is what the
    # array lowerer already knows how to address for both a stack array and a heap array.
    method _array_element_exprs( $array_expr, $line, $col ) {
        my $key   = '@' . $array_expr->name;
        my $count = $array_counts->{$key};
        Carp::croak( "Cannot iterate '\@" . $array_expr->name . "' at compile time: its length is not a constant at " . $self->_loc($array_expr) )
            unless defined $count;
        my @elements;
        for my $i ( 0 .. $count - 1 ) {
            my $index = Brocken::Katsuro::AST::Expr::Const->new(
                file  => $array_expr->file,
                line  => $array_expr->line,
                col   => $array_expr->col,
                value => $i,
                type  => 'Int'
            );
            push @elements,
                Brocken::Katsuro::AST::Expr::ArrayIndex->new(
                file  => $array_expr->file,
                line  => $array_expr->line,
                col   => $array_expr->col,
                array => $array_expr,
                index => $index
                );
        }
        return @elements;
    }

    # Exception handling: `setjmp` is the one piece of the SJLJ machinery that cannot move into `core.brocken`. A
    # `longjmp` can only return to the frame that called `setjmp`, so the call has to stay at the `try` site that owns
    # the frame. The handler stack push/pop and the throw dispatch live in the runtime (`rt_push_handler`,
    # `rt_pop_handler`, `rt_throw`); `longjmp` is reached from `rt_throw` through `Brocken::libc`, which registers no
    # module-level declaration.
    method _ensure_setjmp() {
        return if $functions->{'setjmp'};
        my $setjmp_fn = Brocken::Lindsay::IR::Function->new(
            name        => 'setjmp',
            return_type => Brocken::Lindsay::IR::Type::i64(),
            params      => [ Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr() ) ]
        );
        $module->add_function($setjmp_fn);
        $functions->{'setjmp'} = $setjmp_fn;
    }

    # Native EH has two x86-64 dispatchers: libgcc on ELF and Windows SEH on PE. Wasm and the other native targets keep
    # the SJLJ lowering, so their existing exception semantics are untouched.
    method _native_eh_kind () {

        # A testing override. Setting BROCKEN_FORCE_SJLJ makes an x86-64 build use the setjmp/longjmp lowering that the
        # non-x86-64 targets use, so the same exception paths can be exercised on a host that cannot run those binaries.
        return undef if $ENV{BROCKEN_FORCE_SJLJ};
        my $p = $target_platform // $platform;
        return undef unless $p && $p->can('is_x64') && $p->is_x64 && $p->can('format');
        return 'libgcc' if $p->format eq 'elf';
        return 'seh'    if $p->format eq 'pe';
        return undef;
    }

    method _native_eh_active () {
        return $self->_native_eh_kind ? 1 : 0;
    }

    method _native_raise_helper () {
        return $self->_native_eh_kind eq 'seh' ? '__seh_raise' : '__eh_raise';
    }

    method _native_resume_helper () {
        return $self->_native_eh_kind eq 'seh' ? '__seh_resume' : '__eh_resume';
    }

    method _native_cleanup_helper () {
        return $self->_native_eh_kind eq 'seh' ? '__seh_cleanup' : '__eh_cleanup';
    }

    # Functions that localize a package global need an unwind landing that can restore the saving when a callee throws
    # through this frame. Native x86-64 gets a cleanup-only unwind region (action 2) whose landing restores the active
    # saves and resumes the exception. SJLJ targets get a cleanup-kind handler node pushed before the body; `rt_throw`
    # still falls through when no catch-capable handler exists anywhere in the chain, and this landing rethrows to the
    # next handler after restoring. The per-save active flags keep the two mechanisms from double-restoring.
    method _setup_local_unwind_handler( $body_block, $line, $col ) {
        return $body_block if $self->_native_eh_active || $target_is_wasm;
        return $body_block unless keys %$_local_active_flags;
        my $hb_alloca = $symbols->{'__heap_base'} or return $body_block;
        $self->_ensure_setjmp();
        my $hb      = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $hb_alloca, undef, $line, $col );
        my $rt_push = $self->_reflect_runtime( 'rt_push_handler', undef, $line, $col );
        my $jmp_buf = $builder->build_call( $rt_push, [$hb], undef, $line, $col );

        # Clear the node's has_catch word so an otherwise unhandled throw does not jump into this cleanup frame.
        my $head_addr = $builder->build_add( $hb, $self->_const_i64(Brocken::ICB::EXCEPTION_HANDLER_STACK), undef, $line, $col );
        my $head      = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $head_addr, undef, $line, $col );
        my $kind_addr = $builder->build_add( $head, $self->_const_i64(16), undef, $line, $col );
        $builder->build_store( $self->_const_i64(0), $kind_addr, $line, $col );
        my $sj_ret     = $builder->build_call( $functions->{'setjmp'}, [$jmp_buf], undef, $line, $col );
        my $landing    = $current_func->append_block( $self->unique_block_name('local_unwind_landing') );
        my $body_start = $current_func->append_block( $self->unique_block_name('local_unwind_body') );
        $_local_unwind_landing_block = $landing;
        my $is_exc = $builder->build_icmp( 'ne', $sj_ret, $self->_const_i64(0), undef, $line, $col );
        $builder->build_cond_br( $is_exc, $landing, $body_start, $line, $col );
        $builder->position_at_end($body_start);
        $current_block = $body_start;
        $_try_handler_depth++;
        $_local_unwind_handler = 1;
        return $body_start;
    }

    method _emit_local_handler_pop( $line, $col ) {
        return unless $_local_unwind_handler;
        my $hb_alloca = $symbols->{'__heap_base'} or return;
        my $hb        = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $hb_alloca, undef, $line, $col );
        my $rt_pop    = $self->_reflect_runtime( 'rt_pop_handler', undef, $line, $col );
        $builder->build_call( $rt_pop, [$hb], undef, $line, $col );
        return;
    }

    method _emit_local_unwind_landing( $ast, $guard_body_blocks ) {
        return unless keys %$_local_active_flags;

        # Wasm uses the SJLJ lowering but its backend has no working longjmp path; ordinary try/catch is already
        # unavailable there, so a local program must keep the same-frame-only behavior instead of emitting a dead
        # landing with an unresolved longjmp import.
        return if $target_is_wasm && !$self->_native_eh_active;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $func    = $current_func;
        my $native  = $self->_native_eh_active;
        my $landing = $_local_unwind_landing_block // $func->append_block( $self->unique_block_name('local_unwind_landing') );
        $builder->position_at_end($landing);
        $current_block = $landing;
        my $hb_alloca = $symbols->{'__heap_base'} or Carp::croak( "local cleanup requires __heap_base in " . $func->name );
        my $hb        = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $hb_alloca, undef, $line, $col );

        # Both dispatchers can clobber caller-saved registers, and restoring a boxed global may call into the runtime,
        # so park the exception object in a frame slot before any restore code runs.
        my $exception_slot;
        if ($native) {
            my $exc = $builder->build_load(
                Brocken::Lindsay::IR::Type::ptr(),
                $builder->build_add( $hb, $self->_const_i64(Brocken::ICB::UNWIND_EXCEPTION), undef, $line, $col ),
                undef, $line, $col
            );
            $exception_slot
                = $builder->build_alloca( Brocken::Lindsay::IR::Type::ptr(), $self->unique_value_name('%local.eh.exc'), undef, $line, $col );
            $builder->build_store( $exc, $exception_slot, $line, $col );
        }
        else {
            # The hidden handler is the innermost node when control reaches its setjmp. Drop it first so the rethrow
            # below targets the next cleanup or catch frame, never this landing again.
            my $rt_pop = $self->_reflect_runtime( 'rt_pop_handler', undef, $line, $col );
            $builder->build_call( $rt_pop, [$hb], undef, $line, $col );
        }

        # Declaration order is outermost-first; reverse it so nested locals restore LIFO.
        for my $record ( reverse $_local_unwind_records->@* ) {
            my $skip = $func->append_block( $self->unique_block_name('local_unwind_skip') );
            $record->{restore}->();
            $builder->build_br( $skip, $line, $col ) unless $current_block->terminator;
            $builder->position_at_end($skip);
            $current_block = $skip;
        }
        my $cont = $func->append_block( $self->unique_block_name('local_unwind_cont') );
        if ($native) {
            my $exc    = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $exception_slot, undef, $line, $col );
            my $resume = $self->_reflect_runtime( $self->_native_resume_helper, undef, $line, $col );
            $builder->build_call( $resume, [$exc], undef, $line, $col );
        }
        else {
            my $head_addr = $builder->build_add( $hb, $self->_const_i64(Brocken::ICB::EXCEPTION_HANDLER_STACK), undef, $line, $col );
            my $head      = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $head_addr, undef, $line, $col );
            my $jmp_buf   = $builder->build_load(
                Brocken::Lindsay::IR::Type::ptr(),
                $builder->build_add( $head, $self->_const_i64(8), undef, $line, $col ),
                undef, $line, $col
            );
            my $longjmp = $self->_ensure_extern(
                'longjmp',
                Brocken::Lindsay::IR::Type::i64(),
                [ Brocken::Lindsay::IR::Type::ptr(), Brocken::Lindsay::IR::Type::i64() ]
            );
            $builder->build_call( $longjmp, [ $jmp_buf, $self->_const_i64(1) ], undef, $line, $col );
        }
        $builder->build_br( $cont, $line, $col ) unless $current_block->terminator;
        $builder->position_at_end($cont);
        $current_block = $cont;
        my $ret_type = $func->return_type;
        if ( $ret_type && $ret_type->kind ne 'void' ) {
            $builder->build_ret( Brocken::Lindsay::IR::Constant->new( type => $ret_type, value => 0 ), $line, $col );
        }
        else {
            $builder->build_ret( undef, $line, $col );
        }
        if ( $native && @$guard_body_blocks ) {
            $func->add_unwind_region(
                {   body_blocks => $guard_body_blocks,
                    landing     => $landing->name,
                    merge       => $cont->name,
                    has_catch   => 0,
                    has_finally => 1,
                    line        => $line,
                    col         => $col
                }
            );
        }
        return;
    }

    # try/catch/finally lowering
    # CFG structure:
    #   try_setup -> setjmp call, branch on return value
    #   try_body  -> user code, normal exit pops handler -> finally/merge
    #   landing   -> exception path: load thrown_value, pop handler -> catch/finally
    #   catch     -> catch body -> finally/merge
    #   finally   -> finally body -> merge
    method lower_trycatch($ast) {
        my $func = $current_func;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $hb_alloca = $symbols->{'__heap_base'} or Carp::croak( "try/catch requires __heap_base at " . $self->_loc($ast) );
        my $hb        = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $hb_alloca, undef, $line, $col );
        my $native    = $self->_native_eh_active;

        # Native EH has no jmp_buf to longjmp into, but every `try` still pushes a marker node on the ICB handler stack.
        # `rt_native_throw` uses it to tell an active user unwind scope (catch or finally) from the hidden cleanup-only
        # regions installed by frames that localized a package global. Without that distinction a bare unhandled throw
        # would be consumed by a local cleanup landing instead of falling through.
        my $native_handler_marker = $native;
        my $exception_slot;
        $self->_ensure_setjmp() unless $native;
        my $try_body_block   = $func->append_block( $self->unique_block_name('try_body') );
        my $landing_block    = $func->append_block( $self->unique_block_name('landing') );
        my $merge_block      = $func->append_block( $self->unique_block_name('try_merge') );
        my $catch_block      = defined $ast->catch_body   ? $func->append_block( $self->unique_block_name('catch') )   : undef;
        my $finally_block    = defined $ast->finally_body ? $func->append_block( $self->unique_block_name('finally') ) : undef;
        my $normal_exit      = $finally_block // $merge_block;
        my $catch_or_finally = $catch_block   // $finally_block // $merge_block;

        # --- setup block ---
        if ($native) {

            # The personality owns dispatch and the linker's LSDA maps the body's code range to $landing_block. The
            # marker is still pushed so a bare `throw` in a program with no active `try` falls through instead of being
            # consumed by a hidden local-cleanup landing. A finally-only `try` counts here too: on SEH it keeps its
            # cleanup landing reachable for an unhandled throw.
            if ($native_handler_marker) {
                my $rt_push = $self->_reflect_runtime( 'rt_push_handler', $ast, $line, $col );
                $builder->build_call( $rt_push, [$hb], undef, $line, $col );
            }
            $builder->build_br( $try_body_block, $line, $col );
        }
        else {
            my $setup_block = $func->append_block( $self->unique_block_name('try_setup') );
            $builder->build_br( $setup_block, $line, $col );
            $builder->position_at_end($setup_block);
            $current_block = $setup_block;

            # Push a fresh handler and get the jmp_buf to `setjmp` into. The node/jmp_buf layout and the stack linking are
            # the runtime's `rt_push_handler`; `setjmp` stays here because a `longjmp` can only return to the frame that
            # called it.
            my $rt_push = $self->_reflect_runtime( 'rt_push_handler', $ast, $line, $col );
            my $jmp_buf = $builder->build_call( $rt_push, [$hb], undef, $line, $col );

            # Call setjmp(jmp_buf) -> returns 0 on first call, nonzero after longjmp
            my $setjmp_fn = $functions->{'setjmp'};
            my $sj_ret    = $builder->build_call( $setjmp_fn, [$jmp_buf], undef, $line, $col );

            # Branch: 0 -> try body, nonzero -> landing pad
            my $zero   = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
            my $is_exc = $builder->build_icmp( 'ne', $sj_ret, $zero, undef, $line, $col );
            $builder->build_cond_br( $is_exc, $landing_block, $try_body_block, $line, $col );
        }

        # --- try body block ---
        $builder->position_at_end($try_body_block);
        $current_block = $try_body_block;

        # A handler is on the ICB stack for the whole body under SJLJ, and a dispatch marker is on it under native EH,
        # so a `return`/`last`/`next` that leaves the body must pop it (F4). A finalizer is active for non-local exits in
        # both modes, so record it while lowering the body.
        my %blocks_before_body = map { $_->name => 1 } $func->blocks->@*;
        my $local_base         = scalar @$_try_cleanup_stack;
        $_try_handler_depth++                                           if !$native || $native_handler_marker;
        push $_try_cleanup_stack->@*, { finally => $ast->finally_body } if $finally_block;
        $self->lower_block_body( $ast->try_body );
        my @body_local_cleanups = $self->_take_local_cleanups($local_base);
        $_try_handler_depth--       if !$native || $native_handler_marker;
        pop $_try_cleanup_stack->@* if $finally_block && !$catch_block;

        # Capture the blocks created by the body by identity, not by index: lowering can insert helper blocks ahead of
        # the body, which invalidates any slice based on the pre-body block count.
        my @body_blocks = ( $try_body_block->name );
        for my $bb ( $func->blocks->@* ) {
            push @body_blocks, $bb->name unless $blocks_before_body{ $bb->name };
        }

        # Normal exit: pop handler from ICB
        unless ( $current_block->terminator ) {
            $self->_emit_local_cleanups( $line, $col, @body_local_cleanups );

            # A successful try clears `$@` (spec 2.3), exactly as a successful `eval` clears it in Perl: the runtime's
            # `rt_clear_thrown` releases whatever the ICB slot was holding and parks 0, which `lower_special_var` reads
            # as the empty string. The catch path deliberately leaves the slot alone, so `$@` keeps the error after it
            # has been handled.
            my $rt_clear = $self->_reflect_runtime( 'rt_clear_thrown', $ast, $line, $col );
            $builder->build_call( $rt_clear, [$hb], undef, $line, $col );
            if ( !$native || $native_handler_marker ) {
                my $rt_pop = $self->_reflect_runtime( 'rt_pop_handler', $ast, $line, $col );
                $builder->build_call( $rt_pop, [$hb], undef, $line, $col );
            }
            $builder->build_br( $normal_exit, $line, $col );
        }

        # --- landing pad block (exception path) ---
        $builder->position_at_end($landing_block);
        $current_block = $landing_block;

        # Both dispatchers can clobber caller-saved registers, so reload the heap base from its frame slot. Under SJLJ
        # this is the canonical `longjmp` rule; under zero-cost EH the unwinder restores the register file from CFI,
        # which has the same effect for a value spilled to an alloca.
        $hb = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $hb_alloca, undef, $line, $col );

        # A `local` declared in the try body is out of scope before the catch/finally body runs, so restore it on the
        # exception path too. Locals from enclosing scopes are restored by those scopes' own unwinding paths.
        $self->_emit_local_cleanups( $line, $col, @body_local_cleanups );
        my ( $catch_name, $saved_catch_sym );
        if ($native) {

            # The personality publishes the chosen action and exception object in the ICB before _Unwind_SetIP hands
            # control here. Park the exception pointer in a frame slot because the finalizer may call anything.
            my $i64_ty = Brocken::Lindsay::IR::Type::i64();
            my $action = $builder->build_load(
                $i64_ty,
                $builder->build_add(
                    $hb,   Brocken::Lindsay::IR::Constant->new( type => $i64_ty, value => Brocken::ICB::UNWIND_ACTION ),
                    undef, $line, $col
                ),
                undef, $line, $col
            );
            my $exc_ptr = $builder->build_load(
                Brocken::Lindsay::IR::Type::ptr(),
                $builder->build_add(
                    $hb,   Brocken::Lindsay::IR::Constant->new( type => $i64_ty, value => Brocken::ICB::UNWIND_EXCEPTION ),
                    undef, $line, $col
                ),
                undef, $line, $col
            );
            $exception_slot = $builder->build_alloca( Brocken::Lindsay::IR::Type::ptr(), $self->unique_value_name('%eh.exc'), undef, $line, $col );
            $builder->build_store( $exc_ptr, $exception_slot, $line, $col );

            # A catch-capable try has a cleanup path only defensively: its LSDA advertises action 1, so phase one
            # selects the catch. A finally-only try advertises action 2 and goes straight to cleanup.
            my $catch_entry = $catch_block ? $func->append_block( $self->unique_block_name('eh_catch_entry') ) : undef;
            if ($finally_block) {
                my $cleanup_block = $func->append_block( $self->unique_block_name('eh_cleanup') );
                if ($catch_entry) {
                    my $one  = Brocken::Lindsay::IR::Constant->new( type => $i64_ty, value => 1 );
                    my $want = $builder->build_icmp( 'eq', $action, $one, undef, $line, $col );
                    $builder->build_cond_br( $want, $catch_entry, $cleanup_block, $line, $col );
                }
                else {
                    $builder->build_br( $cleanup_block, $line, $col );
                }
                $builder->position_at_end($cleanup_block);
                $current_block = $cleanup_block;
                my $cleanup_local_base = scalar @$_try_cleanup_stack;
                $self->lower_block_body( $ast->finally_body );
                my @cleanup_local_cleanups = $self->_take_local_cleanups($cleanup_local_base);
                my $exc                    = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $exception_slot, undef, $line, $col );
                my $resume                 = $self->_reflect_runtime( $self->_native_resume_helper, $ast, $line, $col );
                my $cont                   = $func->append_block( $self->unique_block_name('eh_resume_cont') );

                unless ( $current_block->terminator ) {
                    $self->_emit_local_cleanups( $line, $col, @cleanup_local_cleanups );
                    $builder->build_call( $resume, [$exc], undef, $line, $col );
                }
                $builder->build_br( $cont, $line, $col ) unless $current_block->terminator;
                $builder->position_at_end($cont);
                $current_block = $cont;
                $builder->build_br( $merge_block, $line, $col );
            }
            elsif ($catch_entry) {
                $builder->build_br( $catch_entry, $line, $col );
            }
            else {
                $builder->build_br( $merge_block, $line, $col );
            }

            # The common catch-binding code below runs in this block on the zero-cost path. Cleanup-only paths have
            # already branched onward here, so the wrapper is deleted only in a real catch entry.
            if ($catch_entry) {
                $builder->position_at_end($catch_entry);
                $current_block = $catch_entry;

                # A native raise does not return on the success path, so the raise helper has no chance to delete its
                # wrapper. The ICB's thrown_value box is independent of it, so free the wrapper here before binding $e.
                my $exc     = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $exception_slot, undef, $line, $col );
                my $cleanup = $self->_reflect_runtime( $self->_native_cleanup_helper, $ast, $line, $col );
                my $zero    = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
                $builder->build_call( $cleanup, [ $zero, $exc ], undef, $line, $col );
            }
        }

        # Load thrown value. The ICB slot normally holds a boxed `Any` (the throw site boxes it), but the native stack
        # guard parks the raw ERR_STACK integer from a runtime-free cold block, so the runtime's `coerce_thrown_box`
        # boxes that one sentinel first. Either way the result is a box pointer, reinterpreted as a dynamic value.
        # On the zero-cost path this code sits in the catch entry block reached above; on SJLJ it is the landing block.
        my $thrown_box = $builder->build_call( $self->_reflect_runtime( 'coerce_thrown_box', $ast, $line, $col ), [$hb], undef, $line, $col );
        my $thrown_val = $self->_reinterpret_dynamic( $thrown_box, $line, $col );

        # Store thrown value to catch_var if present. The parser records the binding with its sigil (`$e`), but the
        # symbol table is keyed by the bare name, so strip it. The alloca gets a unique name and the previous binding
        # is saved (not just deleted), so a nested try/catch that reuses the same variable name does not alias the
        # outer catch's slot or leave the outer binding unbound after the inner block.
        #
        # The binding is a dynamic (`Any`) slot: reading `$e` in an integer context unboxes through the header, and a
        # `die`/`throw "..."` string reads back through tag 4 as its characters. The thrown box is owned by the ICB
        # slot; the binding takes its own reference (balanced by the catch block's scope-exit release) so a loop that
        # throws and catches recycles the box through the runtime free list instead of growing the heap.
        if ( $catch_block && defined $ast->catch_var ) {
            $catch_name = $ast->catch_var;
            $catch_name =~ s/^[\$@%]//;
            my $alloca = $builder->build_alloca(
                Brocken::Lindsay::IR::Type::dynamic(),
                $self->unique_value_name( '%' . $catch_name . '.addr' ),
                undef, $line, $col, $catch_name, 'Any'
            );
            $saved_catch_sym = $symbols->{$catch_name};
            $symbols->{$catch_name} = $alloca;
            $self->_build_incref( $thrown_val, $line, $col );
            $builder->build_store( $thrown_val, $alloca, $line, $col );
        }
        if ( !$native || $native_handler_marker ) {

            # Pop the SJLJ handler or native dispatch marker from ICB. The heap base was reloaded above because a longjmp
            # clobbers registers; on the native path the reload also keeps the marker pop independent of caller-saved
            # state the unwinder may have repurposed.
            my $rt_pop = $self->_reflect_runtime( 'rt_pop_handler', $ast, $line, $col );
            $builder->build_call( $rt_pop, [$hb], undef, $line, $col );
        }

        # Branch to catch or finally. SJLJ has no personality that could rediscover the cleanup landing, and `rt_throw`
        # longjmps to the innermost handler even when that handler is cleanup-only, so a finally-only landing must run
        # its finalizer and then rethrow to the next handler itself. The shared finally block stays the normal-exit
        # path; a `try` with a catch does not rethrow because the catch consumes the exception before the finally runs.
        if ( !$native && $finally_block && !$catch_block ) {
            my $cleanup_block = $func->append_block( $self->unique_block_name('sjlj_cleanup') );
            $builder->build_br( $cleanup_block, $line, $col );
            $builder->position_at_end($cleanup_block);
            $current_block = $cleanup_block;
            my $cleanup_local_base = scalar @$_try_cleanup_stack;
            $self->lower_block_body( $ast->finally_body );
            my @cleanup_local_cleanups = $self->_take_local_cleanups($cleanup_local_base);
            unless ( $current_block->terminator ) {
                $self->_emit_local_cleanups( $line, $col, @cleanup_local_cleanups );
                my $rethrow = $self->_reflect_runtime( 'rt_rethrow', $ast, $line, $col );
                $builder->build_call( $rethrow, [$hb], undef, $line, $col );
                $builder->build_br( $merge_block, $line, $col );
            }
        }
        else {
            $builder->build_br( $catch_or_finally, $line, $col );
        }

        # --- catch body block ---
        if ($catch_block) {
            $builder->position_at_end($catch_block);
            $current_block = $catch_block;

            # The catch binding is an RC-tracked `Any` local scoped to this block: open a dynamic scope, register the
            # binding, and lower the statements directly (rather than through `lower_block_body`, which would open its
            # own scope). That makes the catch variable's owner this block, so a `return`/`last`/`next` out of the body
            # releases it through the same paths as any other block-local, and the fall-through release below balances
            # the reference the binding took at the landing pad.
            my $catch_local_base = scalar @$_try_cleanup_stack;
            push $_dyn_scope_stack->@*, {};
            $self->_note_rc($catch_name) if defined $catch_name;
            $self->lower_block_statements( $ast->catch_body );
            my @catch_local_cleanups = $self->_take_local_cleanups($catch_local_base);
            if ( defined $catch_name ) {
                unless ( $current_block->terminator ) {
                    my $decref_hb
                        = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
                    $self->_emit_rc_release( $catch_name, $decref_hb );
                }
                $self->_forget_rc($catch_name);
            }
            pop $_dyn_scope_stack->@*;
            pop $_try_cleanup_stack->@* if $finally_block;

            # Restore (or clear) the catch variable binding, so a nested same-named catch does not clobber an outer
            # one and an outer binding survives the inner block.
            if ( defined $catch_name ) {
                if ( defined $saved_catch_sym ) { $symbols->{$catch_name} = $saved_catch_sym }
                else                            { delete $symbols->{$catch_name} }
            }
            unless ( $current_block->terminator ) {
                $self->_emit_local_cleanups( $line, $col, @catch_local_cleanups );
                $builder->build_br( $finally_block // $merge_block, $line, $col );
            }
        }

        # --- finally body block ---
        if ($finally_block) {
            $builder->position_at_end($finally_block);
            $current_block = $finally_block;
            my $finally_local_base = scalar @$_try_cleanup_stack;
            $self->lower_block_body( $ast->finally_body );
            my @finally_local_cleanups = $self->_take_local_cleanups($finally_local_base);
            unless ( $current_block->terminator ) {
                $self->_emit_local_cleanups( $line, $col, @finally_local_cleanups );
                $builder->build_br( $merge_block, $line, $col );
            }
        }

        # --- merge block ---
        $builder->position_at_end($merge_block);
        $current_block = $merge_block;

        # Static EH facts for the later table-driven path. The current SJLJ lowering still owns control flow, but codegen
        # and the linker can now resolve each protected body and its landing block to machine-code offsets.
        $func->add_unwind_region(
            {   body_blocks => \@body_blocks,
                landing     => $landing_block->name,
                merge       => $merge_block->name,
                has_catch   => $catch_block   ? 1 : 0,
                has_finally => $finally_block ? 1 : 0,
                line        => $line,
                col         => $col
            }
        );
    }

    # throw lowering: evaluate the expression and hand it to `_emit_throw_dispatch`, which parks it in
    # ICB.thrown_value and unwinds through the innermost handler (or records ERR_THROW when none is installed).
    method lower_throw($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $val = $self->lower_expression( $ast->expr );
        $self->_emit_throw_dispatch( $val, $line, $col, 0 );
    }

    # Shared `throw`/`die` codegen. Both route through the runtime's `rt_throw`, which parks the value in
    # ICB.thrown_value and `longjmp`s to the innermost handler, or -- with no handler installed -- records ERR_THROW
    # and falls through. A bare `throw` always wants that fall-through. `die` ($die_unhandled) does not: with no
    # catch-capable handler it writes the message to stderr and exits 255, Perl's status for an uncaught `die`, so it
    # tests the raise status before choosing the unwind or the report. `$val` is a string pointer when it comes from
    # `die`.
    #
    # The value travels as a boxed `Any` so `catch ($err)` can bind it as a dynamic value: `catch` reads the box header
    # and renders an integer throw back to its number or a `die`/`throw "..."` string through tag 4. A native value is
    # boxed here (a string pointer becomes a tag-4 box); a value that is already a box passes through untouched. The
    # unhandled-`die` report still writes the raw `$val`, since that path never reaches a `catch`.
    #
    # The ICB's `thrown_value` slot owns a reference to the box it holds, and a freshly boxed value arrives with refcount
    # 0, so the throw site increfs once before `rt_throw` parks it. That reference is what keeps `$@` readable after the
    # `catch` binding -- which takes and releases its own reference -- has gone out of scope; `rt_throw`/`rt_clear_thrown`
    # release it again when the slot is overwritten or cleared.
    method _emit_throw_dispatch ( $val, $line, $col, $die_unhandled ) {
        my $hb_alloca = $symbols->{'__heap_base'} or Carp::croak("throw requires __heap_base at line $line, col $col");
        my $hb        = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $hb_alloca, undef, $line, $col );
        my $native    = $self->_native_eh_active;
        my $rt_throw  = $self->_reflect_runtime( $native ? 'rt_native_throw' : 'rt_throw', undef, $line, $col );
        my $boxed     = $self->maybe_convert_type( $val, Brocken::Lindsay::IR::Type::dynamic(), $line, $col );

        # `throw`, or `die` with a handler in scope: one call does the parking and the unwind. With no handler `throw`
        # has nothing left to do -- `rt_throw` has already recorded ERR_THROW and returned.
        unless ($die_unhandled) {
            $self->_build_incref( $boxed, $line, $col );
            $builder->build_call( $rt_throw, [ $hb, $boxed ], undef, $line, $col );
            return;
        }

        # `die` has to separate "unwind" from "report and exit", because the no-handler fall-through would let the
        # process keep running. Both paths test the raise status: SJLJ's `rt_throw` returns 1 when no catch-capable
        # handler exists, and the zero-cost dispatcher reports that _Unwind_RaiseException found no landing frame.
        my $do_throw_block  = $current_func->append_block( $self->unique_block_name('do_throw') );
        my $unhandled_block = $current_func->append_block( $self->unique_block_name('unhandled_throw') );
        my $cont_block      = $current_func->append_block( $self->unique_block_name('throw_cont') );
        my $raise_status;
        if ($native) {
            $self->_build_incref( $boxed, $line, $col );
            $raise_status = $builder->build_call( $rt_throw, [ $hb, $boxed ], undef, $line, $col );
            my $zero      = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
            my $unhandled = $builder->build_icmp( 'ne', $raise_status, $zero, undef, $line, $col );
            $builder->build_cond_br( $unhandled, $unhandled_block, $cont_block, $line, $col );
            $builder->position_at_end($do_throw_block);
            $current_block = $do_throw_block;
            $builder->build_br( $cont_block, $line, $col );
        }
        else {
            # A cleanup-only handler is not enough to catch a `die`: `rt_throw` scans the chain and returns 1 when no
            # catch-capable handler exists, which is also the unhandled path here.
            $self->_build_incref( $boxed, $line, $col );
            $raise_status = $builder->build_call( $rt_throw, [ $hb, $boxed ], undef, $line, $col );
            my $zero      = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
            my $unhandled = $builder->build_icmp( 'eq', $raise_status, $zero, undef, $line, $col );
            $builder->build_cond_br( $unhandled, $do_throw_block, $unhandled_block, $line, $col );

            # --- do_throw: the call above already longjmped; this block only keeps the CFG well-formed. ---
            $builder->position_at_end($do_throw_block);
            $current_block = $do_throw_block;
            $builder->build_br( $cont_block, $line, $col );
        }

        # --- unhandled: report and exit 255 ---
        $builder->position_at_end($unhandled_block);
        $current_block = $unhandled_block;
        $self->_emit_stderr_write( $val, $line, $col );
        my $exit_fn = $self->_ensure_extern( 'exit', Brocken::Lindsay::IR::Type::void(), [ Brocken::Lindsay::IR::Type::i64() ] );
        my $status  = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 255 );
        $builder->build_call( $exit_fn, [$status], undef, $line, $col );
        $builder->build_br( $cont_block, $line, $col );

        # --- continue block ---
        $builder->position_at_end($cont_block);
        $current_block = $cont_block;
    }

    # `warn(@msgs)` formats its messages and writes them to stderr, followed by a newline. `()` warns Perl's default
    # text. stdout is flushed first so a buffered `say` cannot appear after the diagnostic.
    method lower_warn($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $msg = $self->_build_message( $ast->args, $ast, $line, $col, "Warning: something's wrong" );
        $self->_emit_stderr_write( $msg, $line, $col );
    }

    # `die(@msgs)` formats its messages and raises them as an exception. With a handler in scope it unwinds exactly as
    # `throw` does; with none it writes the message to stderr and exits 255 (Perl's uncaught-die status). `()` dies
    # with the text "Died".
    method lower_die($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $msg = $self->_build_message( $ast->args, $ast, $line, $col, 'Died' );
        $self->_emit_throw_dispatch( $msg, $line, $col, 1 );
    }

    # Render a `warn`/`die` message list as one string. Each argument is stringified exactly as `say` would (a dynamic
    # box by header tag), then the pieces are concatenated through the managed `str_concat`. An empty list uses the
    # caller's default text. Brocken has no runtime source location, so Perl's " at FILE line N." suffix is absent.
    method _build_message ( $args, $node, $line, $col, $default ) {
        return $self->_reflect_rodata($default) unless $args->@*;
        my @pieces = map { $self->_stringify_value( $self->lower_expression($_), $node, $line, $col ) } $args->@*;
        my $msg    = shift @pieces;
        return $msg unless @pieces;
        my $hb_alloca = $symbols->{'__heap_base'} or Carp::croak( "warn/die requires __heap_base at " . $self->_loc($node) );
        my $hb        = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $hb_alloca, undef, $line, $col );
        my $concat = $functions->{'Brocken::Runtime::str_concat'} or Carp::croak( "Runtime function str_concat not found at " . $self->_loc($node) );
        for my $piece (@pieces) {
            $msg = $builder->build_call( $concat, [ $hb, $msg, $piece ], undef, $line, $col );
        }
        return $msg;
    }

    # Stringify a list of expressions and concatenate the pieces into one string, the way `say`/`print` render their
    # variadic arguments. An empty list is the empty string. Each piece is evaluated in list context, since a call in
    # argument position is, and the join goes through the managed `str_concat`, which needs `__heap_base`.
    method _concat_stringified ( $args, $node, $line, $col ) {
        return $self->_reflect_rodata('') unless $args->@*;
        my @pieces = map { $self->_stringify_value( $self->_lower_in_list_context($_), $node, $line, $col ) } $args->@*;
        my $msg    = shift @pieces;
        return $msg unless @pieces;
        my $hb
            = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col ) :
            undef;
        Carp::croak( "say/print require __heap_base at " . $self->_loc($node) ) unless $hb;
        my $concat = $functions->{'Brocken::Runtime::str_concat'} or Carp::croak( "Runtime function str_concat not found at " . $self->_loc($node) );
        for my $piece (@pieces) {
            $msg = $builder->build_call( $concat, [ $hb, $msg, $piece ], undef, $line, $col );
        }
        return $msg;
    }

    # Write one buffer through the fd stored in a handle descriptor. This is shared by standard streams and file handles
    # returned by `open`, so both stay on the same small fd-backed I/O layer. A failed write latches the error word.
    method _emit_fd_write_call( $handle_ptr, $buf, $len, $line, $col ) {
        my $ptr   = Brocken::Lindsay::IR::Type::ptr();
        my $i64   = Brocken::Lindsay::IR::Type::i64();
        my $fd    = $builder->build_load( $i64, $builder->build_add( $handle_ptr, $self->_const_i64(8), undef, $line, $col ), undef, $line, $col );
        my $write = $self->_ensure_extern( $self->_crt_name('write'), $i64, [ $i64, $ptr, $i64 ] );
        $self->_emit_fuel_check( $line, $col );
        my $written = $builder->build_call( $write, [ $fd, $buf, $len ], undef, $line, $col );
        my $zero    = $self->_const_i64(0);
        my $failed  = $builder->build_icmp( 'slt', $written, $zero, undef, $line, $col );
        $self->_record_handle_error( $handle_ptr, $failed, $line, $col );
        my $false = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i1(), value => 0 );
        return $builder->build_icmp( 'eq', $failed, $false, undef, $line, $col );
    }

    # `open(mode, path)` returns an opaque fd-backed descriptor. The mode is a compile-time literal so its access bits
    # and libc flags can both be folded without runtime string work. Wasm has no file IO imports yet.
    method _lower_io_open( $ast, $line, $col ) {
        Carp::croak( "Brocken I/O: file-backed handles are not supported on Wasm yet at " . $self->_loc($ast) ) if $target_is_wasm;
        my $args = $ast->args;
        Carp::croak( "Brocken I/O: open expects (mode, path) at " . $self->_loc($ast) ) unless @$args == 2;
        my $mode_arg = $args->[0];
        Carp::croak( "Brocken I/O: open expects a literal mode string at " . $self->_loc($mode_arg) )
            unless $mode_arg->isa('Brocken::Katsuro::AST::Expr::Const') && $mode_arg->type eq 'String';

        # Flags are the common POSIX/CRT values: RDONLY 0, WRONLY 1, RDWR 2, CREAT 0x40, EXCL 0x80, TRUNC 0x200,
        # APPEND 0x400. The descriptor's mode word keeps the simpler read/write bits for output validation.
        my $mode_str = $mode_arg->value;
        my ( $flags, $mode_bits )
            = $mode_str eq 'r' ? ( 0x000, 1 ) :
            $mode_str eq 'r+'  ? ( 0x002, 3 ) :
            $mode_str eq 'w'   ? ( 0x241, 2 ) :
            $mode_str eq 'w+'  ? ( 0x242, 3 ) :
            $mode_str eq 'a'   ? ( 0x441, 2 ) :
            $mode_str eq 'a+'  ? ( 0x442, 3 ) :
            $mode_str eq 'x'   ? ( 0x0c1, 2 ) :
            $mode_str eq 'x+'  ? ( 0x0c2, 3 ) :
            Carp::croak( "Brocken I/O: unsupported open mode '$mode_str' at " . $self->_loc($mode_arg) );
        my $i64  = Brocken::Lindsay::IR::Type::i64();
        my $path = $self->_stringify_value( $self->_lower_in_list_context( $args->[1] ), $ast, $line, $col );
        my $obj  = $self->_emit_io_handle_skeleton( $self->_const_i64($mode_bits), $self->_io_error_word( $mode_bits, $line, $col ), $line, $col );
        my $open = $self->_ensure_extern( $self->_crt_name('open'), $i64, [ $i64, $i64, $i64 ] );
        $self->_emit_fuel_check( $line, $col );
        my $fd = $builder->build_call( $open, [ $path, $self->_const_i64($flags), $self->_const_i64(0666) ], undef, $line, $col );

        # CRT `open` returns a 32-bit int; a failed call can leave the high half of RAX zero, so test the low word
        # rather than the full i64 value before latching the descriptor error.
        my $fd32 = $builder->build_and( $fd, $self->_const_i64(0xffffffff), undef, $line, $col );
        $self->_record_handle_error( $obj, $builder->build_icmp( 'eq', $fd32, $self->_const_i64(0xffffffff), undef, $line, $col ), $line, $col );
        $builder->build_store( $fd, $builder->build_add( $obj, $self->_const_i64(8), undef, $line, $col ), $line, $col );
        return $obj;
    }

    # `close($fh)` closes a handle's fd and latches a failure in the descriptor. Only handles returned by `open` are
    # accepted in this slice; standard handles are process-owned and must not be closed by generated code. A read
    # handle's side buffer is released here through the pointer packed into its error word.
    method _lower_io_close( $ast, $line, $col ) {
        Carp::croak( "Brocken I/O: file-backed handles are not supported on Wasm yet at " . $self->_loc($ast) ) if $target_is_wasm;
        my $args = $ast->args;
        Carp::croak( "Brocken I/O: close expects one handle at " . $self->_loc($ast) ) unless @$args == 1;
        my $h = $self->lower_expression( $args->[0] );
        Carp::croak( "Brocken I/O: close expects a ptr handle at " . $self->_loc( $args->[0] ) ) unless $h->type->kind eq 'ptr';
        my $i64   = Brocken::Lindsay::IR::Type::i64();
        my $fd    = $builder->build_load( $i64, $builder->build_add( $h, $self->_const_i64(8), undef, $line, $col ), undef, $line, $col );
        my $close = $self->_ensure_extern( $self->_crt_name('close'), $i64, [$i64] );
        $self->_emit_fuel_check( $line, $col );
        my $result = $builder->build_call( $close, [$fd], undef, $line, $col );
        $self->_record_handle_error( $h, $builder->build_icmp( 'ne', $result, $self->_const_i64(0), undef, $line, $col ), $line, $col );
        my $ok        = $builder->build_icmp( 'eq', $result, $self->_const_i64(0), undef, $line, $col );
        my $state     = $self->_io_input_state_ptr( $h, $line, $col );
        my $null      = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
        my $has_state = $builder->build_icmp( 'ne', $state, $null, undef, $line, $col );
        my $free_b    = $current_func->append_block( $self->unique_block_name('io_close_free') );
        my $done_b    = $current_func->append_block( $self->unique_block_name('io_close_done') );
        $builder->build_cond_br( $has_state, $free_b, $done_b, $line, $col );
        $builder->position_at_end($free_b);
        $current_block = $free_b;
        my $free = $self->_ensure_extern( 'free', Brocken::Lindsay::IR::Type::i64(), [ Brocken::Lindsay::IR::Type::ptr() ] );
        $self->_emit_fuel_check( $line, $col );
        $builder->build_call( $free, [$state], undef, $line, $col );

        # The error word still carries the stale pointer, so clear the packed bits to avoid a double free if a source
        # program closes the same descriptor twice. The low error bit stays intact.
        my $err_slot = $builder->build_add( $h, $self->_const_i64(24), undef, $line, $col );
        my $err_word = $builder->build_load( $i64, $err_slot, undef, $line, $col );
        $builder->build_store( $builder->build_and( $err_word, $self->_const_i64($IO_MODE_MASK), undef, $line, $col ), $err_slot, $line, $col );
        $builder->build_br( $done_b, $line, $col );
        $builder->position_at_end($done_b);
        $current_block = $done_b;
        return $ok;
    }

    # Latch an I/O failure into the handle's error word without losing an earlier error or a packed input-buffer
    # pointer. The select keeps the branch-free path: success keeps the old low byte, failure sets its error bit.
    method _record_handle_error( $handle_ptr, $failed, $line, $col ) {
        my $i64_t        = Brocken::Lindsay::IR::Type::i64();
        my $err_slot     = $builder->build_add( $handle_ptr, $self->_const_i64(24), undef, $line, $col );
        my $previous     = $builder->build_load( $i64_t, $err_slot, undef, $line, $col );
        my $pointer_bits = $builder->build_and( $previous, $self->_const_i64(-256),          undef, $line, $col );
        my $old_error    = $builder->build_and( $previous, $self->_const_i64($IO_MODE_MASK), undef, $line, $col );
        my $new_error    = $builder->build_select( $failed, $self->_const_i64(1), $old_error, undef, $line, $col );
        my $updated      = $builder->build_or( $pointer_bits, $new_error, undef, $line, $col );
        $builder->build_store( $updated, $err_slot, $line, $col );
    }

    # Resolve the handle operand shared by `readline`/`eof`. `<$fh>` and `<STDIN>` arrive with handle_expr/handle already
    # stamped; the named builtins take an optional single argument and default to STDIN, as Perl does.
    method _io_resolve_input_handle( $ast, $name, $line, $col ) {
        my $handle_expr = $ast->handle_expr;
        if ($handle_expr) {
            my $h = $self->lower_expression($handle_expr);
            Carp::croak( "Brocken I/O: $name expects a ptr handle at " . $self->_loc($handle_expr) ) unless $h->type->kind eq 'ptr';
            return $h;
        }
        if ( my $handle = $ast->handle ) {
            my $layout = $IO_HANDLE_LAYOUT{$handle} or Carp::croak( "Brocken I/O: unknown input handle '$handle' at " . $self->_loc($ast) );
            Carp::croak( "Brocken I/O: '$handle' is not an input handle at " . $self->_loc($ast) ) unless $layout->{mode} & 1;
            return $self->_emit_handle_ptr( $handle, $line, $col );
        }
        my @args = $ast->args->@*;
        Carp::croak( "Brocken I/O: $name expects at most one handle at " . $self->_loc($ast) ) if @args > 1;
        return $self->_emit_handle_ptr( 'STDIN', $line, $col ) unless @args;
        my $arg = $args[0];
        if ( $arg->isa('Brocken::Katsuro::AST::Expr::Ident') && $IO_HANDLE_LAYOUT{ $arg->name } ) {
            return $self->_io_resolve_input_handle(
                Brocken::Katsuro::AST::Expr::Call->new( $self->_pos_token($arg), func_name => $name, handle => $arg->name, builtin_io => 1 ),
                $name, $line, $col );
        }
        my $h = $self->lower_expression($arg);
        Carp::croak( "Brocken I/O: $name expects a ptr handle at " . $self->_loc($arg) ) unless $h->type->kind eq 'ptr';
        return $h;
    }

    # Refill the raw read-ahead buffer from the descriptor's fd. A failed or empty read is EOF for these purposes and
    # latches the error word on failure; a successful read leaves the whole chunk unconsumed.
    method _io_fill_input_buffer( $handle, $buffer_slot, $cap_slot, $start_slot, $end_slot, $eof_slot, $line, $col ) {
        my $ptr  = Brocken::Lindsay::IR::Type::ptr();
        my $i64  = Brocken::Lindsay::IR::Type::i64();
        my $fd   = $builder->build_load( $i64, $builder->build_add( $handle, $self->_const_i64(8), undef, $line, $col ), undef, $line, $col );
        my $buf  = $builder->build_load( $ptr, $buffer_slot,                                                             undef, $line, $col );
        my $cap  = $builder->build_load( $i64, $cap_slot,                                                                undef, $line, $col );
        my $read = $self->_ensure_extern( $self->_crt_name('read'), $i64, [ $i64, $ptr, $i64 ] );
        $self->_emit_fuel_check( $line, $col );
        my $n = $builder->build_call( $read, [ $fd, $buf, $cap ], undef, $line, $col );
        $builder->build_store( $self->_const_i64(0), $start_slot, $line, $col );
        $builder->build_store( $self->_const_i64(0), $end_slot,   $line, $col );
        my $failed = $builder->build_icmp( 'slt', $n, $self->_const_i64(0), undef, $line, $col );
        $self->_record_handle_error( $handle, $failed, $line, $col );
        my $count = $builder->build_select( $failed, $self->_const_i64(0), $n, undef, $line, $col );
        $builder->build_store( $count, $end_slot, $line, $col );
        my $at_eof = $builder->build_icmp( 'sle', $n, $self->_const_i64(0), undef, $line, $col );
        $builder->build_store( $builder->build_select( $at_eof, $self->_const_i64(1), $self->_const_i64(0), undef, $line, $col ),
            $eof_slot, $line, $col );
        return $n;
    }

    # Copy a byte range out of the raw buffer into a managed, NUL-terminated String. Managed bytes are allocated directly
    # through bump_alloc, the same way `str_concat` builds its result; no box header is needed for a String value.
    method _io_byte_string( $src, $len, $hb, $line, $col ) {
        my $i64  = Brocken::Lindsay::IR::Type::i64();
        my $i8   = Brocken::Lindsay::IR::Type::i8();
        my $bump = $functions->{'Brocken::Runtime::bump_alloc'} or
            Carp::croak("Runtime function bump_alloc not found while reading a line at line $line, col $col");
        $self->_emit_fuel_check( $line, $col );
        my $dest = $builder->build_call( $bump, [ $hb, $builder->build_add( $len, $self->_const_i64(1), undef, $line, $col ) ], undef, $line, $col );
        my $i_slot = $builder->build_alloca( $i64, $self->unique_value_name('%io_line.i'), undef, $line, $col );
        $builder->build_store( $self->_const_i64(0), $i_slot, $line, $col );
        my $cond_b = $current_func->append_block( $self->unique_block_name('io_line_copy_cond') );
        my $body_b = $current_func->append_block( $self->unique_block_name('io_line_copy_body') );
        my $done_b = $current_func->append_block( $self->unique_block_name('io_line_copy_done') );
        $builder->build_br( $cond_b, $line, $col );
        $builder->position_at_end($cond_b);
        $current_block = $cond_b;
        my $i        = $builder->build_load( $i64, $i_slot, undef, $line, $col );
        my $has_byte = $builder->build_icmp( 'slt', $i, $len, undef, $line, $col );
        $builder->build_cond_br( $has_byte, $body_b, $done_b, $line, $col );
        $builder->position_at_end($body_b);
        $current_block = $body_b;
        my $src_addr = $builder->build_add( $src,  $i, undef, $line, $col );
        my $dst_addr = $builder->build_add( $dest, $i, undef, $line, $col );
        my $byte     = $builder->build_load( $i8, $src_addr, undef, $line, $col );
        $builder->build_store( $byte, $dst_addr, $line, $col, $i8 );
        $builder->build_store( $builder->build_add( $i, $self->_const_i64(1), undef, $line, $col ), $i_slot, $line, $col );
        $builder->build_br( $cond_b, $line, $col );
        $builder->position_at_end($done_b);
        $current_block = $done_b;
        $builder->build_store(
            Brocken::Lindsay::IR::Constant->new( type => $i8, value => 0 ),
            $builder->build_add( $dest, $len, undef, $line, $col ),
            $line, $col, $i8
        );
        return $dest;
    }

    # `<$fh>` and `readline($fh)` yield one line including its newline as a String box, or the null box (undef) at EOF.
    # The raw buffer's start cursor advances past every consumed byte, so `eof` sees buffered data as not-yet-EOF like
    # Perl. Long lines are accumulated through the managed `str_concat` helper across as many raw refills as needed.
    method _lower_io_readline( $ast, $line, $col ) {
        Carp::croak( "Brocken I/O: file-backed handles are not supported on Wasm yet at " . $self->_loc($ast) ) if $target_is_wasm;
        my $h     = $self->_io_resolve_input_handle( $ast, 'readline', $line, $col );
        my $state = $self->_io_input_state_ptr( $h, $line, $col );
        my ( $buffer_slot, $cap_slot, $start_slot, $end_slot, $eof_slot ) = $self->_io_input_fields( $state, $line, $col );
        my $ptr             = Brocken::Lindsay::IR::Type::ptr();
        my $dyn             = Brocken::Lindsay::IR::Type::dynamic();
        my $i64             = Brocken::Lindsay::IR::Type::i64();
        my $null            = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
        my $null_any        = Brocken::Lindsay::IR::Constant->new( type => $dyn, value => 0 );
        my $hb              = $self->_hash_heap_base( $line, $col );
        my $concat          = $self->_reflect_runtime( 'str_concat', $ast, $line, $col );
        my $acc_slot        = $builder->build_alloca( $ptr, $self->unique_value_name('%io_line.acc'),    undef, $line, $col );
        my $result_slot     = $builder->build_alloca( $ptr, $self->unique_value_name('%io_line.result'), undef, $line, $col );
        my $any_result_slot = $builder->build_alloca( $dyn, $self->unique_value_name('%io_line.value'),  undef, $line, $col );
        my $any_slot        = $builder->build_alloca( $i64, $self->unique_value_name('%io_line.any'),    undef, $line, $col );
        my $i_slot          = $builder->build_alloca( $i64, $self->unique_value_name('%io_line.scan'),   undef, $line, $col );
        my $found_slot      = $builder->build_alloca( $i64, $self->unique_value_name('%io_line.found'),  undef, $line, $col );
        $builder->build_store( $self->_reflect_rodata(''), $acc_slot,        $line, $col );
        $builder->build_store( $null,                      $result_slot,     $line, $col );
        $builder->build_store( $null_any,                  $any_result_slot, $line, $col );
        $builder->build_store( $self->_const_i64(0),       $any_slot,        $line, $col );
        my $no_state_b  = $current_func->append_block( $self->unique_block_name('io_readline_no_state') );
        my $scan_b      = $current_func->append_block( $self->unique_block_name('io_readline_scan') );
        my $scan_loop_b = $current_func->append_block( $self->unique_block_name('io_readline_loop') );
        my $scan_cond_b = $current_func->append_block( $self->unique_block_name('io_readline_cond') );
        my $scan_char_b = $current_func->append_block( $self->unique_block_name('io_readline_char') );
        my $scan_next_b = $current_func->append_block( $self->unique_block_name('io_readline_next') );
        my $found_b     = $current_func->append_block( $self->unique_block_name('io_readline_found') );
        my $emit_b      = $current_func->append_block( $self->unique_block_name('io_readline_emit') );
        my $miss_b      = $current_func->append_block( $self->unique_block_name('io_readline_miss') );
        my $drain_b     = $current_func->append_block( $self->unique_block_name('io_readline_drain') );
        my $choose_b    = $current_func->append_block( $self->unique_block_name('io_readline_choose') );
        my $fill_b      = $current_func->append_block( $self->unique_block_name('io_readline_fill') );
        my $save_b      = $current_func->append_block( $self->unique_block_name('io_readline_save') );
        my $do_fill_b   = $current_func->append_block( $self->unique_block_name('io_readline_refill') );
        my $done_b      = $current_func->append_block( $self->unique_block_name('io_readline_done') );
        my $null_b      = $current_func->append_block( $self->unique_block_name('io_readline_null') );
        my $final_b     = $current_func->append_block( $self->unique_block_name('io_readline_final') );
        my $box_b       = $current_func->append_block( $self->unique_block_name('io_readline_box') );
        my $undef_b     = $current_func->append_block( $self->unique_block_name('io_readline_undef') );
        my $value_b     = $current_func->append_block( $self->unique_block_name('io_readline_value') );
        my $has_state   = $builder->build_icmp( 'ne', $state, $null, undef, $line, $col );
        $builder->build_cond_br( $has_state, $scan_b, $no_state_b, $line, $col );
        $builder->position_at_end($no_state_b);
        $current_block = $no_state_b;
        $builder->build_br( $final_b, $line, $col );
        $builder->position_at_end($scan_b);
        $current_block = $scan_b;
        my $start    = $builder->build_load( $i64, $start_slot, undef, $line, $col );
        my $end      = $builder->build_load( $i64, $end_slot,   undef, $line, $col );
        my $buffered = $builder->build_icmp( 'slt', $start, $end, undef, $line, $col );
        $builder->build_cond_br( $buffered, $scan_loop_b, $miss_b, $line, $col );
        $builder->position_at_end($scan_loop_b);
        $current_block = $scan_loop_b;
        $builder->build_store( $start, $i_slot, $line, $col );
        $builder->build_br( $scan_cond_b, $line, $col );
        $builder->position_at_end($scan_cond_b);
        $current_block = $scan_cond_b;
        my $i       = $builder->build_load( $i64, $i_slot,   undef, $line, $col );
        my $end_now = $builder->build_load( $i64, $end_slot, undef, $line, $col );
        my $more    = $builder->build_icmp( 'slt', $i, $end_now, undef, $line, $col );
        $builder->build_cond_br( $more, $scan_char_b, $miss_b, $line, $col );
        $builder->position_at_end($scan_char_b);
        $current_block = $scan_char_b;
        my $buf  = $builder->build_load( $ptr,                             $buffer_slot,                                        undef, $line, $col );
        my $byte = $builder->build_load( Brocken::Lindsay::IR::Type::i8(), $builder->build_add( $buf, $i, undef, $line, $col ), undef, $line, $col );
        my $is_newline
            = $builder->build_icmp( 'eq', $byte, Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i8(), value => 10 ),
            undef, $line, $col );
        $builder->build_cond_br( $is_newline, $found_b, $scan_next_b, $line, $col );
        $builder->position_at_end($scan_next_b);
        $current_block = $scan_next_b;
        $builder->build_store( $builder->build_add( $i, $self->_const_i64(1), undef, $line, $col ), $i_slot, $line, $col );
        $builder->build_br( $scan_cond_b, $line, $col );
        $builder->position_at_end($found_b);
        $current_block = $found_b;
        $builder->build_store( $i, $found_slot, $line, $col );
        $builder->build_br( $emit_b, $line, $col );
        $builder->position_at_end($emit_b);
        $current_block = $emit_b;
        my $found_at  = $builder->build_load( $i64, $found_slot, undef, $line, $col );
        my $from      = $builder->build_load( $i64, $start_slot, undef, $line, $col );
        my $len       = $builder->build_add( $builder->build_sub( $found_at, $from, undef, $line, $col ), $self->_const_i64(1), undef, $line, $col );
        my $chunk_buf = $builder->build_load( $ptr, $buffer_slot, undef, $line, $col );
        my $chunk     = $self->_io_byte_string( $builder->build_add( $chunk_buf, $from, undef, $line, $col ), $len, $hb, $line, $col );
        my $acc       = $builder->build_load( $ptr, $acc_slot, undef, $line, $col );
        $builder->build_store( $builder->build_call( $concat, [ $hb, $acc, $chunk ], undef, $line, $col ), $acc_slot,   $line, $col );
        $builder->build_store( $self->_const_i64(1),                                                       $any_slot,   $line, $col );
        $builder->build_store( $builder->build_add( $found_at, $self->_const_i64(1), undef, $line, $col ), $start_slot, $line, $col );
        $builder->build_br( $done_b, $line, $col );
        $builder->position_at_end($miss_b);
        $current_block = $miss_b;
        my $at_eof = $builder->build_load( $i64, $eof_slot, undef, $line, $col );
        $builder->build_cond_br( $builder->build_icmp( 'ne', $at_eof, $self->_const_i64(0), undef, $line, $col ), $choose_b, $fill_b, $line, $col );
        $builder->position_at_end($drain_b);
        $current_block = $drain_b;
        my $d_start = $builder->build_load( $i64, $start_slot, undef, $line, $col );
        my $d_end   = $builder->build_load( $i64, $end_slot,   undef, $line, $col );
        my $d_len   = $builder->build_sub( $d_end, $d_start, undef, $line, $col );
        my $d_buf   = $builder->build_load( $ptr, $buffer_slot, undef, $line, $col );
        my $d_chunk = $self->_io_byte_string( $builder->build_add( $d_buf, $d_start, undef, $line, $col ), $d_len, $hb, $line, $col );
        my $d_acc   = $builder->build_load( $ptr, $acc_slot, undef, $line, $col );
        $builder->build_store( $builder->build_call( $concat, [ $hb, $d_acc, $d_chunk ], undef, $line, $col ), $acc_slot,   $line, $col );
        $builder->build_store( $self->_const_i64(1),                                                           $any_slot,   $line, $col );
        $builder->build_store( $d_end,                                                                         $start_slot, $line, $col );
        $builder->build_br( $done_b, $line, $col );
        $builder->position_at_end($choose_b);
        $current_block = $choose_b;
        my $any = $builder->build_load( $i64, $any_slot, undef, $line, $col );
        $builder->build_cond_br( $builder->build_icmp( 'ne', $any, $self->_const_i64(0), undef, $line, $col ), $done_b, $null_b, $line, $col );
        $builder->position_at_end($fill_b);
        $current_block = $fill_b;
        my $f_start = $builder->build_load( $i64, $start_slot, undef, $line, $col );
        my $f_end   = $builder->build_load( $i64, $end_slot,   undef, $line, $col );
        my $f_len   = $builder->build_sub( $f_end, $f_start, undef, $line, $col );
        $builder->build_cond_br( $builder->build_icmp( 'sgt', $f_len, $self->_const_i64(0), undef, $line, $col ), $save_b, $do_fill_b, $line, $col );
        $builder->position_at_end($save_b);
        $current_block = $save_b;
        my $s_buf   = $builder->build_load( $ptr, $buffer_slot, undef, $line, $col );
        my $s_chunk = $self->_io_byte_string( $builder->build_add( $s_buf, $f_start, undef, $line, $col ), $f_len, $hb, $line, $col );
        my $s_acc   = $builder->build_load( $ptr, $acc_slot, undef, $line, $col );
        $builder->build_store( $builder->build_call( $concat, [ $hb, $s_acc, $s_chunk ], undef, $line, $col ), $acc_slot, $line, $col );
        $builder->build_store( $self->_const_i64(1),                                                           $any_slot, $line, $col );
        $builder->build_br( $do_fill_b, $line, $col );
        $builder->position_at_end($do_fill_b);
        $current_block = $do_fill_b;
        $self->_io_fill_input_buffer( $h, $buffer_slot, $cap_slot, $start_slot, $end_slot, $eof_slot, $line, $col );
        $builder->build_br( $scan_b, $line, $col );
        $builder->position_at_end($done_b);
        $current_block = $done_b;
        $builder->build_store( $builder->build_load( $ptr, $acc_slot, undef, $line, $col ), $result_slot, $line, $col );
        $builder->build_br( $final_b, $line, $col );
        $builder->position_at_end($null_b);
        $current_block = $null_b;
        $builder->build_br( $final_b, $line, $col );
        $builder->position_at_end($final_b);
        $current_block = $final_b;
        my $line_ptr = $builder->build_load( $ptr, $result_slot, undef, $line, $col );
        my $got_line = $builder->build_icmp( 'ne', $line_ptr, $null, undef, $line, $col );
        $builder->build_cond_br( $got_line, $box_b, $undef_b, $line, $col );
        $builder->position_at_end($box_b);
        $current_block = $box_b;

        # Raw line bytes are the payload of a tag-4 String box. Box only on the non-EOF path so the null box itself is
        # the undef value that `defined` checks for; an untyped `my $line = <$fh>` stores this value directly.
        $builder->build_store( $builder->build_box( $line_ptr, undef, $line, $col, $hb ), $any_result_slot, $line, $col );
        $builder->build_br( $value_b, $line, $col );
        $builder->position_at_end($undef_b);
        $current_block = $undef_b;
        $builder->build_store( $null_any, $any_result_slot, $line, $col );
        $builder->build_br( $value_b, $line, $col );
        $builder->position_at_end($value_b);
        $current_block = $value_b;
        return $builder->build_load( $dyn, $any_result_slot, undef, $line, $col );
    }

    # `eof($fh)` reports true only after every buffered byte has been consumed and a refill has returned no data. It
    # shares the descriptor's side buffer with `readline`, so a final line without a trailing newline is not hidden.
    method _lower_io_eof( $ast, $line, $col ) {
        Carp::croak( "Brocken I/O: file-backed handles are not supported on Wasm yet at " . $self->_loc($ast) ) if $target_is_wasm;
        my $h     = $self->_io_resolve_input_handle( $ast, 'eof', $line, $col );
        my $state = $self->_io_input_state_ptr( $h, $line, $col );
        my ( $buffer_slot, $cap_slot, $start_slot, $end_slot, $eof_slot ) = $self->_io_input_fields( $state, $line, $col );
        my $i64         = Brocken::Lindsay::IR::Type::i64();
        my $i1          = Brocken::Lindsay::IR::Type::i1();
        my $true        = Brocken::Lindsay::IR::Constant->new( type => $i1, value => 1 );
        my $false       = Brocken::Lindsay::IR::Constant->new( type => $i1, value => 0 );
        my $check_b     = $current_func->append_block( $self->unique_block_name('io_eof_check') );
        my $fill_b      = $current_func->append_block( $self->unique_block_name('io_eof_fill') );
        my $true_b      = $current_func->append_block( $self->unique_block_name('io_eof_true') );
        my $false_b     = $current_func->append_block( $self->unique_block_name('io_eof_false') );
        my $final_b     = $current_func->append_block( $self->unique_block_name('io_eof_final') );
        my $result_slot = $builder->build_alloca( $i1, $self->unique_value_name('%io_eof.result'), undef, $line, $col );
        $builder->build_store( $false, $result_slot, $line, $col );
        my $null      = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
        my $has_state = $builder->build_icmp( 'ne', $state, $null, undef, $line, $col );
        $builder->build_cond_br( $has_state, $check_b, $true_b, $line, $col );
        $builder->position_at_end($check_b);
        $current_block = $check_b;
        my $start    = $builder->build_load( $i64, $start_slot, undef, $line, $col );
        my $end      = $builder->build_load( $i64, $end_slot,   undef, $line, $col );
        my $buffered = $builder->build_icmp( 'slt', $start, $end, undef, $line, $col );
        $builder->build_cond_br( $buffered, $false_b, $fill_b, $line, $col );
        $builder->position_at_end($fill_b);
        $current_block = $fill_b;
        my $eof        = $builder->build_load( $i64, $eof_slot, undef, $line, $col );
        my $seen_eof   = $builder->build_icmp( 'ne', $eof, $self->_const_i64(0), undef, $line, $col );
        my $after_fill = $current_func->append_block( $self->unique_block_name('io_eof_after_fill') );
        $builder->build_cond_br( $seen_eof, $true_b, $after_fill, $line, $col );
        $builder->position_at_end($after_fill);
        $current_block = $after_fill;
        $self->_io_fill_input_buffer( $h, $buffer_slot, $cap_slot, $start_slot, $end_slot, $eof_slot, $line, $col );
        my $now_eof = $builder->build_load( $i64, $eof_slot, undef, $line, $col );
        $builder->build_cond_br( $builder->build_icmp( 'ne', $now_eof, $self->_const_i64(0), undef, $line, $col ), $true_b, $false_b, $line, $col );
        $builder->position_at_end($false_b);
        $current_block = $false_b;
        $builder->build_store( $false, $result_slot, $line, $col );
        $builder->build_br( $final_b, $line, $col );
        $builder->position_at_end($true_b);
        $current_block = $true_b;
        $builder->build_store( $true, $result_slot, $line, $col );
        $builder->build_br( $final_b, $line, $col );
        $builder->position_at_end($final_b);
        $current_block = $final_b;
        return $builder->build_load( $i1, $result_slot, undef, $line, $col );
    }

    # Lower `say`/`print` with an explicit handle. `STDOUT` continues on the ordinary `puts` path in `lower_call_expr`;
    # this method handles `STDERR` and filehandles returned by `open`. Every descriptor stores an fd, so both share the
    # same write path. Wasm keeps the runtime writer for standard streams and rejects file-backed handles until the WASI
    # adapter exists. The trailing newline keeps current Brocken print behavior.
    method _lower_io_print( $name, $ast, $line, $col ) {
        my $ptr    = Brocken::Lindsay::IR::Type::ptr();
        my $i64    = Brocken::Lindsay::IR::Type::i64();
        my $handle = $ast->handle // '';
        my $msg    = $self->_concat_stringified( $ast->args, $ast, $line, $col );
        my $nl     = $self->_reflect_rodata("\n");
        my $one    = $self->_const_i64(1);

        # A filehandle from `open` stores its fd in the same descriptor layout as the standard streams. Wasm has no
        # file IO imports yet, so reject it at compile time instead of emitting an unresolved libc call.
        if ( my $handle_expr = $ast->handle_expr ) {
            Carp::croak( "Brocken I/O: file-backed handles are not supported on Wasm yet at " . $self->_loc($ast) ) if $target_is_wasm;
            my $h = $self->lower_expression($handle_expr);
            Carp::croak( "Brocken I/O: print expects a ptr handle at " . $self->_loc($handle_expr) ) unless $h->type->kind eq 'ptr';
            my $ok    = $self->_emit_fd_write_call( $h, $msg, $self->_stringified_length( $msg, $ast, $line, $col ), $line, $col );
            my $nl_ok = $self->_emit_fd_write_call( $h, $nl,  $one,                                                  $line, $col );
            return $builder->build_select( $ok, $nl_ok, $ok, undef, $line, $col );
        }
        my $layout = $IO_HANDLE_LAYOUT{$handle};
        Carp::croak( "Brocken I/O: '$handle' is not an output handle at " . $self->_loc($ast) ) unless $layout && ( $layout->{mode} & 2 );
        my $h     = $self->_emit_handle_ptr( $handle, $line, $col );
        my $fd    = $builder->build_load( $i64, $builder->build_add( $h, $self->_const_i64(8), undef, $line, $col ), undef, $line, $col );
        my $false = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i1(), value => 0 );
        my ( $ok, $nl_ok );
        if ($target_is_wasm) {

            # Keep the runtime writer: the Wasm link has no libc strlen/fflush imports. `str_len` is already part of
            # the core snapshot, so the byte count stays inside the module.
            my $len    = $builder->build_call( $self->_reflect_runtime( 'str_len', $ast, $line, $col ), [$msg], undef, $line, $col );
            my $writer = $self->_reflect_runtime( 'rt_write_stderr', $ast, $line, $col );
            $self->_emit_fuel_check( $line, $col );
            $ok = $builder->build_call( $writer, [ $msg, $len ], undef, $line, $col );
            $self->_record_handle_error( $h, $builder->build_icmp( 'eq', $ok, $false, undef, $line, $col ), $line, $col );
            $self->_emit_fuel_check( $line, $col );
            $nl_ok = $builder->build_call( $writer, [ $nl, $one ], undef, $line, $col );
        }
        else {
            # `fflush(NULL)` preserves the ordering diagnostics already guarantee. `strlen` supplies the byte count.
            my $fflush = $self->_ensure_extern( 'fflush', $i64, [$ptr] );
            my $null   = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
            $builder->build_call( $fflush, [$null], undef, $line, $col );
            my $len   = $self->_stringified_length( $msg, $ast, $line, $col );
            my $write = $self->_ensure_extern( $self->_crt_name('write'), $i64, [ $i64, $ptr, $i64 ] );
            $self->_emit_fuel_check( $line, $col );
            my $n1   = $builder->build_call( $write, [ $fd, $msg, $len ], undef, $line, $col );
            my $zero = $self->_const_i64(0);
            $ok = $builder->build_icmp( 'sge', $n1, $zero, undef, $line, $col );
            $self->_record_handle_error( $h, $builder->build_icmp( 'slt', $n1, $zero, undef, $line, $col ), $line, $col );
            $self->_emit_fuel_check( $line, $col );
            my $n2 = $builder->build_call( $write, [ $fd, $nl, $one ], undef, $line, $col );
            $nl_ok = $builder->build_icmp( 'sge', $n2, $zero, undef, $line, $col );
            $self->_record_handle_error( $h, $builder->build_icmp( 'slt', $n2, $zero, undef, $line, $col ), $line, $col );
        }
        return $builder->build_select( $ok, $nl_ok, $ok, undef, $line, $col );
    }

    # Byte length of a NUL-terminated string: libc `strlen` on native targets, the managed runtime helper on Wasm.
    method _stringified_length( $msg, $ast, $line, $col ) {
        if ($target_is_wasm) {
            return $builder->build_call( $self->_reflect_runtime( 'str_len', $ast, $line, $col ), [$msg], undef, $line, $col );
        }
        my $strlen = $self->_ensure_extern( $self->_crt_name('strlen'), Brocken::Lindsay::IR::Type::i64(), [ Brocken::Lindsay::IR::Type::ptr() ] );
        return $builder->build_call( $strlen, [$msg], undef, $line, $col );
    }

    # Write a NUL-terminated string plus a newline to stderr. libc `write(2, ...)` is used rather than `fputs(stderr,
    # ...)`: stderr is a macro, not an importable symbol, on Windows. stdout is flushed first (`fflush(NULL)`) so a
    # buffered `say` does not appear after the diagnostic; `strlen` supplies the byte count.
    method _emit_stderr_write ( $msg, $line, $col ) {
        my $ptr    = Brocken::Lindsay::IR::Type::ptr();
        my $i64    = Brocken::Lindsay::IR::Type::i64();
        my $fflush = $self->_ensure_extern( 'fflush', $i64, [$ptr] );
        my $null   = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
        $builder->build_call( $fflush, [$null], undef, $line, $col );

        # The tag helper returns the original message untouched when the ICB has no worker id, so single-thread writes
        # keep the same pointer, length, and byte order as before. Wasm never takes this native stderr path.
        my $tag_fn = $functions->{'Brocken::Runtime::_thread_tag'};
        if ( !$target_is_wasm && $tag_fn && $symbols->{'__heap_base'} ) {
            my $hb = $builder->build_load( $ptr, $symbols->{'__heap_base'}, undef, $line, $col );
            $msg = $builder->build_call( $tag_fn, [ $hb, $msg ], undef, $line, $col );
        }
        my $strlen = $self->_ensure_extern( $self->_crt_name('strlen'), $i64, [$ptr] );
        my $len    = $builder->build_call( $strlen, [$msg], undef, $line, $col );
        my $write  = $self->_ensure_extern( $self->_crt_name('write'), $i64, [ $i64, $ptr, $i64 ] );
        my $two    = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 2 );
        $builder->build_call( $write, [ $two, $msg, $len ], undef, $line, $col );
        my $nl  = $self->_reflect_rodata("\n");
        my $one = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 );
        $builder->build_call( $write, [ $two, $nl, $one ], undef, $line, $col );
    }

    # A short display name for a native IR type, for the runtime type-mismatch warning.
    method _native_type_label($type) {
        return 'ptr'             if $type->kind eq 'ptr';
        return 'f' . $type->bits if $type->kind eq 'float';
        return ( $type->is_signed ? 'i' : 'u' ) . $type->bits;
    }

    # A native slot is advisory and the compiler cannot see what an `Any` holds. A dynamic value stored into a
    # native slot is unboxed as usual -- that is what keeps `my i64 $x = $any_int` on its fast native path -- but
    # when the box turns out to hold something the slot cannot represent (a reference where a number is wanted, or
    # a number where a pointer is wanted) the unbox keeps only the wrong bits and the value is silently lost. This
    # emits a runtime check that warns when that happens. A value of the expected kind costs one tag comparison and
    # a fall-through branch; the check is skipped for a constant (only `undef`, tag 0, is ever a dynamic constant).
    #
    # The diagnostic goes through the same `write(2, ...)` path `warn`/`die` use, which needs a rodata reference the
    # Wasm lowerer cannot yet push. `warn`/`die` are native-only for the same reason, so the Wasm target stores
    # unguarded rather than emitting a module that fails validation.
    method _emit_native_store_guard ( $val, $dest_kind, $name, $declared, $line, $col ) {
        return unless $val->type->kind eq 'dynamic';
        return if $val->isa('Brocken::Lindsay::IR::Constant');
        return if $target_is_wasm;
        my $tag = $self->_reflect_box_tag( $val, $line, $col );
        my $bad;
        if ( $dest_kind eq 'ptr' ) {

            # A pointer slot wants a pointer: an integer payload is not one (unboxing it would read the number as
            # an address).
            $bad = $builder->build_or(
                $self->_icmp_eq_i64( $tag, 1, $line, $col ),
                $builder->build_or(
                    $self->_icmp_eq_i64( $tag, 2, $line, $col ),
                    $builder->build_or(
                        $self->_icmp_eq_i64( $tag, 3, $line, $col ), $self->_icmp_eq_i64( $tag, 6, $line, $col ), undef, $line, $col
                    ),
                    undef, $line, $col
                ),
                undef, $line, $col
            );
        }
        else {
            # A numeric slot wants a number. The reference tags -- 4 (pointer/String/instance), 7/9 (array), 8
            # (hash) -- are not numbers, and unboxing one keeps only its pointer, truncated to the slot's width.
            $bad = $builder->build_or(
                $self->_icmp_eq_i64( $tag, 4, $line, $col ),
                $builder->build_or(
                    $self->_icmp_eq_i64( $tag, 7, $line, $col ),
                    $builder->build_or(
                        $self->_icmp_eq_i64( $tag, 8, $line, $col ), $self->_icmp_eq_i64( $tag, 9, $line, $col ), undef, $line, $col
                    ),
                    undef, $line, $col
                ),
                undef, $line, $col
            );
        }
        my $func       = $current_func;
        my $warn_block = $func->append_block( $self->unique_block_name('type_warn') );
        my $cont_block = $func->append_block( $self->unique_block_name('type_warn_end') );
        $builder->position_at_end($current_block);
        $builder->build_cond_br( $bad, $warn_block, $cont_block, $line, $col );
        $builder->position_at_end($warn_block);
        $current_block = $warn_block;
        my $word = $dest_kind eq 'ptr' ? 'pointer'                             : 'number';
        my $what = $declared           ? sprintf( "declared '%s'", $declared ) : 'declared native';
        my $msg  = sprintf( "Brocken: the value assigned to '%s' (%s) is not a %s; the assignment cannot preserve it at line %d, col %d\n",
            $name, $what, $word, $line, $col );
        $self->_emit_stderr_write( $self->_reflect_rodata($msg), $line, $col );
        $builder->build_br( $cont_block, $line, $col );
        $builder->position_at_end($cont_block);
        $current_block = $cont_block;
    }

    # Declare (once) an external C function the generated code calls directly -- `exit` and the `warn`/`die` helpers.
    # The linker resolves the symbol like any other import; an existing declaration with the same name (e.g.
    # `strlen`, shared with `length`) is reused so the module never declares it twice.
    method _ensure_extern ( $name, $ret, $param_types ) {
        for my $fn ( values %$functions ) {
            next unless ref($fn) eq 'Brocken::Lindsay::IR::Function';
            return $fn if $fn->name eq $name;
        }
        my $fn = Brocken::Lindsay::IR::Function->new(
            name        => $name,
            return_type => $ret,
            params      => [ map { Brocken::Lindsay::IR::Value->new( type => $_ ) } $param_types->@* ]
        );
        $module->add_function($fn);
        $functions->{$name} = $fn;
        return $fn;
    }

    # `exit CODE` terminates the process. An `exit` written directly in `_BROCKEN_ENTRY` (including one nested in a
    # block, branch or loop of that function) is exactly a top-level `return CODE`: the entry's i64 return is the
    # program's status, and each target's entry stub already turns it into the process status -- the PE and ARM64 stubs
    # truncate it to the low 8 bits, MachO hands it to `exit`. Lowering it to a `ret` from the entry therefore ends the
    # run the way `return` does, and, on a native target, flushes stdio through the same path a top-level `return`
    # already uses. (Calling libc `exit` here instead would also work, but it would pass the status through full width:
    # a negative status then became a 32-bit exit code with the high bit set, which some Windows process spawners
    # refuse, even though the low byte is what every runner reads.)
    #
    # An `exit` inside a nested function cannot be a `ret` -- that would only end the callee -- so it becomes a call to
    # libc `exit`, which flushes stdio before returning to the OS. That call never returns, so the block is closed with
    # a branch to a continuation block that the code after `exit` unwinds into (as `lower_throw` does for `longjmp`),
    # keeping the CFG well-formed. A Wasm module has no `exit` import (its runner, WASI, would need `proc_exit`, and the
    # linker emits no import section), so a nested `exit` stays native-only; the top-level `ret` above is what lets a
    # value-checking snippet spell its result `exit N` on both backends.
    method lower_exit($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $code
            = $ast->code ? $self->maybe_convert_type( $self->lower_expression( $ast->code ), Brocken::Lindsay::IR::Type::i64(), $line, $col, 0 ) :
            Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
        if ( $current_func->name eq '_BROCKEN_ENTRY' ) {
            $builder->build_ret( $code, $line, $col );
        }
        else {
            my $exit_fn = $self->_ensure_extern( 'exit', Brocken::Lindsay::IR::Type::void(), [ Brocken::Lindsay::IR::Type::i64() ] );
            $builder->build_call( $exit_fn, [$code], undef, $line, $col );
        }
        my $cont = $current_func->append_block( $self->unique_block_name('exit_cont') );
        $builder->build_br( $cont, $line, $col ) unless $current_block->terminator;
        $builder->position_at_end($cont);
        $current_block = $cont;
    }

    method lower_break($ast) {
        my $exit = $_loop_exit_blocks->[-1] or Carp::croak( "'last' outside loop at " . $self->_loc($ast) );
        my ( $line, $col ) = ( $ast->line, $ast->col );

        # A `try` between this loop's entry and here is left behind by the branch. Pop SJLJ handlers and run the
        # finalizers of any try bodies being left before taking the branch (F4 and the non-local cleanup contract).
        my $handler_count = $_try_handler_depth - ( $_loop_handler_depths->[-1] // 0 );
        my $cleanup_count = scalar(@$_try_cleanup_stack) - ( $_loop_cleanup_depths->[-1] // 0 );
        $self->_emit_handler_pops( $handler_count, $line, $col );
        $self->_emit_cleanup_chain(
            $cleanup_count,
            $line, $col,
            sub {
                $self->_emit_loop_cleanup();
                $builder->build_br( $exit, $line, $col );
            },
            $_loop_handler_depths->[-1] // 0
        );
    }

    method lower_continue($ast) {
        my $header = $_loop_header_blocks->[-1] or Carp::croak( "'next' outside loop at " . $self->_loc($ast) );
        my ( $line, $col ) = ( $ast->line, $ast->col );

        # As with `last`, leave any `try` opened inside this loop body cleanly before jumping to the header.
        my $handler_count = $_try_handler_depth - ( $_loop_handler_depths->[-1] // 0 );
        my $cleanup_count = scalar(@$_try_cleanup_stack) - ( $_loop_cleanup_depths->[-1] // 0 );
        $self->_emit_handler_pops( $handler_count, $line, $col );
        $self->_emit_cleanup_chain(
            $cleanup_count,
            $line, $col,
            sub {
                $self->_emit_loop_cleanup();
                $builder->build_br( $header, $line, $col );
            },
            $_loop_handler_depths->[-1] // 0
        );
    }

    # Decref the RC-tracked values a loop body introduced this iteration and drop them from scope, mirroring
    # lower_block's block-scoped cleanup for the back edge. Values from scopes strictly outside the loop are untouched.
    method _emit_loop_back_edge_rc_cleanup($loop_scope) {
        my @rc_names = sort keys %$needs_rc;
        @rc_names = grep { !$loop_scope->{rc_pre}{$_} } @rc_names;
        return unless @rc_names;
        return if $current_block->terminator;
        my $decref_hb = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
        for my $name (@rc_names) {
            $self->_emit_rc_release( $name, $decref_hb );
            $self->_forget_rc($name);
        }
    }

    # Decref RC-tracked variables before leaving a loop body via break/continue.  Only variables the loop body itself
    # introduced are decref'd (objects from outer scopes stay alive for the code that follows the loop).
    method _emit_loop_cleanup() {
        my $loop_scope = $_loop_body_scopes->[-1];
        if ($loop_scope) {
            my @rc_names = sort keys %$needs_rc;
            @rc_names = grep { !$loop_scope->{rc_pre}{$_} } @rc_names;
            if (@rc_names) {
                my $decref_hb
                    = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
                for my $name (@rc_names) {
                    $self->_emit_rc_release( $name, $decref_hb );

                    # A variable the loop body itself owns stays live on the fall-through back edge, so leave it in
                    # %$needs_rc for _emit_loop_back_edge_rc_cleanup.  One declared in a nested block has lexically
                    # closed on that path, so drop it now to avoid a stale or duplicate decref of a dead slot.
                    my $owner = $rc_owner->{$name};
                    $self->_forget_rc($name) unless defined $owner && $owner == $loop_scope;
                }
            }
        }
    }

    # Expression lowering
    method lower_expression($expr) {

        # A list-context override set by an enclosing argument list or `for` iterable applies only to a call sitting
        # directly in that position. Any other node -- an operator, a ternary, a list constructor -- gives its own
        # operands their own context, so the override is dropped before we descend into it. `Paren` is transparent.
        if ( defined $_want_override &&
            !$expr->isa('Brocken::Katsuro::AST::Expr::Call')          &&
            !$expr->isa('Brocken::Katsuro::AST::Expr::MethodCall')    &&
            !$expr->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') &&
            !$expr->isa('Brocken::Katsuro::AST::Expr::Paren') ) {
            $_want_override = undef;
        }

        # Likewise, list context reaches the node directly in the list position, through `Paren` and through a call:
        # an array slice there yields its whole list, and a tuple-returning call materializes its hidden slots rather
        # than collapsing to one scalar. Every operator or container below imposes its own context, so the flag is
        # cleared before descending. Outside list context a slice is scalar, where it yields its last element. A bare
        # local array is the other node that reads the flag: in list context it stays its base pointer, and in scalar
        # context it lowers to its element count (see `lower_array_length`).
        if ( $_list_ctx &&
            !$expr->isa('Brocken::Katsuro::AST::Expr::Paren')         &&
            !$expr->isa('Brocken::Katsuro::AST::Expr::Call')          &&
            !$expr->isa('Brocken::Katsuro::AST::Expr::MethodCall')    &&
            !$expr->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') &&
            !$expr->isa('Brocken::Katsuro::AST::Expr::ArraySlice')    &&
            !$expr->isa('Brocken::Katsuro::AST::Expr::PostDeref')     &&
            !$self->_is_local_array($expr) ) {
            $_list_ctx = 0;
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::LoweredValue') ) {
            return $expr->value;
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Const') ) {
            return $self->lower_const($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::PodTable') ) {
            return $self->_lower_pod_table_expr($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            return $self->lower_special_var($expr)       if $expr->sigil eq '$' && $expr->name eq '@';
            return $self->lower_match_special_var($expr) if $expr->sigil eq '$' && $self->_is_match_special_name( $expr->name );
            return $self->lower_process_special($expr)   if $expr->sigil eq '$' && ( $expr->name eq '$' || $expr->name eq '!' );
            return $self->lower_process_argv_expr($expr) if $expr->sigil eq '@' && $expr->name eq 'ARGV';
            return $self->lower_process_env_expr($expr)  if $expr->sigil eq '%' && $expr->name eq 'ENV';
            return $self->lower_array_length($expr)      if $expr->sigil eq '@' && !$_list_ctx && $self->_is_local_array($expr);
            return $self->lower_var_ref($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::BinOp') ) {
            return $self->lower_binop($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Match') ) {
            return $self->lower_match($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Substitution') ) {
            Carp::croak( 'A substitution literal must be used with =~ at ' . $self->_loc($expr) ) unless defined $expr->target;
            return $self->lower_substitution($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::CompiledRegex') ) {
            return $self->_reflect_compiled_regex( $expr->regex );
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Regex') ) {
            Carp::croak( 'A regex literal must be used with =~ or !~ at ' . $self->_loc($expr) );
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::UnOp') ) {
            return $self->lower_unop($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::IncDec') ) {
            return $self->lower_incdec($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Paren') ) {
            return $self->lower_expression( $expr->expr );
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Call') ) {
            return $self->lower_call_expr($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') ) {
            return $self->lower_intrinsic($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::FieldAccess') ) {
            return $self->lower_field_access($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::ArrayIndex') ) {
            return $self->lower_array_index($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::ArraySlice') ) {
            return $self->lower_array_slice($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::HashIndex') ) {
            return $self->lower_hash_index($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::HashSlice') ) {
            return $self->lower_hash_slice($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Exists') ) {
            return $self->lower_exists($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Defined') ) {
            return $self->lower_defined($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Delete') ) {
            return $self->lower_delete($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::HashKeys') ) {
            return $self->lower_hash_keys($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Each') ) {
            return $self->lower_hash_each($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Undef') ) {
            return $self->lower_undef($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::UndefOp') ) {
            return $self->lower_undef_op($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::ArrayOp') ) {
            return $self->lower_array_op($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::MethodCall') ) {
            return $self->lower_method_call($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::ClassConst') ) {
            return $self->lower_class_const($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Want') ) {
            return $self->lower_want($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Ternary') ) {
            return $self->lower_ternary($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::List') ) {
            return $self->lower_list_expr($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Hash') ) {
            return $self->lower_hash_expr($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::AnonSub') ) {
            return $self->lower_anon_sub($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::ListOp') ) {
            return $self->lower_list_op($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::IndirectCall') ) {
            return $self->lower_indirect_call($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Ref') ) {
            return $self->lower_ref($expr);
        }
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::PostDeref') ) {
            return $self->lower_postderef($expr);
        }
        Carp::croak( "Unknown expression type: " . ref($expr) . " at " . $self->_loc($expr) );
    }

    # Intern a string constant and return its ( label, bytes ). The label is derived from the bytes themselves rather
    # than a per-lowerer counter, so a given literal always maps to the same label no matter which functions a program
    # happens to lower. That stability is what lets the back ends cache emitted core-runtime blobs -- which embed these
    # labels -- across compilations: with an order-dependent counter, a cached blob could reference a label that a later
    # compilation handed to a different literal. Content-derived labels also make the emitted image deterministic.
    method _intern_rodata_prefixed( $prefix, $bytes ) {
        my $label = $prefix . Digest::MD5::md5_hex($bytes);

        # An md5 collision is infeasible in practice, but if one ever occurred the re-hash below yields a distinct,
        # still content-derived label rather than silently aliasing two literals.
        while ( exists $rodata->{$label} && $rodata->{$label} ne $bytes ) {
            $label = $prefix . Digest::MD5::md5_hex( $label . $bytes );
        }
        $rodata->{$label} = $bytes;
        return ( $label, $bytes );
    }

    method _intern_rodata($bytes) {
        return $self->_intern_rodata_prefixed( '__str_', $bytes );
    }

    method lower_const($ast) {
        if ( $ast->type eq 'String' ) {
            my ( $label, $bytes ) = $self->_intern_rodata( $ast->value . "\0" );
            return Brocken::Lindsay::IR::RodataRef->new( label => $label, bytes => $bytes, type => Brocken::Lindsay::IR::Type::ptr() );
        }
        return Brocken::Lindsay::IR::Constant->new( type => $self->native_type_from_name( $ast->type ), value => $ast->value );
    }

    # Literal opt-in Pod reads continue to compile-time lookups: a literal name becomes an ordinary String constant
    # through the existing content-derived rodata path. Programs that request the runtime table use `_lower_pod_lookup`
    # for dynamic names instead; the compiler error text and unused-Pod image guarantees remain unchanged.
    method _lower_pod_read( $name, $ast, $line, $col ) {
        Carp::croak( "$name() needs an opt-in Pod6 document at " . $self->_loc($ast) ) unless $pod_document;
        my $args = $ast->args;
        Carp::croak( "$name() expects exactly one literal argument at " . $self->_loc($ast) ) unless @$args == 1;
        my $arg = $args->[0];
        Carp::croak( "$name() expects a string literal argument at " . $self->_loc($ast) )
            unless $arg->isa('Brocken::Katsuro::AST::Expr::Const') && $arg->type eq 'String';
        my $key   = $arg->value;
        my $block = $name eq 'pod_data' ? $pod_document->data($key) : $pod_document->for_symbol($key);
        Carp::croak( "No Pod6 " . ( $name eq 'pod_data' ? 'data block' : 'documented symbol' ) . " named '$key' at " . $self->_loc($ast) )
            unless $block;
        return $self->lower_const(
            Brocken::Katsuro::AST::Expr::Const->new( file => $ast->file, line => $line, col => $col, value => $block->text, type => 'String' ) );
    }

    # Lazily serialize the opt-in Pod6 document into one content-derived rodata label. The blob is emitted only after a
    # program actually reads $=pod or calls a table builtin, so unused Pod blocks still leave the emitted image exactly
    # unchanged (see 11360_pod6.t).
    method _pod_table_ref($ast) {
        Carp::croak( "Pod6 table needs an opt-in Pod6 document at " . $self->_loc($ast) ) unless $pod_document;
        $pod_table_requested = 1;
        return $pod_table_value if $pod_table_value;
        my $bytes = Brocken::Katsuro::PodTable::build_bytes($pod_document);
        my ($label) = $self->_intern_rodata_prefixed( '__pod6_', $bytes );
        $pod_table_value = Brocken::Lindsay::IR::RodataRef->new( label => $label, bytes => $bytes, type => Brocken::Lindsay::IR::Type::ptr() );
        return $pod_table_value;
    }

    method _lower_pod_table_expr($ast) {
        return $self->_pod_table_ref($ast);
    }

    method _lower_pod_table_count( $ast, $line, $col ) {
        Carp::croak( "pod_blocks() expects no arguments at " . $self->_loc($ast) ) if $ast->args->@*;
        my $table = $self->_pod_table_ref($ast);
        my $fn    = $self->_reflect_runtime( 'pod_table_count', $ast, $line, $col );
        $self->_emit_fuel_check( $line, $col );
        return $builder->build_call( $fn, [$table], undef, $line, $col );
    }

    method _lower_pod_block_field( $ast, $line, $col ) {
        Carp::croak( "pod_block_field() expects 2 arguments at " . $self->_loc($ast) ) unless $ast->args->@* == 2;
        my $table = $self->_pod_table_ref($ast);
        my $index = $self->lower_expression( $ast->args->[0] );
        my $field = $self->lower_expression( $ast->args->[1] );
        my $fn    = $self->_reflect_runtime( 'pod_block_word', $ast, $line, $col );
        $self->_emit_fuel_check( $line, $col );
        return $builder->build_call( $fn, [ $table, $index, $field ], undef, $line, $col );
    }

    method _lower_pod_block_text( $ast, $line, $col ) {
        Carp::croak( "pod_block_text() expects 1 argument at " . $self->_loc($ast) ) unless $ast->args->@* == 1;
        my $table = $self->_pod_table_ref($ast);
        my $index = $self->lower_expression( $ast->args->[0] );
        my $fn    = $self->_reflect_runtime( 'pod_block_text', $ast, $line, $col );
        $self->_emit_fuel_check( $line, $col );
        return $builder->build_call( $fn, [ $table, $index ], undef, $line, $col );
    }

    method _lower_pod_lookup( $name, $ast, $line, $col ) {
        Carp::croak( "$name() expects exactly one argument at " . $self->_loc($ast) ) unless $ast->args->@* == 1;
        my $table = $self->_pod_table_ref($ast);
        my $raw   = $self->lower_expression( $ast->args->[0] );
        my $key;
        if ( $raw->type->kind eq 'dynamic' ) {
            my $key_fn = $self->_reflect_runtime( 'pod_key_string', $ast, $line, $col );
            $key = $builder->build_call( $key_fn, [ $table, $raw ], undef, $line, $col );
        }
        else {
            $key = $self->_stringify( $raw, $line, $col );
        }
        my $mode = $name eq 'pod_data' ? 1 : 2;
        my $fn   = $self->_reflect_runtime( 'pod_table_find_text', $ast, $line, $col );
        $self->_emit_fuel_check( $line, $col );
        my $result = $builder->build_call( $fn, [ $table, $self->_const_i64($mode), $key ], undef, $line, $col );
        $self->_release_owned_call_temp( $raw, $line, $col );
        return $result;
    }

    # `$@` and its long spelling `$EVAL_ERROR` (spec 2.3): the payload of the last failing `try`. Every `throw`/`die`
    # parks its value in the ICB's `thrown_value` slot -- a box for `throw`/`die`, the raw ERR_STACK sentinel for the
    # native stack guard, which `coerce_thrown_box` normalizes -- and `lower_trycatch` clears the slot when a try body
    # leaves normally, so the slot always holds the most recent failure and nothing stale. The value is a string, as in
    # Perl: the box is rendered through the ordinary stringifier, which reads a string box's payload, prints an integer
    # box, and yields the empty string for the boxless "no failure yet" case. The result is a `ptr`, the shape
    # concatenation, comparison, and the print helpers all read as a C string.
    method lower_special_var($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $hb_alloca = $symbols->{'__heap_base'} or Carp::croak( "The special variable '\$@' needs the runtime heap at " . $self->_loc($ast) );
        my $ptr_type  = Brocken::Lindsay::IR::Type::ptr();
        my $hb        = $builder->build_load( $ptr_type, $hb_alloca, undef, $line, $col );
        my $box       = $builder->build_call( $self->_reflect_runtime( 'coerce_thrown_box', $ast, $line, $col ), [$hb], undef, $line, $col );
        my $zero      = Brocken::Lindsay::IR::Constant->new( type => $ptr_type, value => 0 );
        my $no_error  = $builder->build_icmp( 'eq', $box, $zero, undef, $line, $col );

        # The stringifier dereferences its box, so "no failure yet" takes its own path and answers the empty string; the
        # two paths merge on one result slot. Only the error path evaluates the stringifier, so a null box is never read.
        my $res_slot  = $builder->build_alloca( $ptr_type, $self->unique_value_name('%special.res'), undef, $line, $col );
        my $empty_blk = $current_func->append_block( $self->unique_block_name('special_none') );
        my $error_blk = $current_func->append_block( $self->unique_block_name('special_some') );
        my $merge_blk = $current_func->append_block( $self->unique_block_name('special_merge') );
        $builder->build_cond_br( $no_error, $empty_blk, $error_blk, $line, $col );
        $builder->position_at_end($empty_blk);
        $current_block = $empty_blk;
        $builder->build_store( $self->_reflect_rodata(''), $res_slot, $line, $col );
        $builder->build_br( $merge_blk, $line, $col );
        $builder->position_at_end($error_blk);
        $current_block = $error_blk;
        my $dyn = $self->_reinterpret_dynamic( $box, $line, $col );
        $builder->build_store( $self->_stringify_value( $dyn, $ast, $line, $col ), $res_slot, $line, $col );
        $builder->build_br( $merge_blk, $line, $col );
        $builder->position_at_end($merge_blk);
        $current_block = $merge_blk;
        return $builder->build_load( $ptr_type, $res_slot, undef, $line, $col );
    }

    # `$1`..`$9`, `$&`, `` $` ``, `$'`, and `$+` read the isolate's committed match record through one runtime helper.
    # The selector is a compile-time constant, so every spelling shares `match_var` and no dynamic pattern state leaks
    # into the IR. A program that reads a match variable without ever matching gets the same empty-string answer.
    method lower_match_special_var($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $name     = $ast->name;
        my $which    = $name =~ /^[1-9]$/ ? 0 + $name : $name eq '&' ? 0 : $name eq '`' ? -1 : $name eq q{'} ? -2 : -3;                 # `$+`
        my $ptr_type = Brocken::Lindsay::IR::Type::ptr();
        my $i64_type = Brocken::Lindsay::IR::Type::i64();
        my $hb       = $symbols->{'__heap_base'} ? $builder->build_load( $ptr_type, $symbols->{'__heap_base'}, undef, $line, $col ) :
            Brocken::Lindsay::IR::Constant->new( type => $ptr_type, value => 0 );
        my $cell  = $self->_emit_match_state_cell( $line, $col );
        my $index = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => $which );
        return $builder->build_call( $self->_reflect_runtime( 'match_var', $ast, $line, $col ), [ $hb, $cell, $index ], undef, $line, $col );
    }

    # `$$`/`$PID` and `$!`/`$ERRNO` (spec 2.3) read process state rather than a lexical binding, so they never enter
    # `%symbols`. POSIX exposes the process id through a raw `getpid` syscall and errno through a per-thread location;
    # Windows reads the id from kernel32's `GetCurrentProcessId` and errno from msvcrt's `_errno`. Wasm has neither, so
    # both read as zero there. They are integers in Perl, and both long aliases reach the same branch through the
    # registry's bare names.
    method lower_process_special($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $i64_type = Brocken::Lindsay::IR::Type::i64();
        if ($target_is_wasm) {
            return Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 0 );
        }

        # `Brocken::compile` deliberately leaves the lowerer's platform unset for a host build; resolve the real host
        # here so these globals still read OS state in the ordinary `answers()` path.
        require Brocken::Katsuro::Platform;
        my $proc_platform = $platform // Brocken::Katsuro::Platform::parse();
        my $value;
        if ( $ast->name eq '$' ) {
            if ( $proc_platform->is_windows ) {
                my $fn = $self->_ensure_extern( 'GetCurrentProcessId', $i64_type, [] );
                $value = $builder->build_call( $fn, [], undef, $line, $col );
            }
            else {
                my $num = $proc_platform->syscall('getpid');
                Carp::croak( "No getpid syscall for " . $proc_platform->friendly . " at " . $self->_loc($ast) ) unless defined $num;
                $value = $builder->build_syscall( [ Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => $num ) ], undef, $line, $col );
            }
        }
        else {
            if ( $proc_platform->is_windows ) {
                my $fn  = $self->_ensure_extern( '_errno', Brocken::Lindsay::IR::Type::ptr(), [] );
                my $loc = $builder->build_call( $fn, [], undef, $line, $col );
                $value = $builder->build_load( Brocken::Lindsay::IR::Type::i32(), $loc, undef, $line, $col );
            }
            else {
                my $loc_name = $proc_platform->errno_location_name;
                my $fn       = $self->_ensure_extern( $loc_name, Brocken::Lindsay::IR::Type::ptr(), [] );
                my $loc      = $builder->build_call( $fn, [], undef, $line, $col );
                $value = $builder->build_load( Brocken::Lindsay::IR::Type::i32(), $loc, undef, $line, $col );
            }
        }
        return $self->maybe_convert_type( $value, $i64_type, $line, $col, 0 );
    }

    # A PE entry point is not handed the C runtime's argc/argv/environment, so Windows captures them through msvcrt's
    # `__getmainargs`. This mirrors `$$`/`$!`: it is an IR-level extern, which lets PE.pm discover the import through
    # its normal msvcrt route instead of adding a kernel32 dependency to the fixed import list. POSIX stubs write the
    # same ICB fields directly, and Wasm fills them from the WASI imports in the linker.
    method _capture_windows_process_state( $heap_base, $line = 0, $col = 0 ) {
        require Brocken::Katsuro::Platform;
        my $proc_platform = $target_platform // $platform // Brocken::Katsuro::Platform::parse();
        return unless $proc_platform->is_windows;
        my $i32_type = Brocken::Lindsay::IR::Type::i32();
        my $i64_type = Brocken::Lindsay::IR::Type::i64();
        my $ptr_type = Brocken::Lindsay::IR::Type::ptr();

        # `__getmainargs(int *argc, char ***argv, char ***envp, int wildCard, _startupinfo *info)`. The startup info
        # struct is one `int`, so four bytes of zeroed stack are enough and no managed allocation is involved.
        my $argc_slot = $builder->build_alloca( $i32_type, '%__main_argc' );
        my $argv_slot = $builder->build_alloca( $ptr_type, '%__main_argv' );
        my $envp_slot = $builder->build_alloca( $ptr_type, '%__main_envp' );
        my $info_slot = $builder->build_alloca( $i32_type, '%__main_startinfo' );
        $builder->build_store( Brocken::Lindsay::IR::Constant->new( type => $i32_type, value => 0 ), $info_slot, $line, $col );
        my $getmainargs = $self->_ensure_extern( '__getmainargs', $i32_type, [ $ptr_type, $ptr_type, $ptr_type, $i64_type, $ptr_type ] );
        $builder->build_call( $getmainargs,
            [ $argc_slot, $argv_slot, $envp_slot, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 0 ), $info_slot ],
            undef, $line, $col );
        my $argc   = $builder->build_zext( $builder->build_load( $i32_type, $argc_slot, undef, $line, $col ), $i64_type, undef, $line, $col );
        my $argv   = $builder->build_load( $ptr_type, $argv_slot, undef, $line, $col );
        my $envp   = $builder->build_load( $ptr_type, $envp_slot, undef, $line, $col );
        my $setter = $functions->{'Brocken::Runtime::set_process_state'};
        $builder->build_call( $setter, [ $heap_base, $argc, $argv, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 0 ), $envp ],
            undef, $line, $col )
            if $setter;
        return;
    }

    # The converted containers are cached in the ICB, so reading a process-backed global is a single getter call. `@ARGV`
    # follows the ordinary bare-array rule: a list position yields the tag-9 array pointer and a scalar position yields
    # its element count. `%ENV` is always its table pointer. Marking the lowerer here is what lets the Wasm linker add
    # the WASI imports these values need without changing modules that never mention them.
    method _process_container_ptr( $helper, $line, $col ) {
        my $hb = $self->_hash_heap_base( $line, $col );
        return $builder->build_call( $self->_reflect_runtime($helper), [$hb], undef, $line, $col );
    }

    method lower_process_argv_expr($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $uses_process_state = 1;
        my $arr = $self->_process_container_ptr( 'get_process_argv_value', $line, $col );
        return $arr if $_list_ctx;
        return $builder->build_call( $self->_reflect_runtime('array_len'), [$arr], undef, $line, $col );
    }

    method lower_process_env_expr($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $uses_process_state = 1;
        return $self->_process_container_ptr( 'get_process_env_value', $line, $col );
    }

    method lower_var_ref($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );

        # A scalar read may name an `our` package slot declared in another function. Bind it on first use so both
        # reads and later assigns share the same state-table CellRef.
        $self->_bind_global_symbol( $ast->name, $line, $col ) if $ast->sigil eq '$';

        # Array variables: @arr returns the base pointer directly
        if ( $ast->sigil eq '@' ) {
            my $sym = $symbols->{ '@' . $ast->name } // $symbols->{ $ast->name };
            Carp::croak( "Undefined array variable '\@" . $ast->name . "' at " . $self->_loc($ast) ) unless $sym;

            # A field array bound to a struct GEP: inline storage is its own base, but a pointer array keeps the base
            # in the slot and must be dereferenced. A local `@name` is an alloca and is returned unchanged.
            if ( $sym->isa('Brocken::Lindsay::IR::Instruction::GetElementPtr') ) {
                my $fd = $self->field_array_record( $current_class, $ast->name );
                return $sym if !$fd || $fd->{inline};
                return $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $sym, undef, $line, $col );
            }
            return $sym;
        }

        # Hash field: %h yields the heap hash pointer held in the slot.
        if ( $ast->sigil eq '%' ) {
            my $sym = $symbols->{ '%' . $ast->name } // $symbols->{ $ast->name };
            Carp::croak( "Undefined hash variable '%" . $ast->name . "' at " . $self->_loc($ast) ) unless $sym;
            return $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $sym, undef, $line, $col );
        }
        my $sym = $symbols->{ $ast->name };
        Carp::croak( "Undefined variable '" . $ast->name . "' at " . $self->_loc($ast) ) unless $sym;

        # A captured variable lives in a heap cell: reading it loads the payload from the cell pointer, which the
        # CellRef names. This must precede the generic SSA-value shortcut below, since a CellRef is a Value.
        if ( $sym->isa('Brocken::Lindsay::IR::CellRef') ) {
            return $builder->build_load( $sym->allocated_type // Brocken::Lindsay::IR::Type::i64(), $sym, undef, $line, $col );
        }

        # SSA values (e.g. $self parameter) -- return directly
        if ( $sym->isa('Brocken::Lindsay::IR::Value') && !$sym->isa('Brocken::Lindsay::IR::Instruction') ) {
            return $sym;
        }

        # Instruction that represents an address -- load from it. Only an alloca carries an allocated type and a field
        # GEP carries its field's type; anything else bound to the name is already a *value*, which happens when a
        # call binds an earlier parameter to its lowered argument so a later default can reference it (the argument
        # for an `Any` parameter is a Box instruction, not a slot).
        my $loaded_type;
        if ( $sym->isa('Brocken::Lindsay::IR::Instruction::GetElementPtr') && $current_class ) {
            my $cd      = $classes->{$current_class};
            my ($field) = $cd ? grep { $_->{name} eq $ast->name } $cd->{own_fields}->@* : ();
            $loaded_type = $field ? $field->{ir_type} : Brocken::Lindsay::IR::Type::i64();
        }
        elsif ( $sym->isa('Brocken::Lindsay::IR::Instruction::Alloca') ) {
            $loaded_type = $sym->allocated_type;
        }
        elsif ( $sym->isa('Brocken::Lindsay::IR::Instruction::GetElementPtr') ) {
            $loaded_type = Brocken::Lindsay::IR::Type::ptr();
        }
        else {
            return $sym;
        }
        return $builder->build_load( $loaded_type, $sym, undef, $line, $col );
    }

    # A bare local array in scalar context yields its element count, matching Perl (`my $n = @a;`, `@_`). A growable or
    # heap-promoted array carries its length in the tag-9 header, read through `array_len`; a small stack array has no
    # header, so its count is the constant the declaration folded to. In list context a bare array keeps lowering to its
    # base pointer (see `lower_var_ref`), which is what `for`, slices, and `builtin::indexed` consume.
    method lower_array_length($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        if ( $ast->name eq 'ARGV' ) {
            $uses_process_state = 1;
            my $arr = $self->_process_container_ptr( 'get_process_argv_value', $line, $col );
            return $builder->build_call( $self->_reflect_runtime('array_len'), [$arr], undef, $line, $col );
        }
        my $key = '@' . $ast->name;
        my $sym = $symbols->{$key};
        Carp::croak( "Unknown array variable '$key' at " . $self->_loc($ast) ) unless $sym;
        my $i64 = Brocken::Lindsay::IR::Type::i64();

        # A stack array is not RC-tracked and its count is known at compile time.
        if ( !$needs_rc->{$key} ) {
            my $count = $array_counts->{$key};
            Carp::croak( "The length of '\@" . $ast->name . "' is not known at compile time at " . $self->_loc($ast) ) unless defined $count;
            return Brocken::Lindsay::IR::Constant->new( type => $i64, value => $count );
        }

        # A heap array's slot holds the tag-9 base pointer; its length is the count field at +8.
        my $base = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $sym, undef, $line, $col );
        return $builder->build_call( $self->_reflect_runtime( 'array_len', $ast, $line, $col ), [$base], undef, $line, $col );
    }

    # == Hashes ==
    # A local `%h` is a `ptr` slot holding a tag-8 table (or null). Element access is `%h{key}`: the key is lowered to
    # a NUL-terminated string pointer (a string literal stays rodata, another string passes through, a dynamic box is
    # unboxed to its String payload, and an integer is stringified), and the value is always a dynamic box. The table
    # owns its values; hash_release cascades them at scope exit. The keys are borrowed, so a key must outlive the
    # entry -- rodata literals and the fresh managed buffers an integer key makes always do.
    method _lower_hash_decl($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        Carp::croak( "A local \%hash must hold Any values (got '" . $ast->type . "') at " . $self->_loc($ast) ) unless $ast->type eq 'Any';
        my $ptr_type = Brocken::Lindsay::IR::Type::ptr();
        my $alloca = $builder->build_alloca( $ptr_type, $self->unique_value_name( '%' . $ast->name . '.addr' ), undef, $line, $col, $ast->name, '%' );
        $symbols->{ '%' . $ast->name }   = $alloca;
        $symbols->{ $ast->name }         = $alloca;
        $hash_var->{ $ast->name }        = 1;
        $hash_value_type->{ $ast->name } = Brocken::Lindsay::IR::Type::dynamic();
        $self->_note_rc( $ast->name );
        my $hb = $self->_hash_heap_base( $line, $col );

        if ( defined $ast->init && !$ast->postfix ) {
            Carp::croak( "A local \%hash initializer must be a hash literal at " . $self->_loc($ast) )
                unless $ast->init->isa('Brocken::Katsuro::AST::Expr::Hash');
            my $h = $self->lower_hash_expr( $ast->init );
            $builder->build_store( $h, $alloca, $line, $col );
            return;
        }

        # A postfix modifier leaves the name bound to an empty table on the skipped path, so allocate that table
        # unconditionally and only replace it with the source initializer when the condition holds.
        my $empty = $builder->build_call( $self->_reflect_runtime( 'hash_new', $ast, $line, $col ), [$hb], undef, $line, $col );
        $builder->build_store( $empty, $alloca, $line, $col );
        $self->_lower_conditional_init(
            $ast,
            sub {
                return unless defined $ast->init;
                Carp::croak( "A local \%hash initializer must be a hash literal at " . $self->_loc($ast) )
                    unless $ast->init->isa('Brocken::Katsuro::AST::Expr::Hash');
                my $h = $self->lower_hash_expr( $ast->init );
                $builder->build_store( $h, $alloca, $line, $col );
                return;
            }
        );
        return;
    }

    method _hash_heap_base( $line, $col ) {
        return $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col ) if $symbols->{'__heap_base'};
        return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
    }

    # Take an owned reference through the current ICB view so a process-owned heap can serialize the header update. A
    # function without a hidden %__heap_base (notably a core-runtime helper that receives one explicitly) gets the zero
    # sentinel and keeps the private-heap fast path; those helpers call incref_shared with their own parameter instead.
    method _build_incref( $val, $line = 0, $col = 0 ) {
        $builder->build_incref( $val, $line, $col, $self->_hash_heap_base( $line, $col ) );
    }

    # The key of an element access as a NUL-terminated string pointer.
    method _lower_hash_key( $expr, $line, $col ) {
        my $key  = $self->lower_expression($expr);
        my $kind = $key->type->kind;
        return $key if $kind eq 'ptr';

        # A dynamic key is a boxed `Any`. Reading its payload as a pointer is only right when the box holds a String;
        # an integer or float box carries its value there, so handing that payload out dereferences a small integer
        # (e.g. a closure call as a key, whose result is always a box, faults on the key `1`). Stringify through the
        # box's tag instead -- `str_sprintf("%s")` renders an int, float, String, or undef -- into a fresh
        # bump-allocated buffer. The table keeps the key pointer, so the bytes must outlive the box.
        if ( $kind eq 'dynamic' ) {
            return $builder->build_call(
                $self->_reflect_runtime( 'str_sprintf', $expr, $line, $col ),
                [ $self->_reflect_rodata('%s'), $key, $self->_hash_heap_base( $line, $col ) ],
                undef, $line, $col
            );
        }
        if ( $kind eq 'int' ) {
            return $builder->build_call(
                $self->_reflect_runtime( 'i64_to_str', $expr, $line, $col ),
                [ $self->_hash_heap_base( $line, $col ), $key ],
                undef, $line, $col
            );
        }
        Carp::croak("A hash key must be a string or integer at line $line, col $col");
    }

    # Reinterpret a raw pointer-sized IR value as a dynamic (box pointer) without boxing it: storing into a slot and
    # reading it back as `dynamic` is the same bits.
    method _reinterpret_dynamic( $val, $line, $col ) {
        my $slot = $builder->build_alloca( Brocken::Lindsay::IR::Type::ptr(), undef, undef, $line, $col );
        $builder->build_store( $val, $slot, $line, $col );
        return $builder->build_load( Brocken::Lindsay::IR::Type::dynamic(), $slot, undef, $line, $col );
    }

    # The inverse: read a box pointer as the plain i64 the tag-9 array mutators take. The runtime treats an `Any`
    # element and an i64 element identically (both are one 8-byte slot), so a managed-element array can reuse the i64
    # helpers once its box pointers are reinterpreted as i64 -- the reference counting around the call is what differs.
    method _reinterpret_to_i64( $val, $line, $col ) {
        my $slot = $builder->build_alloca( Brocken::Lindsay::IR::Type::i64(), undef, undef, $line, $col );
        $builder->build_store( $val, $slot, $line, $col );
        return $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $slot, undef, $line, $col );
    }

    # `exists %h{key}`: a boolean membership test. It returns i1 directly, so it drops into a condition without the
    # truthiness round-trip a boxed value would need, and it touches no reference counts -- the key is borrowed and
    # nothing is read out of the value slot.
    method lower_exists($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $arg = $ast->expr;
        Carp::croak( "exists expects a hash element like %h{key} at " . $self->_loc($ast) )
            unless $arg->isa('Brocken::Katsuro::AST::Expr::HashIndex');
        my $h    = $self->lower_expression( $arg->hash );
        my $key  = $self->_lower_hash_key( $arg->key, $line, $col );
        my $has  = $builder->build_call( $self->_reflect_runtime( 'hash_has', $ast, $line, $col ), [ $h, $key ], undef, $line, $col );
        my $zero = Brocken::Lindsay::IR::Constant->new( type => $has->type, value => 0 );
        return $builder->build_icmp( 'ne', $has, $zero, undef, $line, $col );
    }

    # `defined EXPR`: true when the value is not undef. Only a pointer-shaped value can be undefined -- a `String` or
    # class reference, or an `Any` box -- so those test against null. A native int, float, or bool has no undefined
    # value (`defined 0` is true, as in Perl), so it folds to a constant true. This is the null test, not the
    # truthiness test: `defined "0"` is true even though `"0"` is false in a condition.
    method lower_defined($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $val  = $self->lower_expression( $ast->expr );
        my $kind = $val->type->kind;
        return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i1(), value => 1 )
            unless $kind eq 'ptr' || $kind eq 'dynamic';
        my $zero = Brocken::Lindsay::IR::Constant->new( type => $val->type, value => 0 );
        return $builder->build_icmp( 'ne', $val, $zero, undef, $line, $col );
    }

    # `delete %h{key}`: remove the entry and hand back the value that was there as a boxed `Any`, or undef (a null box)
    # when the key was absent. `hash_delete` transfers the reference the table held to the caller, so the result is an
    # *owned* dynamic call result: as a discarded statement it is released, and a slot that stores it consumes the
    # reference instead of taking a second one. The callee is a synthetic declaration whose return type is `dynamic`
    # rather than the runtime's `ptr` -- the ABI shape is identical (a box pointer is a pointer-sized value in the
    # integer return register), and it is what marks the call as an owned dynamic return to the reference counting.
    method lower_delete($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $arg = $ast->expr;
        Carp::croak( "delete expects a hash element like %h{key} at " . $self->_loc($ast) )
            unless $arg->isa('Brocken::Katsuro::AST::Expr::HashIndex');
        my $h   = $self->lower_expression( $arg->hash );
        my $key = $self->_lower_hash_key( $arg->key, $line, $col );
        my $hb  = $self->_hash_heap_base( $line, $col );
        my $rt  = $self->_reflect_runtime( 'hash_delete', $ast, $line, $col );
        my $fn
            = Brocken::Lindsay::IR::Function->new( name => $rt->name, return_type => Brocken::Lindsay::IR::Type::dynamic(), params => $rt->params );
        $returns_owned->{ $fn->name } = 1;
        return $builder->build_call( $fn, [ $hb, $h, $key ], undef, $line, $col );
    }

    # `keys %h` / `values %h` (spec 6.2): a tag-7 list, in insertion order, of the table's keys (as String boxes) or
    # its stored value boxes. The result is a plain list pointer -- the same `ptr` a `for my $k (...)` loop or a list
    # declaration walks -- so there is nothing to box or unbox. The operand must be a local hash variable.
    method lower_hash_keys($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $op          = $ast->op;
        my $arg         = $ast->expr;
        my $is_hash_ref = $arg->isa('Brocken::Katsuro::AST::Expr::PostDeref') && $arg->form eq '%*';
        Carp::croak( "$op expects a hash variable like %h at " . $self->_loc($ast) )
            unless ( $arg->isa('Brocken::Katsuro::AST::Expr::Var') && $arg->sigil eq '%' ) || $is_hash_ref;
        my $h  = $self->lower_expression($arg);
        my $hb = $self->_hash_heap_base( $line, $col );
        my $fn = $self->_reflect_runtime( $op eq 'keys' ? 'hash_keys' : 'hash_values', $ast, $line, $col );
        return $builder->build_call( $fn, [ $hb, $h ], undef, $line, $col );
    }

    # `each %h` as a plain expression (spec 6.2): one `(key, value)` pair, or an empty list once the walk is done. It
    # shares `keys`/`values`'s shape -- a tag-7 list pointer -- so it drops straight into a list declaration
    # (`my ($k, $v) = each %h;`) or a `for` (which the loop lowering special-cases; see `lower_for_each`).
    method lower_hash_each($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $arg         = $ast->expr;
        my $is_hash_ref = $arg->isa('Brocken::Katsuro::AST::Expr::PostDeref') && $arg->form eq '%*';
        Carp::croak( "each expects a hash variable like %h at " . $self->_loc($ast) )
            unless ( $arg->isa('Brocken::Katsuro::AST::Expr::Var') && $arg->sigil eq '%' ) || $is_hash_ref;
        my $h  = $self->lower_expression($arg);
        my $hb = $self->_hash_heap_base( $line, $col );
        return $builder->build_call( $self->_reflect_runtime( 'hash_each', $ast, $line, $col ), [ $hb, $h ], undef, $line, $col );
    }

    # `undef` as a value: the null box (Type Tag 0). `defined` sees it as undefined, truthiness as false, and
    # `maybe_convert_type` turns it into a native zero or a null pointer at whatever slot consumes it.
    method lower_undef($ast) {
        return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::dynamic(), value => 0 );
    }

    # `undef($x)` / `undef $x` / `undef(@a)` / `undef(%h)` (spec 3.3): reset a target to the undefined state. A
    # scalar -- a variable, field, or array element -- is exactly `$x = undef`, so the assignment lowering, and its
    # reference counting, is reused. A whole array or hash is emptied in place: the container keeps its identity and
    # only its contents are dropped.
    method lower_undef_op($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $target = $ast->expr;
        if ( $target->isa('Brocken::Katsuro::AST::Expr::Var') && $target->sigil eq '%' ) {
            return $self->lower_undef_hash( $ast, $target, $line, $col );
        }
        if ( $target->isa('Brocken::Katsuro::AST::Expr::Var') && $target->sigil eq '@' ) {
            return $self->lower_undef_array( $ast, $target, $line, $col );
        }
        my $null = Brocken::Katsuro::AST::Expr::Undef->new( file => $ast->file, line => $line, col => $col );
        my $assign
            = Brocken::Katsuro::AST::Stmt::Assign->new( file => $ast->file, line => $line, col => $col, target => $target, expr => $null, op => '=' );
        $self->lower_assign($assign);
        return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::dynamic(), value => 0 );
    }

    # `undef %h`: release the table's stored values (`hash_release` cascades them and drops the slot's reference) and
    # install a fresh empty table. The hash keeps its identity; only its contents change.
    method lower_undef_hash( $ast, $target, $line, $col ) {
        my $key  = '%' . $target->name;
        my $slot = $symbols->{$key} // $symbols->{ $target->name };
        Carp::croak( "Unknown hash variable '$key' at " . $self->_loc($ast) ) unless $slot;
        my $hb  = $self->_hash_heap_base( $line, $col );
        my $old = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $slot, undef, $line, $col );
        $builder->build_call( $self->_reflect_runtime( 'hash_release', $ast, $line, $col ), [ $hb, $old ], undef, $line, $col );
        my $new = $builder->build_call( $self->_reflect_runtime( 'hash_new', $ast, $line, $col ), [$hb], undef, $line, $col );
        $builder->build_store( $new, $slot, $line, $col );
        return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::dynamic(), value => 0 );
    }

    # `undef @a`: empty the array in place. A managed (`Any`) heap array drops one reference per element; a plain
    # element array owns nothing, so only its length falls to zero. A small fixed array lives on the stack and has its
    # elements zeroed directly (a native slot has no undefined state).
    method lower_undef_array( $ast, $target, $line, $col ) {
        my $key = '@' . $target->name;
        my $sym = $symbols->{$key} // $symbols->{ $target->name };
        Carp::croak( "Unknown array variable '$key' at " . $self->_loc($ast) ) unless $sym;
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        if ( $needs_rc->{$key} ) {
            my $arr = $builder->build_load( $ptr, $sym, undef, $line, $col );
            if ( $array_owned_elem->{$key} ) {
                my $hb = $self->_hash_heap_base( $line, $col );
                $builder->build_call( $self->_reflect_runtime( 'array_clear', $ast, $line, $col ), [ $hb, $arr ], undef, $line, $col );
            }
            else {
                my $count_addr = $builder->build_gep(
                    Brocken::Lindsay::IR::Type::i8(),
                    $arr,  [ Brocken::Lindsay::IR::Constant->new( type => $i64, value => 8 ) ],
                    undef, $line, $col
                );
                $builder->build_store( Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ), $count_addr, $line, $col );
            }
        }
        else {
            my $count = $array_counts->{$key};
            Carp::croak( "undef of a stack array of unknown length at " . $self->_loc($ast) ) unless defined $count;
            my $elem_type = $array_elem_types->{$key} // $i64;
            my $zero      = Brocken::Lindsay::IR::Constant->new( type => $elem_type, value => $elem_type->kind eq 'float' ? 0.0 : 0 );
            for my $i ( 0 .. $count - 1 ) {
                my $idx  = Brocken::Katsuro::AST::Expr::Const->new( file => $ast->file, line => $line, col => $col, value => $i, type => 'Int' );
                my $addr = $self->lower_array_addr(
                    Brocken::Katsuro::AST::Expr::ArrayIndex->new( file => $ast->file, line => $line, col => $col, array => $target, index => $idx ) );
                $builder->build_store( $zero, $addr, $line, $col );
            }
        }
        return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::dynamic(), value => 0 );
    }

    # `%h{key}` read: the stored box pointer, reinterpreted as a dynamic value. `%ENV` is the exception: the entries
    # built from the process environment hold raw String pointers, not boxes, so reinterpreting one as a box would read
    # garbage as its tag and route an ordinary string compare through the C `sprintf` stringifier.
    method lower_hash_index($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $h    = $self->lower_expression( $ast->hash );
        my $key  = $self->_lower_hash_key( $ast->key, $line, $col );
        my $val  = $builder->build_call( $self->_reflect_runtime( 'hash_get', $ast, $line, $col ), [ $h, $key ], undef, $line, $col );
        my $hash = $ast->hash;
        return $val if $hash->isa('Brocken::Katsuro::AST::Expr::Var') && $hash->sigil eq '%' && $hash->name eq 'ENV';
        return $self->_reinterpret_dynamic( $val, $line, $col );
    }

    # The slot holding a hash expression's table pointer. For `%h` it is the hash variable's own slot; for a hash
    # reference (`$r->{key}`) it is the reference variable's slot, which must be updated when a set grows the table.
    method _hash_slot_for($hash_expr) {
        if ( $hash_expr->isa('Brocken::Katsuro::AST::Expr::PostDeref') && $hash_expr->form eq '%*' ) {
            my $operand = $hash_expr->operand;
            return $symbols->{ $operand->name } if $operand->isa('Brocken::Katsuro::AST::Expr::Var') && $symbols->{ $operand->name };
        }
        return $symbols->{ '%' . $hash_expr->name } // $symbols->{ $hash_expr->name } if $hash_expr->isa('Brocken::Katsuro::AST::Expr::Var');
        return undef;
    }

    # `%h{key} = value`: box the value, take an owned reference for the table, store through hash_set, and write the
    # table pointer back into the slot -- a grow may have moved it.
    method _lower_hash_store( $target, $rhs_ast, $line, $col, $op = '=' ) {
        my $h   = $self->lower_expression( $target->hash );
        my $key = $self->_lower_hash_key( $target->key, $line, $col );
        if ( $op eq '//=' || $op eq '||=' ) {
            my $existing = $builder->build_call( $self->_reflect_runtime( 'hash_get', $target, $line, $col ), [ $h, $key ], undef, $line, $col );
            $existing = $self->_reinterpret_dynamic( $existing, $line, $col );
            my $is_absent   = $self->_orassign_should_store( $existing, Brocken::Lindsay::IR::Type::dynamic(), $op, $line, $col );
            my $func        = $current_func;
            my $store_block = $func->append_block( $self->unique_block_name('hash_orassign') );
            my $merge_block = $func->append_block( $self->unique_block_name('hash_orassign_end') );
            $builder->position_at_end($current_block);
            $builder->build_cond_br( $is_absent, $store_block, $merge_block, $line, $col );
            $builder->position_at_end($store_block);
            $current_block = $store_block;
            my $raw = $self->lower_expression($rhs_ast);
            my $val = $self->maybe_convert_type( $raw, Brocken::Lindsay::IR::Type::dynamic(), $line, $col );
            $self->_build_incref( $val, $line, $col ) unless $self->_owned_call_result($raw);
            my $hb = $self->_hash_heap_base( $line, $col );
            my $new
                = $builder->build_call( $self->_reflect_runtime( 'hash_set', $target, $line, $col ), [ $hb, $h, $key, $val ], undef, $line, $col );
            my $slot = $self->_hash_slot_for( $target->hash );
            Carp::croak( "A hash element store needs a variable at " . $self->_loc($target) ) unless $slot;
            $builder->build_store( $new, $slot, $line, $col );
            $builder->build_br( $merge_block, $line, $col );
            $builder->position_at_end($merge_block);
            $current_block = $merge_block;
            return;
        }
        my $raw;
        if ( $op eq '=' ) {
            $raw = $self->lower_expression($rhs_ast);
        }
        else {
            my $base_op = substr( $op, 0, -1 );
            my $lhs_val = $builder->build_call( $self->_reflect_runtime( 'hash_get', $target, $line, $col ), [ $h, $key ], undef, $line, $col );
            $lhs_val = $self->_reinterpret_dynamic( $lhs_val, $line, $col );
            my $rhs_val = $self->lower_expression($rhs_ast);
            $raw = $self->_emit_binop_ir( $lhs_val, $rhs_val, $base_op, $line, $col, $target );
        }
        my $val = $self->maybe_convert_type( $raw, Brocken::Lindsay::IR::Type::dynamic(), $line, $col );
        $self->_build_incref( $val, $line, $col ) unless $self->_owned_call_result($raw);
        my $hb   = $self->_hash_heap_base( $line, $col );
        my $new  = $builder->build_call( $self->_reflect_runtime( 'hash_set', $target, $line, $col ), [ $hb, $h, $key, $val ], undef, $line, $col );
        my $slot = $self->_hash_slot_for( $target->hash );
        Carp::croak( "A hash element store needs a variable at " . $self->_loc($target) ) unless $slot;
        $builder->build_store( $new, $slot, $line, $col );
        return;
    }

    # `%h = %g`, `%h = (%h1, %h2)`, `%h = (%g, a => 1)`: whole-table assignment. The named source tables are copied, in
    # order, into a fresh table that replaces the slot's old one. Copying rather than aliasing matches Perl's
    # copy-on-assign, and it is the only thing that works for `%h = (%h, %g)` -- the previous path stored the RHS list
    # pointer straight into the hash slot, so every later read walked a tag-7 list as if it were a tag-8 table. Later
    # sources overwrite an earlier duplicate key while the key keeps the position of its first insertion (hash_set's
    # replace branch). The old table is released only after the fresh one is built, so a source that is %h itself is
    # still readable. Returns true when the shape was a whole-hash assignment and the caller should not fall through.
    method _lower_hash_assign( $target, $rhs, $line, $col ) {
        my $slot = $symbols->{ '%' . $target->name } // $symbols->{ $target->name };
        return 0 unless $slot;
        my @sources;
        my $rhs_u = $rhs->isa('Brocken::Katsuro::AST::Expr::Paren') ? $rhs->expr : $rhs;
        if ( my $single = $self->_hash_source($rhs_u) ) {
            push @sources, $single;
        }
        elsif ( $rhs_u->isa('Brocken::Katsuro::AST::Expr::List') ) {
            for my $el ( $rhs_u->elements->@* ) {
                my $eu  = $el->isa('Brocken::Katsuro::AST::Expr::Paren') ? $el->expr : $el;
                my $src = $self->_hash_source($eu) or
                    Carp::croak( "A hash assignment list may hold only hash variables or hash literals at " . $self->_loc($el) );
                push @sources, $src;
            }
        }
        else {
            return 0;
        }
        my $ptr     = Brocken::Lindsay::IR::Type::ptr();
        my $hb      = $self->_hash_heap_base( $line, $col );
        my $old     = $builder->build_load( $ptr, $slot, undef, $line, $col );
        my $new     = $builder->build_call( $self->_reflect_runtime( 'hash_new', $target, $line, $col ), [$hb], undef, $line, $col );
        my $merge   = $self->_reflect_runtime( 'hash_merge',   $target, $line, $col );
        my $release = $self->_reflect_runtime( 'hash_release', $target, $line, $col );
        for my $src (@sources) {
            my ( $table, $staged );
            if ( $src->{kind} eq 'literal' ) {
                $table  = $self->lower_hash_expr( $src->{expr} );
                $staged = 1;
            }
            else {
                $table  = $self->lower_expression( $src->{expr} );
                $staged = 0;
            }
            $new = $builder->build_call( $merge, [ $hb, $new, $table ], undef, $line, $col );

            # A literal table is only a staging area: hash_merge took its own reference to each value, so drop it now.
            $builder->build_call( $release, [ $hb, $table ], undef, $line, $col ) if $staged;
        }
        $builder->build_store( $new, $slot, $line, $col );
        $builder->build_call( $release, [ $hb, $old ], undef, $line, $col );
        return 1;
    }

    # The source a whole-hash assignment names: a hash variable (copied) or a hash literal (built). Anything else is not
    # a table, and the caller rejects it rather than storing a non-table pointer into the hash slot.
    method _hash_source($expr) {
        return undef unless defined $expr && ref $expr;
        return { kind => 'var', expr => $expr } if $expr->isa('Brocken::Katsuro::AST::Expr::Var') && $expr->sigil eq '%';
        return { kind => 'literal', expr => $expr } if $expr->isa('Brocken::Katsuro::AST::Expr::Hash');
        return undef;
    }

    # `@h{@keys}` (spec 6.2): a hash slice read. The `@h` target names the hash by its name (the value is held in the
    # `%h` slot), the keys inside the braces become a tag-7 list of raw key pointers, and `hash_slice` answers a tag-7
    # list of the values for those keys in order -- the null box for a key the table does not hold.
    method lower_hash_slice($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $slot = $self->_hash_slice_slot( $ast, $line, $col );
        my $h    = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $slot, undef, $line, $col );
        my $keys = $self->_lower_hash_slice_keys( $ast, $line, $col );
        my $hb   = $self->_hash_heap_base( $line, $col );
        return $builder->build_call( $self->_reflect_runtime( 'hash_slice', $ast, $line, $col ), [ $hb, $h, $keys ], undef, $line, $col );
    }

    # `@h{@keys} = @vals` (spec 6.2): a hash slice store. Each key takes the value in the matching position; a key past
    # the end of the values list is set to undef, and an extra value is ignored. The table may grow, so the fresh
    # pointer is written back into the hash slot. Only a plain `=` is a slice store.
    method _lower_hash_slice_store( $target, $rhs_ast, $line, $col, $op ) {
        Carp::croak("A hash slice supports only plain assignment at line $line, col $col") unless $op eq '=';
        my $slot = $self->_hash_slice_slot( $target, $line, $col );
        my $h    = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $slot, undef, $line, $col );
        my $keys = $self->_lower_hash_slice_keys( $target, $line, $col );
        my $vals = $self->_lower_hash_slice_values( $rhs_ast, $line, $col );
        my $hb   = $self->_hash_heap_base( $line, $col );
        my $new  = $builder->build_call( $self->_reflect_runtime( 'hash_slice_set', $target, $line, $col ), [ $hb, $h, $keys, $vals ], undef, $line,
            $col );
        $builder->build_store( $new, $slot, $line, $col );
        return;
    }

    # A slice target is an `@name` variable, but the table itself lives in the `%name` slot (the two share the symbol
    # for a local hash). Resolve that slot, or fail if no local hash by that name exists.
    method _hash_slice_slot( $ast, $line, $col ) {
        my $name = $ast->hash->name;
        my $slot = $symbols->{ '%' . $name } // $symbols->{$name};
        Carp::croak( "Unknown hash variable '%$name' at " . $self->_loc($ast) ) unless $slot;
        return $slot;
    }

    # The keys of a slice as a tag-7 list of raw NUL-terminated key pointers. The brace contents are a comma list of
    # key expressions; a single local array operand is unrolled into its elements, which (like `for`) needs a
    # compile-time length.
    method _lower_hash_slice_keys( $ast, $line, $col ) {
        my @key_exprs = $ast->keys->@*;
        if ( @key_exprs == 1 && $self->_is_local_array( $key_exprs[0] ) ) {
            @key_exprs = $self->_array_element_exprs( $key_exprs[0], $line, $col );
        }
        my @key_ptrs = map { $self->_lower_hash_key( $_, $line, $col ) } @key_exprs;
        return $self->_lower_ptr_list( \@key_ptrs, $line, $col );
    }

    # The right-hand side of a slice store as a tag-7 list of boxed values. A comma list, a parenthesized list, or a
    # single local array (unrolled) is accepted; any other expression is treated as a one-element list, so a lone
    # scalar (`@h{"a"} = 5`) works.
    method _lower_hash_slice_values( $rhs, $line, $col ) {
        my $expr = $rhs;
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Paren') ) {
            my $inner    = $expr->expr;
            my @elements = $self->_is_local_array($inner) ? $self->_array_element_exprs( $inner, $line, $col ) : ($inner);
            $expr = Brocken::Katsuro::AST::Expr::List->new( file => $inner->file, line => $inner->line, col => $inner->col, elements => \@elements );
        }
        elsif ( $self->_is_local_array($expr) ) {
            my @elements = $self->_array_element_exprs( $expr, $line, $col );
            $expr = Brocken::Katsuro::AST::Expr::List->new( file => $expr->file, line => $expr->line, col => $expr->col, elements => \@elements );
        }
        elsif ( !$expr->isa('Brocken::Katsuro::AST::Expr::List') ) {
            $expr = Brocken::Katsuro::AST::Expr::List->new( file => $expr->file, line => $expr->line, col => $expr->col, elements => [$expr] );
        }
        return $self->lower_list_expr($expr);
    }

    # A tag-7 list whose slots hold raw pointer values, with no boxing. The list is bump-allocated and never freed,
    # exactly like the lists `lower_list_expr` builds.
    method _lower_ptr_list( $values, $line, $col ) {
        my $i64_type   = Brocken::Lindsay::IR::Type::i64();
        my $count      = scalar @$values;
        my $hb         = $self->_hash_heap_base( $line, $col );
        my $total_size = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 16 + $count * 8 );
        my $bump_alloc = $functions->{'Brocken::Runtime::bump_alloc'};
        Carp::croak("Runtime function bump_alloc not found at line $line, col $col") unless $bump_alloc;
        my $list_ptr = $builder->build_call( $bump_alloc, [ $hb, $total_size ], undef, $line, $col );
        $builder->build_store( Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 7 << 24 ), $list_ptr, $line, $col );
        my $count_addr = $builder->build_add( $list_ptr, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 8 ), undef, $line, $col );
        $builder->build_store( Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => $count ), $count_addr, $line, $col );

        for my $i ( 0 .. $#$values ) {
            my $elem_addr
                = $builder->build_add( $list_ptr, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 16 + $i * 8 ), undef, $line,
                $col );
            $builder->build_store( $values->[$i], $elem_addr, $line, $col );
        }
        return $list_ptr;
    }

    # `push @a, v...`, `pop @a`, `shift @a`, `unshift @a, v...` (spec 6.1). These mutate a *growable* local array --
    # one declared without a compile-time element count (`my [i64] @a;` or `my [i64; $n] @a;`), which is therefore
    # heap-backed with the tag-9 header the runtime helpers need. Growth re-allocates the block, so push/unshift store
    # the fresh base back into the array's slot and answer the new element count; pop/shift mutate the count in place
    # and answer the removed element (0 when the array is empty).
    #
    # Both `i64` and managed (`Any`) element arrays are wired up. A managed element is a box pointer the array owns, so
    # push/unshift take a reference to each inserted box (unless the value already carries one) and pop/shift hand the
    # removed box's reference to the caller -- the tag-9 mutators themselves are element-size agnostic (one 8-byte slot
    # either way), so the box pointers are simply reinterpreted as the i64 the helpers take. `splice` stays i64-only.
    method lower_array_op($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $op    = $ast->op;
        my $array = $ast->array;
        Carp::croak( "$op expects a local array variable at " . $self->_loc($ast) )
            unless $array->isa('Brocken::Katsuro::AST::Expr::Var') && $array->sigil eq '@';
        my $key  = '@' . $array->name;
        my $slot = $symbols->{$key};
        Carp::croak( "Unknown array variable '$key' at " . $self->_loc($ast) ) unless $slot;
        my $elem_type = $growable_arrays->{$key};
        Carp::croak( "$op needs a growable array; declare $key without a compile-time element count (e.g. `my [i64] $key;`) at " . $self->_loc($ast) )
            unless defined $elem_type;
        Carp::croak( "$op currently supports only i64 or Any element arrays, but $key holds $elem_type at " . $self->_loc($ast) )
            unless $elem_type eq 'i64' || $elem_type eq 'Any';
        my $managed = $elem_type eq 'Any';
        my $ptr     = Brocken::Lindsay::IR::Type::ptr();
        my $i64     = Brocken::Lindsay::IR::Type::i64();
        my $hb      = $self->_hash_heap_base( $line, $col );

        if ( $op eq 'push' || $op eq 'unshift' ) {
            my $grow = $self->_reflect_runtime( $op eq 'push' ? 'array_push_i64' : 'array_unshift_i64', $ast, $line, $col );
            my @vals
                = $managed ?
                map { $self->_box_owned_value( $self->lower_expression($_), $line, $col ) } $ast->args->@* :
                map { $self->maybe_convert_type( $self->lower_expression($_), $i64, $line, $col, 1 ) } $ast->args->@*;

            # `unshift @a, 1, 2` yields (1, 2, @a): insert from the last value back so each one lands ahead of the
            # previous, matching Perl's argument order.
            @vals = reverse @vals if $op eq 'unshift';
            my $base = $builder->build_load( $ptr, $slot, undef, $line, $col );
            for my $v (@vals) {

                # A managed element is stored as its box pointer, reinterpreted to the i64 slot the mutator writes; the
                # reference `_box_owned_value` took is what `array_release` drops at scope exit.
                my $stored = $managed ? $self->_reinterpret_to_i64( $v, $line, $col ) : $v;
                $base = $builder->build_call( $grow, [ $hb, $base, $stored ], undef, $line, $col );

                # The grow returned a fresh block (refcount 1); point the array's slot at it before the next step.
                $builder->build_store( $base, $slot, $line, $col );
            }
            return $builder->build_call( $self->_reflect_runtime( 'array_len', $ast, $line, $col ), [$base], undef, $line, $col );
        }
        if ( $op eq 'splice' ) {
            Carp::croak( "splice is only supported for i64 element arrays, but $key holds $elem_type at " . $self->_loc($ast) ) if $managed;
            my @args = $ast->args->@*;
            Carp::croak( "splice expects an offset at " . $self->_loc($ast) ) unless @args >= 1;
            my $splice = $self->_reflect_runtime( 'array_splice_i64', $ast, $line, $col );
            my $offset = $self->maybe_convert_type( $self->lower_expression( $args[0] ), $i64, $line, $col, 1 );

            # A second argument is the length; without one, everything from the offset to the end is removed. The flag
            # keeps an explicit length of 0 (insert-only) distinct from the omitted-length spelling.
            my $has_length = @args >= 2 ? 1                                                                                   : 0;
            my $length = $has_length ? $self->maybe_convert_type( $self->lower_expression( $args[1] ), $i64, $line, $col, 1 ) : $self->_const_i64(0);
            my @vals   = map { $self->maybe_convert_type( $self->lower_expression($_), $i64, $line, $col, 1 ) } @args[ 2 .. $#args ];

            # The insert values travel as one contiguous i64 block on the caller's stack; with no values, a null pointer
            # and a count of zero keep the runtime helper from dereferencing anything.
            my ( $vals_ptr, $nvals );
            if (@vals) {
                my $vals_slot = $builder->build_alloca( $i64, undef, scalar @vals, $line, $col );
                for my $i ( 0 .. $#vals ) {
                    my $elem = $builder->build_gep( $i64, $vals_slot, [ $self->_const_i64($i) ], undef, $line, $col );
                    $builder->build_store( $vals[$i], $elem, $line, $col );
                }
                $vals_ptr = $vals_slot;
                $nvals    = $self->_const_i64( scalar @vals );
            }
            else {
                $vals_ptr = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
                $nvals    = $self->_const_i64(0);
            }
            return $builder->build_call( $splice, [ $hb, $slot, $offset, $length, $self->_const_i64($has_length), $vals_ptr, $nvals ],
                undef, $line, $col );
        }
        my $rt_name = $op eq 'pop' ? 'array_pop_i64' : 'array_shift_i64';
        my $base    = $builder->build_load( $ptr, $slot, undef, $line, $col );
        if ($managed) {

            # The removed box's reference moves from the array to the caller, so the result is an *owned* dynamic value:
            # as a discarded statement it is released, and a slot that stores it consumes the reference. The callee is a
            # synthetic declaration whose return type is `dynamic` rather than the runtime's `i64` -- the ABI shape is
            # identical (a box pointer is a pointer-sized value in the integer return register), and it is what marks the
            # call as an owned dynamic return to the reference counting.
            my $rt = $self->_reflect_runtime( $rt_name, $ast, $line, $col );
            my $fn = Brocken::Lindsay::IR::Function->new( name => $rt->name, return_type => Brocken::Lindsay::IR::Type::dynamic(),
                params => $rt->params );
            $returns_owned->{ $fn->name } = 1;
            return $builder->build_call( $fn, [$base], undef, $line, $col );
        }
        my $shrink = $self->_reflect_runtime( $rt_name, $ast, $line, $col );
        return $builder->build_call( $shrink, [$base], undef, $line, $col );
    }

    # Whether a list operator's source is a tag-7 list rather than a growable i64 array. `keys`/`values` and an array
    # slice answer a tag-7 list, a list literal answers one, and a nested list operator answers one exactly when its own
    # source does; every other operand (notably a growable array variable) takes the i64-array path. An array reference
    # postderef also answers a tag-7 list in list context, so `map { ... } $r->@*` must be lowered with `_list_ctx` set;
    # otherwise the `@*` reads a length and that integer is handed to the helper as a list base.
    method _list_op_list_operand($expr) {
        return 0 unless ref $expr;
        return 1 if $expr->isa('Brocken::Katsuro::AST::Expr::HashKeys');
        return 1 if $expr->isa('Brocken::Katsuro::AST::Expr::HashSlice');
        return 1 if $expr->isa('Brocken::Katsuro::AST::Expr::ArraySlice');
        return 1 if $expr->isa('Brocken::Katsuro::AST::Expr::PostDeref') && ( $expr->form eq '@*' || $expr->form eq '@[]' || $expr->form eq '@{}' );
        return 1 if $expr->isa('Brocken::Katsuro::AST::Expr::List');
        return $self->_list_op_list_operand( $expr->list ) if $expr->isa('Brocken::Katsuro::AST::Expr::ListOp');
        return 0;
    }

    # `map { BODY } @a` / `grep { BODY } @a`. The block was wrapped by the parser in an anonymous sub binding `$_`; the
    # closure pre-pass has already hoisted it, so lowering it here yields the closure value. The matching runtime
    # helper walks the array, calls the closure once per element through the uniform boxed `Any` ABI, and answers a
    # fresh growable array. Like the array mutators, the source must be a growable i64 array: a stack array carries no
    # element count for the helper to read, and the helper stores raw i64 elements.
    #
    # A tag-7 list source -- `keys`/`values`, an array slice, a list literal, or a nested list operator over one of
    # those -- instead takes the `list_map`/`list_grep`/`list_sort` helpers, which walk boxes. The two families differ
    # only in how an element is stored; the closure ABI is the same.
    method lower_list_op($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $op   = $ast->op;
        my $list = $ast->list;
        if ( $self->_list_op_list_operand($list) ) {

            # The operand sits in list context: an array slice there yields its whole tag-7 list, not its last
            # element, which is what `list_map`/`list_grep`/`list_sort` walk.
            my $saved_ctx = $_list_ctx;
            $_list_ctx = 1;
            my $base = $self->lower_expression($list);
            $_list_ctx = $saved_ctx;
            my $hb      = $self->_hash_heap_base( $line, $col );
            my $closure = $self->lower_expression( $ast->block );
            my $rt      = $self->_reflect_runtime( $op eq 'map' ? 'list_map' : $op eq 'grep' ? 'list_grep' : 'list_sort', $ast, $line, $col );
            return $builder->build_call( $rt, [ $hb, $base, $closure ], undef, $line, $col );
        }
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        my $base;
        if ( $list->isa('Brocken::Katsuro::AST::Expr::Var') && $list->sigil eq '@' ) {
            my $key  = '@' . $list->name;
            my $slot = $symbols->{$key};
            Carp::croak( "Unknown array variable '$key' at " . $self->_loc($ast) ) unless $slot;
            my $elem_type = $growable_arrays->{$key};
            Carp::croak(
                "$op needs a growable array; declare $key without a compile-time element count (e.g. `my [i64] $key;`) at " . $self->_loc($ast) )
                unless defined $elem_type;
            Carp::croak( "$op currently supports only i64 element arrays, but $key holds $elem_type at " . $self->_loc($ast) )
                unless $elem_type eq 'i64';
            $base = $builder->build_load( $ptr, $slot, undef, $line, $col );
        }
        else {
            # A nested `map`/`grep` (or any expression that yields a tag-9 array) feeds the next stage directly.
            $base = $self->lower_expression($list);
        }
        my $hb      = $self->_hash_heap_base( $line, $col );
        my $closure = $self->lower_expression( $ast->block );
        my $fn      = $self->_reflect_runtime( $op eq 'map' ? 'array_map' : $op eq 'grep' ? 'array_grep' : 'array_sort', $ast, $line, $col );
        return $builder->build_call( $fn, [ $hb, $base, $closure ], undef, $line, $col );
    }

    method lower_array_decl($ast) {
        my $ir_type = $self->type_from_name( $ast->elem_type );

        # An omitted element count (`my [i64] @a;`) is a runtime-sized array with zero elements: it is heap-promoted
        # below and grown with push/unshift. Guarding here keeps `lower_expression` from being handed an undef node.
        my $size_val = defined $ast->size_expr ? $self->lower_expression( $ast->size_expr ) : undef;
        if ( defined $size_val ) {

            # The alloca carries the element count as an i64.  A constant folds to a constant i64 so the backends can
            # still size the frame statically; a runtime value must be an i64 too, or an untyped (`my $n = 4`) size
            # would feed the count as a *box pointer* and the dynamic alloca would carve garbage (audit 5.5).
            $size_val = $self->maybe_convert_type( $size_val, Brocken::Lindsay::IR::Type::i64(), $ast->line, $ast->col );
        }
        my $key        = '@' . $ast->name;
        my $elem_bytes = $ir_type->byte_size;
        $array_elem_types->{$key} = $ir_type;

        # A managed (`Any`) element is a box pointer the array owns: an owning store takes a reference for it and
        # `array_release` drops one per element at scope exit. Only such an array is heap-promoted below regardless of
        # size, because a stack array has no scope-exit release and its elements would leak.
        my $managed = $ir_type->kind eq 'dynamic';
        $array_owned_elem->{$key} = $managed ? 1 : 0;

        # Remember the element count when it folded to a constant, so `builtin::indexed(@a)` (and a `for` over a bare
        # array) can unroll the array at compile time. A runtime count is left undefined and those forms report that
        # they cannot seek into it.
        $array_counts->{$key} = ( defined $size_val && $size_val->isa('Brocken::Lindsay::IR::Constant') ) ? $size_val->value : undef;

        # Heap promotion: dynamic-sized arrays (and static arrays whose element count would exceed 4 KiB of stack) are
        # allocated on the Immix heap via Brocken::Runtime::alloc_array instead of the stack.  The declaration becomes a
        # pointer slot holding the tag-9 array header, RC-tracked like any fat scalar: alloc_array grants refcount 1, so
        # the scope-exit delta (block, loop iteration, function end) frees it back to the segregated free_big list,
        # which next iteration's alloc_array reuses.
        my $static_bytes = defined $size_val && $size_val->isa('Brocken::Lindsay::IR::Constant') ? $size_val->value * $elem_bytes : undef;
        my $promote      = !defined $static_bytes || $static_bytes > 4096 || $managed;
        if ($promote) {
            my $ptr_type = Brocken::Lindsay::IR::Type::ptr();
            my $slot     = $builder->build_alloca( $ptr_type, $self->unique_value_name( '%' . $key . '.heap' ),
                undef, $ast->line, $ast->col, $ast->name, $ast->elem_type );
            my $hb_alloca = $symbols->{'__heap_base'} or Carp::croak( "Heap array declaration requires __heap_base at " . $self->_loc($ast) );
            my $hb        = $builder->build_load( $ptr_type, $hb_alloca, undef, $ast->line, $ast->col );
            my $alloc_fn  = $functions->{'Brocken::Runtime::alloc_array'} or
                Carp::croak( "Runtime function alloc_array not found at " . $self->_loc($ast) );
            my $count_val       = $size_val // Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
            my $elem_size_const = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $elem_bytes );
            my $arr             = $builder->build_call( $alloc_fn, [ $hb, $count_val, $elem_size_const ], undef, $ast->line, $ast->col );
            $builder->build_store( $arr, $slot, $ast->line, $ast->col );

            # A managed array's elements must read as null boxes before the first owning store (which releases the
            # element it displaces). A recycled slab holds stale pointers, so zero the whole body here.
            if ($managed) {
                my $zero_fn = $functions->{'Brocken::Runtime::array_zero'} or
                    Carp::croak( "Runtime function array_zero not found at " . $self->_loc($ast) );
                $builder->build_call( $zero_fn, [ $arr, $count_val, $elem_size_const ], undef, $ast->line, $ast->col );
            }
            $symbols->{$key} = $slot;
            $self->_note_rc($key);

            # A runtime or omitted element count is a *growable* array: it has no compile-time length, so the
            # push/pop/shift/unshift builtins may mutate it (see lower_array_op). A constant count is fixed and rejects
            # them, which keeps the 4 KiB stack/heap threshold from leaking into the language's behaviour.
            $growable_arrays->{$key} = $ast->elem_type if !defined $static_bytes;
            return;
        }

        # A small constant-sized array stays on the stack; every other declaration was heap-promoted above.
        my $alloca = $builder->build_alloca( $ir_type, $self->unique_value_name( '%' . $key . '.addr' ),
            $size_val, $ast->line, $ast->col, $ast->name, $ast->elem_type );
        $symbols->{$key} = $alloca;

        # Array initializers are not lowered yet, so a modifier can only guard the condition's side effects. The
        # storage itself is bound in the enclosing scope whether or not the modifier runs.
        $self->_lower_conditional_init( $ast, sub { } );
    }

    # The RHS of `my (TYPE $x) = EXPR` must lower to a tag-7 list pointer. A single parenthesized operand parses as an
    # `Expr::Paren`, not a one-element `Expr::List`, so it is read back here as a one-element list; a bare local array
    # inside the parentheses is unrolled, so `my (String $s) = (@a)` takes the first element the way Perl does.
    # Anything else -- an `Expr::List`, or a bare array/scalar that lowers to a list pointer -- is left untouched.
    method _list_rhs_expr( $expr, $line, $col ) {
        return $expr unless defined $expr && $expr->isa('Brocken::Katsuro::AST::Expr::Paren');
        my $inner    = $expr->expr;
        my @elements = $self->_is_local_array($inner) ? $self->_array_element_exprs( $inner, $line, $col ) : ($inner);
        return Brocken::Katsuro::AST::Expr::List->new( file => $inner->file, line => $inner->line, col => $inner->col, elements => \@elements );
    }

    method lower_list_var_decl($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $i64_type     = Brocken::Lindsay::IR::Type::i64();
        my $dynamic_type = Brocken::Lindsay::IR::Type::dynamic();
        my @targets      = $ast->targets->@*;
        my @slots;

        # The names are bound in the enclosing scope even when a postfix modifier skips the initializer, so every
        # target gets its slot (and its deterministic zero on the skipped path) before the conditional is emitted.
        for my $t (@targets) {
            my $ir_type = $self->type_from_name( $t->{type} );
            my $alloca  = $builder->build_alloca( $ir_type, $self->unique_value_name( '%' . $t->{name} . '.addr' ), undef, $line, $col, $t->{name},
                $t->{type} );
            $symbols->{ $t->{name} } = $alloca;
            $self->_note_rc( $t->{name} ) if $t->{type} eq 'Any';
            if ( $ast->postfix ) {
                $builder->build_store( Brocken::Lindsay::IR::Constant->new( type => $ir_type, value => 0 ), $alloca, $line, $col );
            }
            push @slots, [ $t, $ir_type, $alloca ];
        }
        $self->_lower_conditional_init(
            $ast,
            sub {
                my $saved_ctx = $_list_ctx;
                $_list_ctx = 1;
                my $list_ptr = $self->lower_expression( $self->_list_rhs_expr( $ast->expr, $line, $col ) );
                $_list_ctx = $saved_ctx;
                for my $i ( 0 .. $#slots ) {
                    my ( $t, $ir_type, $alloca ) = @{ $slots[$i] };
                    my $offset    = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 16 + $i * 8 );
                    my $elem_addr = $builder->build_add( $list_ptr, $offset, undef, $line, $col );

                    # The slot already holds a box pointer (see `lower_list_expr`), so it is read as a dynamic and not
                    # boxed again. Reading it as an i64 and converting to `Any` put a second box around the first, so
                    # every unbox downstream read a pointer where it expected a payload.
                    my $elem_dyn = $builder->build_load( $dynamic_type, $elem_addr, undef, $line, $col );
                    my $elem_val = $t->{type} eq 'Any' ? $elem_dyn : $self->maybe_convert_type( $elem_dyn, $ir_type, $line, $col, 1 );
                    if ( $t->{type} eq 'Any' ) {
                        $self->_build_incref( $elem_val, $line, $col );
                    }
                    $builder->build_store( $elem_val, $alloca, $line, $col );
                }
                return;
            }
        );
        return;
    }

    # `//` is defined-or: the left operand, unless it is undefined -- the null value of a pointer-shaped or boxed type
    # (a `String`, a class reference, or an `Any` box) -- in which case the right operand.
    #
    # Only pointer-shaped values can be undefined in Brocken: a native int, float, or bool is always defined, so `//`
    # on one is simply that operand. The right operand is promoted to the type the result will carry:
    #
    #   * two pointer operands stay a `ptr` (`$s // "default"`);
    #   * anything that meets an `Any` box becomes the box, with native values boxed and a `ptr` payload keeping its
    #     pointer tag (`$earnings // $reserve // 0`);
    #   * a numeric right operand against a pointer left operand also becomes the box, since the two sides have no
    #     common native type.
    method lower_defined_or( $ast, $line, $col ) {
        my $func     = $current_func;
        my $lhs_val  = $self->lower_expression( $ast->lhs );
        my $lhs_kind = $lhs_val->type->kind;

        # Fast path for // on native machine types: they are never undefined!
        if ( $lhs_kind ne 'ptr' && $lhs_kind ne 'dynamic' ) {
            return $lhs_val;
        }

        # LHS is nullable. Result type strictly matches LHS since we assume LHS/RHS represent the same container type
        my $res_type    = $lhs_val->type;
        my $res_slot    = $builder->build_alloca( $res_type, $self->unique_value_name('%def_or_res'), undef, $line, $col );
        my $zero        = Brocken::Lindsay::IR::Constant->new( type => $res_type, value => 0 );
        my $is_undef    = $builder->build_icmp( 'eq', $lhs_val, $zero, undef, $line, $col );
        my $rhs_block   = $func->append_block( $self->unique_block_name('def_or_rhs') );
        my $merge_block = $func->append_block( $self->unique_block_name('def_or_merge') );

        # If undefined, go to RHS block. Else, store LHS and jump to merge.
        $builder->build_store( $lhs_val, $res_slot, $line, $col );
        $builder->build_cond_br( $is_undef, $rhs_block, $merge_block, $line, $col );
        $builder->position_at_end($rhs_block);
        $current_block = $rhs_block;
        my $rhs_val  = $self->lower_expression( $ast->rhs );
        my $rhs_conv = $self->maybe_convert_type( $rhs_val, $res_type, $line, $col );

        # If we converted a dynamic to ptr/native, we must release the dynamic!
        if ( $rhs_val->type->kind eq 'dynamic' && $res_type->kind ne 'dynamic' ) {
            $self->_release_owned_call_temp( $rhs_val, $line, $col );
        }
        $builder->build_store( $rhs_conv, $res_slot, $line, $col );
        $builder->build_br( $merge_block, $line, $col ) unless $current_block->terminator;
        $builder->position_at_end($merge_block);
        $current_block = $merge_block;
        return $builder->build_load( $res_type, $res_slot, undef, $line, $col );
    }

    method lower_array_addr($ast) {
        my ( $line,       $col )       = ( $ast->line, $ast->col );
        my ( $array_base, $elem_type ) = $self->_lower_array_element_base( $ast->array, $line, $col );
        my $index_val = $self->lower_expression( $ast->index );

        # An `Any` index (a boxed element read, `@a[@idx]` with an `[Any]` index array) is unboxed to its integer
        # payload before it scales the element address; a box pointer used as an index would step by the box's address.
        $index_val = $self->maybe_convert_type( $index_val, Brocken::Lindsay::IR::Type::i64(), $line, $col ) if $index_val->type->kind eq 'dynamic';
        return $builder->build_gep( $elem_type, $array_base, [$index_val], '%idx.addr', $line, $col );
    }

    # The address of element 0 of an array expression, together with the IR type each element is stored as. For a tag-9
    # heap array the 24-byte header is stepped past, so the result is the element base the runtime helpers address; a
    # small stack array's alloca is already the base. Shared by `lower_array_addr` (which adds a subscript GEP) and the
    # array-slice helpers (which hand the base straight to Brocken::Runtime::array_slice).
    method _lower_array_element_base( $array_expr, $line, $col ) {
        my $array_base;
        my $elem_type;

        # `$ARGV[i]` parses as a `$`-sigilled scalar followed by a subscript, so its base never reaches the ordinary
        # `@name` lookup. The cached process array is a tag-9 heap array like any other; step over its header to reach
        # the element area and let the caller's GEP scale by its raw String element type.
        if ( $array_expr->isa('Brocken::Katsuro::AST::Expr::Var') && $array_expr->name eq 'ARGV' ) {
            $uses_process_state = 1;
            my $arr = $self->_process_container_ptr( 'get_process_argv_value', $line, $col );
            my $hdr = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 24 );
            $array_base = $builder->build_gep( Brocken::Lindsay::IR::Type::i8(), $arr, [$hdr], undef, $line, $col );
            return ( $array_base, Brocken::Lindsay::IR::Type::ptr() );
        }
        if ( $array_expr->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            my $key = '@' . $array_expr->name;
            my $sym = $symbols->{$key};
            Carp::croak( "Unknown array variable '\@" . $array_expr->name . "' at " . $self->_loc($array_expr) ) unless $sym;

            # A field array's symbol is a struct GEP, which is how it is told apart from a local `@name` (an alloca).
            # Inline storage already sits at that GEP; a pointer array's GEP addresses the slot holding the base, so
            # the base has to be loaded. Neither carries the 24-byte heap header a runtime-sized `my [...] @a` does.
            my $is_field_gep = $sym->isa('Brocken::Lindsay::IR::Instruction::GetElementPtr') && $sym->base_type && $sym->base_type->kind eq 'struct';
            my $fd           = $is_field_gep ? $self->field_array_record( $current_class, $array_expr->name ) : undef;
            if ($fd) {
                $array_base = $fd->{inline} ? $sym : $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $sym, undef, $line, $col );
                $elem_type  = $fd->{elem_ir_type};
            }
            else {
                my $slot_type = $sym->allocated_type;
                if ( $needs_rc->{$key} ) {
                    $array_base = $builder->build_load( $slot_type, $sym, undef, $line, $col );

                    # Heap arrays carry a 24-byte header (tag/rc, count, bytes) before the elements; step past it so
                    # the element GEP below lands on element 0 rather than the header.  Stack arrays have no header.
                    my $header_off = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 24 );
                    $array_base = $builder->build_gep( Brocken::Lindsay::IR::Type::i8(), $array_base, [$header_off], undef, $line, $col );
                }
                else {
                    $array_base = $sym;
                }
                $elem_type = $array_elem_types->{$key} // $slot_type;
            }
        }
        elsif ( $array_expr->isa('Brocken::Katsuro::AST::Expr::FieldAccess') ) {
            my $class_name = $self->resolve_class_name($array_expr);
            my $fd         = $self->field_array_record( $class_name, $array_expr->field );
            if ($fd) {

                # `$obj->xs[i]`: take the field's address, then dereference a pointer slot so indexing lands on the
                # elements. An inline array is addressed directly by its GEP.
                my $field_ptr = $self->lower_field_addr($array_expr);
                $array_base = $fd->{inline} ? $field_ptr : $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $field_ptr, undef, $line, $col );
                $elem_type  = $fd->{elem_ir_type};
            }
            else {
                $array_base = $self->lower_expression($array_expr);
                $elem_type  = $array_base->type;
            }
        }
        else {
            $array_base = $self->lower_expression($array_expr);
            $elem_type  = $array_base->type;
        }
        return ( $array_base, $elem_type );
    }

    method lower_array_index($ast) {
        my $addr = $self->lower_array_addr($ast);
        return $builder->build_load( $addr->base_type, $addr, undef, $ast->line, $ast->col );
    }

    # `@a[LIST]` (spec 6.1): an array slice. In list context it is a tag-7 list of the selected elements in subscript
    # order; in scalar context Perl yields the slice's last element (`$a[LIST[-1]]`), and undef for an empty slice. The
    # subscript list is a comma list, a constant `from .. to` range, or a single local array of indices.
    #
    # The list itself is built by Brocken::Runtime::array_slice: the frontend hands it the element base, an element-kind
    # code, and a tag-7 list of raw subscripts. A base whose element kind the runtime does not handle (a narrow integer,
    # f32, i128, or a non-variable expression) falls back to unrolling the slice into one element access per subscript.
    method lower_array_slice($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my @indices = $self->_expand_array_slice_indices( $ast, $line, $col );
        return $self->lower_undef($ast) unless @indices;
        if ( !$_list_ctx ) {
            return $self->lower_array_index(
                Brocken::Katsuro::AST::Expr::ArrayIndex->new(
                    file  => $ast->file,
                    line  => $line,
                    col   => $col,
                    array => $ast->array,
                    index => $indices[-1]
                )
            );
        }
        my $kind = $self->_array_slice_runtime_kind( $ast->array );
        if ( defined $kind ) {
            my ($base)     = $self->_lower_array_element_base( $ast->array, $line, $col );
            my $index_list = $self->_lower_index_list( \@indices, $line, $col );
            my $hb         = $self->_hash_heap_base( $line, $col );
            return $builder->build_call(
                $self->_reflect_runtime( 'array_slice', $ast, $line, $col ),
                [ $hb, $base, $self->_const_i64($kind), $index_list ],
                undef, $line, $col
            );
        }
        my @elements = map {
            Brocken::Katsuro::AST::Expr::ArrayIndex->new( file => $ast->file, line => $line, col => $col, array => $ast->array, index => $_ )
        } @indices;
        return $self->lower_list_expr(
            Brocken::Katsuro::AST::Expr::List->new( file => $ast->file, line => $line, col => $col, elements => \@elements ) );
    }

    # The Brocken::Runtime::array_slice element-kind code for an array expression, or undef when the element kind is one
    # the runtime helper does not handle. Only a local variable array or a field array is classified; any other base is
    # left to the unrolled fallback, which lowers the base expression itself. Kind codes match the runtime: 0 i64,
    # 1 f64, 2 Any.
    method _array_slice_runtime_kind($array_expr) {
        my $elem_type;
        if ( $array_expr->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            my $key = '@' . $array_expr->name;
            my $sym = $symbols->{$key};
            return undef unless $sym;
            my $is_field_gep = $sym->isa('Brocken::Lindsay::IR::Instruction::GetElementPtr') && $sym->base_type && $sym->base_type->kind eq 'struct';
            my $fd = $is_field_gep ? $self->field_array_record( $current_class, $array_expr->name ) : undef;
            $elem_type = $fd ? $fd->{elem_ir_type} : $array_elem_types->{$key};
        }
        elsif ( $array_expr->isa('Brocken::Katsuro::AST::Expr::FieldAccess') ) {
            my $class_name = $self->resolve_class_name($array_expr);
            my $fd         = $self->field_array_record( $class_name, $array_expr->field );
            $elem_type = $fd ? $fd->{elem_ir_type} : undef;
        }
        else {
            return undef;
        }
        return undef unless $elem_type;
        my $kind = $elem_type->kind;
        return 0 if $kind eq 'int'   && $elem_type->bits == 64 && $elem_type->signed;
        return 1 if $kind eq 'float' && $elem_type->bits == 64;
        return 2 if $kind eq 'dynamic';
        return undef;
    }

    # A slice's subscripts as a tag-7 list of raw i64 indices, the shape the runtime slice helpers read. A dynamic (`Any`)
    # subscript is unboxed to its integer payload; a native integer is widened to i64. The list is bump-allocated and
    # never freed, exactly like every other list the compiler builds.
    method _lower_index_list( $index_exprs, $line, $col ) {
        my $i64  = Brocken::Lindsay::IR::Type::i64();
        my @vals = map { $self->maybe_convert_type( $self->lower_expression($_), $i64, $line, $col ) } @$index_exprs;
        return $self->_lower_ptr_list( \@vals, $line, $col );
    }

    # Expand a slice's subscript into one index expression per selected element. A lone `from .. to` range folds to its
    # constants, and a lone local array unrolls into its elements; anything else stays the comma list it parsed as. The
    # subscript list is handed to the runtime as a fixed tag-7 list, so its length must be known at compile time -- a
    # runtime range or a growable index array is rejected, exactly as it is for a hash slice.
    method _expand_array_slice_indices( $ast, $line, $col ) {
        my @indices = $ast->indices->@*;
        if ( @indices == 1 && $indices[0]->isa('Brocken::Katsuro::AST::Expr::Range') ) {
            my $range = $indices[0];
            my ( $from, $to ) = ( $range->from, $range->to );
            Carp::croak( "an array slice range needs constant integer bounds at " . $self->_loc($range) )
                unless $from->isa('Brocken::Katsuro::AST::Expr::Const') &&
                $to->isa('Brocken::Katsuro::AST::Expr::Const')          &&
                $from->type eq 'Int'                                    &&
                $to->type eq 'Int';
            my @out;
            for my $i ( $from->value .. $to->value ) {
                push @out, Brocken::Katsuro::AST::Expr::Const->new( file => $ast->file, line => $line, col => $col, value => $i, type => 'Int' );
            }
            return @out;
        }
        if ( @indices == 1 && $self->_is_local_array( $indices[0] ) ) {
            return $self->_array_element_exprs( $indices[0], $line, $col );
        }
        return @indices;
    }

    # `@a[i]` is a one-element slice, which as a read or an assignment target is exactly the element `$a[i]`. Answer
    # the equivalent `Expr::ArrayIndex`, or undef when the subscript is a range or a local array (a real, longer slice).
    method _array_slice_single_index($ast) {
        my $indices = $ast->indices;
        return undef unless $indices->@* == 1;
        my $only = $indices->[0];
        return undef if $only->isa('Brocken::Katsuro::AST::Expr::Range');
        return undef if $self->_is_local_array($only);
        return Brocken::Katsuro::AST::Expr::ArrayIndex->new(
            file  => $ast->file,
            line  => $ast->line,
            col   => $ast->col,
            array => $ast->array,
            index => $only
        );
    }

    # `@a[i0, i1, ...] = RHS` (spec 6.1): a slice store. The whole right-hand side is materialised first -- Perl
    # evaluates it before storing, so `@a[0,1] = @a[1,0]` swaps -- then each index takes the value in its position: an
    # index past the end of the values becomes undef and an extra value is ignored. Only a plain `=` is a store.
    #
    # The common element kinds are written by Brocken::Runtime::array_slice_set (see its comment for the ownership it
    # carries); the frontend only marshals the subscript list and the boxed value list. A base whose element kind the
    # runtime does not handle falls back to binding each value to an `Any` temp and storing them one element at a time.
    method _lower_array_slice_store( $target, $rhs_ast, $line, $col, $op ) {
        Carp::croak("An array slice supports only plain assignment at line $line, col $col") unless $op eq '=';
        my @indices = $self->_expand_array_slice_indices( $target, $line, $col );
        return unless @indices;
        my $kind = $self->_array_slice_runtime_kind( $target->array );
        if ( defined $kind ) {
            my ($base)     = $self->_lower_array_element_base( $target->array, $line, $col );
            my $index_list = $self->_lower_index_list( \@indices, $line, $col );
            my @values     = $self->_slice_value_exprs( $rhs_ast, $line, $col );
            my $value_list = $self->lower_list_expr(
                Brocken::Katsuro::AST::Expr::List->new( file => $target->file, line => $line, col => $col, elements => \@values ) );
            my $hb = $self->_hash_heap_base( $line, $col );
            $builder->build_call(
                $self->_reflect_runtime( 'array_slice_set', $target, $line, $col ),
                [ $hb, $base, $self->_const_i64($kind), $index_list, $value_list ],
                undef, $line, $col
            );
            return;
        }

        # Bind each value to a local before any store, so a later store cannot disturb an earlier read.
        my @values = $self->_slice_value_exprs( $rhs_ast, $line, $col );
        my @temps;
        if (@values) {
            my @targets;
            for my $i ( 0 .. $#values ) {
                my $name = $self->unique_value_name('__slice');
                push @targets, { sigil => '$', name => $name, type => 'Any' };
                push @temps, $name;
            }
            $self->lower_list_var_decl(
                Brocken::Katsuro::AST::Stmt::ListVarDecl->new(
                    file    => $target->file,
                    line    => $line,
                    col     => $col,
                    targets => \@targets,
                    expr    => Brocken::Katsuro::AST::Expr::List->new( file => $target->file, line => $line, col => $col, elements => \@values )
                )
            );
        }
        for my $i ( 0 .. $#indices ) {
            my $value_ast
                = $i < @temps ?
                Brocken::Katsuro::AST::Expr::Var->new( file => $target->file, line => $line, col => $col, sigil => '$', name => $temps[$i] ) :
                Brocken::Katsuro::AST::Expr::Undef->new( file => $target->file, line => $line, col => $col );
            $self->lower_assign(
                Brocken::Katsuro::AST::Stmt::Assign->new(
                    file   => $target->file,
                    line   => $line,
                    col    => $col,
                    target => Brocken::Katsuro::AST::Expr::ArrayIndex->new(
                        file  => $target->file,
                        line  => $line,
                        col   => $col,
                        array => $target->array,
                        index => $indices[$i]
                    ),
                    expr => $value_ast,
                    op   => '='
                )
            );
        }
        return;
    }

    # The right-hand side of a slice store as the list of value expressions, one per index. Mirrors a hash slice store:
    # a comma list, a parenthesised list, a single local array (unrolled), or a slice (unrolled to its elements) is
    # accepted; any other expression is a one-element list, so a lone scalar (`@a[0] = 5`) works.
    method _slice_value_exprs( $rhs, $line, $col ) {
        my $expr = $rhs;
        $expr = $expr->expr if $expr->isa('Brocken::Katsuro::AST::Expr::Paren');
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::ArraySlice') ) {
            my @indices = $self->_expand_array_slice_indices( $expr, $line, $col );
            return map {
                Brocken::Katsuro::AST::Expr::ArrayIndex->new( file => $expr->file, line => $line, col => $col, array => $expr->array, index => $_ )
            } @indices;
        }
        return $self->_array_element_exprs( $expr, $line, $col ) if $self->_is_local_array($expr);
        return $expr->elements->@*                               if $expr->isa('Brocken::Katsuro::AST::Expr::List');
        return ($expr);
    }

    method lower_binop($ast) {
        my $op = $ast->op;
        my ( $line, $col ) = ( $ast->line, $ast->col );

        # Intercept short-circuiting operators before evaluating both operands
        if ( $op eq '//' ) {
            return $self->lower_defined_or( $ast, $line, $col );
        }
        if ( $op eq '&&' || $op eq '||' ) {
            return $self->lower_short_circuit_binop($ast);
        }

        # Eagerly evaluate standard binary operations for arithmetic and comparison
        my $lhs = $self->lower_expression( $ast->lhs );
        my $rhs = $self->lower_expression( $ast->rhs );
        return $self->_emit_binop_ir( $lhs, $rhs, $op, $line, $col, $ast );
    }

    # Short-circuiting `||` and `&&` with Perl's value semantics: the expression yields whichever operand decides the
    # result -- the left one when `||` short-circuits (left truthy) or `&&` short-circuits (left false), and the right
    # one otherwise -- rather than a boolean. `$b = false; $b || -26` therefore leaves `$b` holding -26, and a pair of
    # floats yields a float. Truthiness is Perl's too: a float is true when it is non-zero (not when it truncates to a
    # non-zero integer), an integer when it is non-zero, and a box through the runtime's `is_truthy`.
    #
    # The result slot has to hold either operand, so its type unifies the two operand kinds. The right operand's kind
    # is read off the AST (`_short_circuit_result_type`) rather than its lowered value, because the slot is allocated
    # before the branch and the right side must not be evaluated when the left already decides.
    method lower_short_circuit_binop($ast) {
        my $op = $ast->op;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $func     = $current_func;
        my $lhs      = $self->lower_expression( $ast->lhs );
        my $res_type = $self->_short_circuit_result_type( $lhs->type, $ast->rhs );
        my $res_slot = $builder->build_alloca( $res_type, $self->unique_value_name('%sc_res'), undef, $line, $col );

        # The left operand is what the merge block reads when the branch is not taken.
        my $lhs_conv = $self->maybe_convert_type( $lhs, $res_type, $line, $col );
        if ( $lhs->type->kind eq 'dynamic' && $res_type->kind ne 'dynamic' ) {
            $self->_release_owned_call_temp( $lhs, $line, $col );
        }
        $builder->build_store( $lhs_conv, $res_slot, $line, $col );
        my $cond        = $self->_truthy_i1( $lhs, $line, $col );
        my $rhs_block   = $func->append_block( $self->unique_block_name('sc_rhs') );
        my $merge_block = $func->append_block( $self->unique_block_name('sc_merge') );
        $builder->position_at_end($current_block);

        # `||` short-circuits on a true left, `&&` on a false one, so the taken edge is the opposite for each.
        if ( $op eq '||' ) {
            $builder->build_cond_br( $cond, $merge_block, $rhs_block, $line, $col );
        }
        else {
            $builder->build_cond_br( $cond, $rhs_block, $merge_block, $line, $col );
        }
        $builder->position_at_end($rhs_block);
        $current_block = $rhs_block;
        my $rhs      = $self->lower_expression( $ast->rhs );
        my $rhs_conv = $self->maybe_convert_type( $rhs, $res_type, $line, $col );
        if ( $rhs->type->kind eq 'dynamic' && $res_type->kind ne 'dynamic' ) {
            $self->_release_owned_call_temp( $rhs, $line, $col );
        }
        $builder->build_store( $rhs_conv, $res_slot, $line, $col );
        $builder->build_br( $merge_block, $line, $col ) unless $current_block->terminator;
        $builder->position_at_end($merge_block);
        $current_block = $merge_block;
        return $builder->build_load( $res_type, $res_slot, undef, $line, $col );
    }

    # The IR type of a short-circuit result: the unification of the left operand's kind (already lowered) and the
    # right operand's kind, which is read off the AST. Both integers give i64, either a float gives f64, both
    # references give ptr, and anything else -- a box on either side, a mismatched pair, or a right operand whose kind
    # cannot be pinned down -- gives a box, which can always hold either operand.
    method _short_circuit_result_type ( $lhs_type, $rhs_ast ) {
        my $lhs_kind = $lhs_type->kind;

        # The variable map `_static_expr_type` reads: the IR type of every slot bound so far, with a boxed slot named
        # `Any` so an untyped local is recognised as such.
        my %types;
        for my $name ( keys %$symbols ) {
            my $sym = $symbols->{$name};
            next unless ref $sym && $sym->can('allocated_type');
            my $alloc = $sym->allocated_type or next;
            $types{$name} = $alloc->kind eq 'dynamic' ? 'Any' : $alloc->as_string;
        }
        my $rhs_name = $self->_static_expr_type( $rhs_ast, \%types );
        my $rhs_kind;
        if ( defined $rhs_name ) {
            $rhs_kind = 'float'   if $rhs_name =~ /^(?:f32|f64)$/;
            $rhs_kind = 'int'     if $rhs_name =~ /^(?:bool|Bool|i1|[iu](?:8|16|32|64|128)|int)$/;
            $rhs_kind = 'ptr'     if $rhs_name =~ /^(?:String|Array|Hash)$/;
            $rhs_kind = 'dynamic' if $rhs_name eq 'Any';
        }
        my $res_kind;
        if    ( $lhs_kind eq 'dynamic' || !defined $rhs_kind || $rhs_kind eq 'dynamic' ) { $res_kind = 'dynamic' }
        elsif ( $lhs_kind eq 'int' && $rhs_kind eq 'int' )                               { $res_kind = 'int' }
        elsif ( $lhs_kind =~ /^(?:int|float)$/ && $rhs_kind =~ /^(?:int|float)$/ )       { $res_kind = 'float' }
        elsif ( $lhs_kind eq 'ptr' && $rhs_kind eq 'ptr' )                               { $res_kind = 'ptr' }
        else                                                                             { $res_kind = 'dynamic' }
        return Brocken::Lindsay::IR::Type::dynamic() if $res_kind eq 'dynamic';
        return Brocken::Lindsay::IR::Type::f64()     if $res_kind eq 'float';
        return Brocken::Lindsay::IR::Type::ptr()     if $res_kind eq 'ptr';

        # Both operands are integers, but a fixed i64 result would silently narrow a `u64`/`i128` left operand before
        # the assignment converts it: `my f64 $r = $u64 || $i32` produced -33.0 for 18446744073709551583. Pick the
        # widest operand width (at least 64, matching the old narrow-integer behavior) and keep unsignedness when
        # either side needs it, so the selected operand reaches the destination intact.
        my $rhs_bits     = 64;
        my $rhs_unsigned = 0;
        if ( defined $rhs_name && $rhs_name =~ /^(?:bool|Bool|i1)$/ ) {
            $rhs_bits = 1;
        }
        elsif ( defined $rhs_name && $rhs_name =~ /^([iu])(\d+)$/ ) {
            $rhs_bits     = $2;
            $rhs_unsigned = $1 eq 'u';
        }
        my $bits = $lhs_type->bits || 64;
        $bits = $rhs_bits if $rhs_bits > $bits;
        $bits = 64        if $bits < 64;
        my $unsigned = !$lhs_type->signed || $rhs_unsigned;
        return Brocken::Lindsay::IR::Type->new( kind => 'int', bits => $bits, signed => $unsigned ? 0 : 1 );
    }

    # Shift counts follow the documented Perl rule even for the low-level `Brocken::shl` and `Brocken::shr` intrinsics:
    # a count below zero or at least as wide as the operand yields zero (or sign fill for an arithmetic right shift),
    # instead of the hardware's masked count. In-range constant counts keep the old single-instruction lowering.
    method _emit_shift_ir( $op, $lhs, $rhs, $line, $col, $ast, $logical = 0 ) {
        my $is_shl = $op eq '<<';
        my $type   = $lhs->type;
        my $i64    = Brocken::Lindsay::IR::Type::i64();
        my $count  = $self->maybe_convert_type( $rhs, $i64, $line, $col );
        my $shift  = sub {
            my ( $value, $amount ) = @_;
            return $builder->build_shl( $value, $amount, undef, $line, $col )  if $is_shl;
            return $builder->build_lshr( $value, $amount, undef, $line, $col ) if $logical || !$type->is_signed;
            return $builder->build_ashr( $value, $amount, undef, $line, $col );
        };

        # A wide shift hands both words and a signed i64 count to one runtime helper. The scalar backends' variable-count
        # path masks the count, which would wrap a count of 64 into an identity shift.
        if ( $type->kind eq 'int' && $type->bits == 128 ) {
            my $helper    = $self->_reflect_runtime( 'shift_i128_words', $ast, $line, $col );
            my $lo_src    = $builder->build_i128_word( $lhs, 0, undef, $line, $col );
            my $hi_src    = $builder->build_i128_word( $lhs, 1, undef, $line, $col );
            my $lo_slot   = $builder->build_alloca( $i64, undef, undef, $line, $col );
            my $hi_slot   = $builder->build_alloca( $i64, undef, undef, $line, $col );
            my $is_shl_c  = Brocken::Lindsay::IR::Constant->new( type => $i64, value => $is_shl                                   ? 1 : 0 );
            my $is_signed = Brocken::Lindsay::IR::Constant->new( type => $i64, value => !$is_shl && !$logical && $type->is_signed ? 1 : 0 );
            $builder->build_call( $helper, [ $lo_src, $hi_src, $count, $is_shl_c, $is_signed, $lo_slot, $hi_slot ], undef, $line, $col );
            my $new_lo = $builder->build_load( $i64, $lo_slot, undef, $line, $col );
            my $new_hi = $builder->build_load( $i64, $hi_slot, undef, $line, $col );
            return $builder->build_i128( $new_lo, $new_hi, $type, undef, $line, $col );
        }
        return $shift->( $lhs, $count ) if $type->kind ne 'int' && $type->kind ne 'ptr';
        my $bits = $type->bits || 64;
        if ( $count->isa('Brocken::Lindsay::IR::Constant') && $count->value >= 0 && $count->value < $bits ) {
            return $shift->( $lhs, $count );
        }
        my $zero_i64  = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 );
        my $width_i64 = Brocken::Lindsay::IR::Constant->new( type => $i64, value => $bits );
        my $too_low   = $builder->build_icmp( 'slt', $count, $zero_i64,  undef, $line, $col );
        my $too_high  = $builder->build_icmp( 'sge', $count, $width_i64, undef, $line, $col );
        my $out       = $builder->build_or( $too_low, $too_high, undef, $line, $col );
        my $shifted   = $shift->( $lhs, $count );
        my $zero      = Brocken::Lindsay::IR::Constant->new( type => $type, value => 0 );
        my $fill      = $zero;

        if ( !$is_shl && !$logical && $type->is_signed ) {
            my $neg  = $builder->build_icmp( 'slt', $lhs, $zero, undef, $line, $col );
            my $ones = Brocken::Lindsay::IR::Constant->new( type => $type, value => -1 );
            $fill = $builder->build_select( $neg, $ones, $zero, undef, $line, $col );
        }
        return $builder->build_select( $out, $fill, $shifted, undef, $line, $col );
    }

    method _emit_binop_ir( $lhs, $rhs, $op, $line, $col, $ast ) {
        if ( $op eq '.' ) {
            return $self->_lower_concat( $lhs, $rhs, $line, $col, $ast );
        }
        if ( $op eq 'eq' || $op eq 'ne' || $op eq 'lt' || $op eq 'gt' || $op eq 'le' || $op eq 'ge' || $op eq 'cmp' ) {
            return $self->_lower_strcmp( $lhs, $rhs, $op, $line, $col, $ast );
        }
        my $integer_only = ( $op eq '<<' || $op eq '>>' || $op eq '&' || $op eq '|' || $op eq '^' || $op eq '%' );
        if ( $lhs->type->kind eq 'dynamic' || $rhs->type->kind eq 'dynamic' ) {
            my $target
                = $integer_only             ? Brocken::Lindsay::IR::Type::i64() :
                $lhs->type->kind eq 'float' ? $lhs->type :
                $rhs->type->kind eq 'float' ? $rhs->type :
                Brocken::Lindsay::IR::Type::f64();

            # A box next to a 128-bit native operand has to be unboxed as that same wide integer. Converting it to f64
            # first rounded a promoted bool holding `457364571` to `457364480`, so `i128 + Any` silently lost the low
            # word. The two-word unbox preserves the payload (and its signedness key) before the arithmetic.
            my $wide = $lhs->type->kind eq 'dynamic' ? $rhs : $lhs;
            $target = $wide->type if $wide->type->kind eq 'int' && $wide->type->bits >= 128;
            $lhs    = $self->maybe_convert_type( $lhs, $target );
            $rhs    = $self->maybe_convert_type( $rhs, $target );
        }
        if ($integer_only) {
            my $i64_type = Brocken::Lindsay::IR::Type::i64();
            $lhs = $self->maybe_convert_type( $lhs, $i64_type ) if $lhs->type->kind eq 'float';
            $rhs = $self->maybe_convert_type( $rhs, $i64_type ) if $rhs->type->kind eq 'float';
        }
        if ( $lhs->type->kind ne $rhs->type->kind && $lhs->type->kind ne 'dynamic' && $rhs->type->kind ne 'dynamic' ) {
            if ( $lhs->type->kind eq 'int' && $rhs->type->kind eq 'float' ) {
                $lhs = $self->maybe_convert_type( $lhs, $rhs->type );
            }
            else {
                $rhs = $self->maybe_convert_type( $rhs, $lhs->type );
            }
        }
        if ( $op eq '<<' || $op eq '>>' ) {
            return $self->_emit_shift_ir( $op, $lhs, $rhs, $line, $col, $ast );
        }
        if ( $lhs->type->kind eq $rhs->type->kind && $lhs->type->bits != $rhs->type->bits && $lhs->type->kind ne 'dynamic' ) {
            if ( $lhs->type->kind eq 'float' ) {
                if ( $rhs->isa('Brocken::Lindsay::IR::Constant') ) {
                    $rhs = $self->maybe_convert_type( $rhs, $lhs->type );
                }
                elsif ( $lhs->isa('Brocken::Lindsay::IR::Constant') ) {
                    $lhs = $self->maybe_convert_type( $lhs, $rhs->type );
                }
                else {
                    $lhs = $self->maybe_convert_type( $lhs, $rhs->type );
                }
            }
            elsif ( $lhs->type->bits < $rhs->type->bits ) {
                $lhs = $self->maybe_convert_type( $lhs, $rhs->type );
            }
            else {
                $rhs = $self->maybe_convert_type( $rhs, $lhs->type );
            }
        }
        return $builder->build_add( $lhs, $rhs, undef, $line, $col ) if $op eq '+';
        return $builder->build_sub( $lhs, $rhs, undef, $line, $col ) if $op eq '-';
        return $builder->build_mul( $lhs, $rhs, undef, $line, $col ) if $op eq '*';
        if ( $op eq '/' ) {
            $rhs = $self->_emit_div_zero_check( $rhs, $line, $col );
            return $lhs->type->is_signed ? $builder->build_div( $lhs, $rhs, undef, $line, $col ) :
                $builder->build_udiv( $lhs, $rhs, undef, $line, $col );
        }
        if ( $op eq '%' ) {
            $rhs = $self->_emit_div_zero_check( $rhs, $line, $col );
            return $lhs->type->is_signed ? $builder->build_rem( $lhs, $rhs, undef, $line, $col ) :
                $builder->build_urem( $lhs, $rhs, undef, $line, $col );
        }
        return $builder->build_and( $lhs, $rhs, undef, $line, $col ) if $op eq '&';
        return $builder->build_or( $lhs, $rhs, undef, $line, $col )  if $op eq '|';
        return $builder->build_xor( $lhs, $rhs, undef, $line, $col ) if $op eq '^';
        if ( $lhs->type->kind eq 'int' &&
            $rhs->type->kind eq 'int'            &&
            $lhs->type->bits == $rhs->type->bits &&
            $lhs->type->bits < 64                &&
            $lhs->type->is_signed != $rhs->type->is_signed ) {
            if ( !$lhs->type->is_signed ) {
                my $wt = Brocken::Lindsay::IR::Type::u32();
                $lhs = $builder->build_zext( $lhs, $wt, undef, $line, $col );
                $rhs = $builder->build_zext( $rhs, $wt, undef, $line, $col );
            }
            else {
                my $wt = Brocken::Lindsay::IR::Type::i32();
                $lhs = $builder->build_sext( $lhs, $wt, undef, $line, $col );
                $rhs = $builder->build_sext( $rhs, $wt, undef, $line, $col );
            }
        }
        if ( $op eq '<=>' ) {
            my $is_float = $lhs->type->kind eq 'float';
            my $lt_pred  = $is_float ? 'lt' : ( $lhs->type->is_signed ? 'slt' : 'ult' );
            my $gt_pred  = $is_float ? 'gt' : ( $lhs->type->is_signed ? 'sgt' : 'ugt' );
            my $lt       = $builder->build_icmp( $lt_pred, $lhs, $rhs, undef, $line, $col );
            my $gt       = $builder->build_icmp( $gt_pred, $lhs, $rhs, undef, $line, $col );
            my $i64_type = Brocken::Lindsay::IR::Type::i64();
            my $lt64     = $builder->build_zext( $lt, $i64_type, undef, $line, $col );
            my $gt64     = $builder->build_zext( $gt, $i64_type, undef, $line, $col );

            # `<=>` answers -1, 0 or 1: the greater-than flag minus the less-than flag. Equal and unordered pairs both
            # give 0, which is the ordering `sort` needs.
            return $builder->build_sub( $gt64, $lt64, undef, $line, $col );
        }
        return $builder->build_icmp( 'eq', $lhs, $rhs, undef, $line, $col ) if $op eq '==';
        return $builder->build_icmp( 'ne', $lhs, $rhs, undef, $line, $col ) if $op eq '!=';
        if ( $lhs->type->kind eq 'float' ) {
            return $builder->build_icmp( 'lt', $lhs, $rhs, undef, $line, $col ) if $op eq '<';
            return $builder->build_icmp( 'gt', $lhs, $rhs, undef, $line, $col ) if $op eq '>';
            return $builder->build_icmp( 'le', $lhs, $rhs, undef, $line, $col ) if $op eq '<=';
            return $builder->build_icmp( 'ge', $lhs, $rhs, undef, $line, $col ) if $op eq '>=';
        }
        elsif ( $op eq '<' ) {
            return $builder->build_icmp( $lhs->type->is_signed ? 'slt' : 'ult', $lhs, $rhs, undef, $line, $col );
        }
        elsif ( $op eq '>' ) {
            return $builder->build_icmp( $lhs->type->is_signed ? 'sgt' : 'ugt', $lhs, $rhs, undef, $line, $col );
        }
        elsif ( $op eq '<=' ) {
            return $builder->build_icmp( $lhs->type->is_signed ? 'sle' : 'ule', $lhs, $rhs, undef, $line, $col );
        }
        elsif ( $op eq '>=' ) {
            return $builder->build_icmp( $lhs->type->is_signed ? 'sge' : 'uge', $lhs, $rhs, undef, $line, $col );
        }
        Carp::croak( "Unknown binary operator '$op' at " . $self->_loc($ast) );
    }

    # The string comparisons. Both operands are stringified through `_stringify_value`, so a dynamic box is rendered
    # from its tag (a String payload, an integer, a float) instead of being unboxed as a number, then compared by the
    # managed `str_cmp` (core.brocken), which orders NUL-terminated bytes exactly as libc `strcmp` did. Called before
    # the numeric unification in `lower_binop` for the same reason `.` is.
    method _lower_strcmp( $lhs, $rhs, $op, $line, $col, $node ) {
        $lhs = $self->_stringify_value( $lhs, $node, $line, $col );
        $rhs = $self->_stringify_value( $rhs, $node, $line, $col );
        my $cmp_i64 = $builder->build_call( $self->_reflect_runtime( 'str_cmp', $node, $line, $col ), [ $lhs, $rhs ], undef, $line, $col );
        my $zero    = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
        if ( $op eq 'cmp' ) {
            my $gt   = $builder->build_icmp( 'sgt', $cmp_i64, $zero, undef, $line, $col );
            my $lt   = $builder->build_icmp( 'slt', $cmp_i64, $zero, undef, $line, $col );
            my $gt64 = $builder->build_zext( $gt, Brocken::Lindsay::IR::Type::i64(), undef, $line, $col );
            my $lt64 = $builder->build_zext( $lt, Brocken::Lindsay::IR::Type::i64(), undef, $line, $col );
            my $neg  = $builder->build_sub( $zero, $lt64, undef, $line, $col );
            return $builder->build_add( $gt64, $neg, undef, $line, $col );
        }
        if ( $op eq 'eq' ) {
            return $builder->build_icmp( 'eq', $cmp_i64, $zero, undef, $line, $col );
        }
        if ( $op eq 'ne' ) {
            return $builder->build_icmp( 'ne', $cmp_i64, $zero, undef, $line, $col );
        }
        if ( $op eq 'lt' ) {
            return $builder->build_icmp( 'slt', $cmp_i64, $zero, undef, $line, $col );
        }
        if ( $op eq 'gt' ) {
            return $builder->build_icmp( 'sgt', $cmp_i64, $zero, undef, $line, $col );
        }
        if ( $op eq 'le' ) {
            return $builder->build_icmp( 'sle', $cmp_i64, $zero, undef, $line, $col );
        }
        if ( $op eq 'ge' ) {
            return $builder->build_icmp( 'sge', $cmp_i64, $zero, undef, $line, $col );
        }
        Carp::croak( "Unknown string comparison '$op' at " . $self->_loc($node) );
    }

    # Build the immutable rodata descriptor for a `qr//` value. The magic prefix lets the runtime helper reject a plain
    # String that a dynamic slot might hand it, and the trailer carries the same compile-time constants `regex_match`
    # receives from a literal `m//`: six hex digits of program entry, then start anchor, end anchor, and modifier bits.
    # A distinct rodata prefix keeps descriptors from aliasing string literals with identical bytes.
    method _reflect_compiled_regex($regex) {
        my %bit  = ( i => 1, m => 2, s => 4, x => 8 );
        my $bits = 0;
        for my $flag ( split //, $regex->flags // '' ) {
            Carp::croak("Unsupported regex modifier '$flag' in compiled regex") unless exists $bit{$flag};
            $bits |= $bit{$flag};
        }
        my $trailer = sprintf '%06X%01X%01X%01X', ( $regex->start // 0 ), ( $regex->anchored_start ? 1 : 0 ), ( $regex->anchored_end ? 1 : 0 ), $bits;
        my $payload = 'BKR1' . "\0" . ( $regex->program // '' ) . "\0" . $trailer;
        my ( $label, $bytes ) = $self->_intern_rodata_prefixed( '__re_', $payload . "\0" );
        return Brocken::Lindsay::IR::RodataRef->new( label => $label, bytes => $bytes, type => Brocken::Lindsay::IR::Type::ptr() );
    }

    # Only an expression whose provenance is a `qr//` value may become a pattern source. Slot identity is used rather
    # than the variable name so a shadowing declaration or a later assignment cannot make an unrelated scalar look
    # descriptor-capable. A plain string stays a compile-time error instead of silently becoming a non-match.
    method _expr_is_regex_descriptor($expr) {
        return 0 unless $expr;
        return 1 if $expr->isa('Brocken::Katsuro::AST::Expr::CompiledRegex');
        if ( $expr->isa('Brocken::Katsuro::AST::Expr::Var') && $expr->sigil eq '$' ) {
            my $slot = $symbols->{ $expr->name };
            return $regex_descriptor_slots->{ refaddr($slot) } ? 1 : 0 if $slot;
        }
        return 0;
    }

    method _note_regex_descriptor_slot( $name, $expr, $addr ) {
        return unless $addr;
        my $key = refaddr($addr);
        if ( $expr && $self->_expr_is_regex_descriptor($expr) ) { $regex_descriptor_slots->{$key} = 1 }
        else                                                    { delete $regex_descriptor_slots->{$key} }
    }

    # A compiled descriptor may live in a native `ptr` scalar or be boxed in an untyped `Any` scalar. The boxed form is
    # the same tag-4 pointer box a String uses, so `unbox_ptr` recovers the descriptor address. The runtime helpers
    # still validate the descriptor magic as a backstop; the lowerer rejects an ordinary string before IR is emitted.
    method _lower_regex_descriptor( $expr, $ast, $line, $col, $role ) {
        my $value = $self->lower_expression($expr);
        my $kind  = $value->type ? $value->type->kind : '';
        return $value if $kind eq 'ptr';
        if ( $kind eq 'dynamic' && $self->_expr_is_regex_descriptor($expr) ) {
            return $builder->build_call( $self->_reflect_runtime( 'unbox_ptr', $ast, $line, $col ), [$value], undef, $line, $col );
        }
        Carp::croak( "$role must be a compiled regex descriptor at " . $self->_loc($ast) );
    }

    # Literal `=~`/`!~`: stringify the left operand exactly as string comparisons do. Plain literal patterns keep the
    # fast path through the existing string helpers (`str_index`, `str_rindex_end`, `str_cmp`); a pattern using a
    # quantifier, dot, character class, group, alternation, `/i`, or `/m` with an edge anchor is compiled by the lexer
    # into a printable byte program interpreted by the one `regex_match` runtime helper. A program that reads match
    # variables also takes the matcher path so `$&`, `` $` ``, and `$'` are updated even for a plain literal pattern.
    # `/x` is already stripped; `/s` only changes dot, which already needs the matcher. Capture groups get `G` boundary
    # records, and the helper owns a hidden per-isolate record with separate working and committed offsets so failed
    # backtracking never leaks a stale capture. The modifier bitmask and program entry are compile-time constants.
    method lower_match($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $regex = $ast->regex;

        # The parser admits three RHS shapes: a literal m// pattern, a qr// value, or a scalar holding a descriptor.
        # Only the literal carries compile-time metadata; the other two are lowered below as descriptor pointers.
        my $is_regex_node = $regex->isa('Brocken::Katsuro::AST::Expr::Regex');
        my $is_compiled   = !$is_regex_node;
        my $pattern       = $is_regex_node ? $regex : ( $regex->isa('Brocken::Katsuro::AST::Expr::CompiledRegex') ? $regex->regex : undef );
        my $flags         = $pattern       ? ( $pattern->flags // '' ) : '';
        my %bit           = ( i => 1, m => 2, s => 4, x => 8 );
        my $bits          = 0;
        for my $flag ( split //, $flags ) {
            Carp::croak( "Unsupported regex modifier '$flag' at " . $self->_loc($ast) ) unless exists $bit{$flag};
            $bits |= $bit{$flag};
        }
        my $raw      = $self->lower_expression( $ast->expr );
        my $haystack = $self->_stringify_value( $raw, $ast, $line, $col );
        my $zero_i64 = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
        $self->_emit_fuel_check( $line, $col );
        my $found;
        my $needs_state = $uses_match_state ? 1 : 0;
        if ($is_compiled) {

            # A descriptor is runtime data, so it always goes through the compiled-pattern helper rather than the
            # literal fast path. The parser/pre-pass reserves the hidden cell at the `qr//` site, so captures and match
            # variables work at every later use of the descriptor.
            $needs_state = 1;
            my $descriptor = $self->_lower_regex_descriptor( $regex, $ast, $line, $col, "The right operand of " . $ast->op );
            my $ptr_type   = Brocken::Lindsay::IR::Type::ptr();
            my $hb         = $builder->build_load( $ptr_type, $symbols->{'__heap_base'}, undef, $line, $col );
            my $state_cell = $self->_emit_match_state_cell( $line, $col );
            my $matched    = $builder->build_call(
                $self->_reflect_runtime( 'regex_match_compiled', $ast, $line, $col ),
                [ $hb, $haystack, $descriptor, $state_cell ],
                undef, $line, $col
            );
            $found = $builder->build_icmp( 'ne', $matched, $zero_i64, undef, $line, $col );
        }
        elsif ( $pattern->needs_matcher || $needs_state ) {
            my $program = $self->_reflect_rodata( $pattern->program );
            my $start_anchor
                = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => ( $pattern->anchored_start ? 1 : 0 ) );
            my $end_anchor
                = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => ( $pattern->anchored_end ? 1 : 0 ) );
            my $minus_one = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => -1 );
            my $entry     = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => ( $pattern->start // 0 ) );
            my $modifiers = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $bits );
            my $ptr_type  = Brocken::Lindsay::IR::Type::ptr();
            my $hb        = $needs_state ? $builder->build_load( $ptr_type, $symbols->{'__heap_base'}, undef, $line, $col ) :
                Brocken::Lindsay::IR::Constant->new( type => $ptr_type, value => 0 );
            my $state_cell
                = $needs_state ? $self->_emit_match_state_cell( $line, $col ) : Brocken::Lindsay::IR::Constant->new( type => $ptr_type, value => 0 );
            my $null_ptr = Brocken::Lindsay::IR::Constant->new( type => $ptr_type, value => 0 );
            my $matched  = $builder->build_call(
                $self->_reflect_runtime( 'regex_match', $ast, $line, $col ),
                [ $hb, $haystack, $program, $state_cell, $null_ptr, $start_anchor, $end_anchor, $minus_one, $minus_one, $entry, $modifiers ],
                undef, $line, $col
            );
            $found = $builder->build_icmp( 'ne', $matched, $zero_i64, undef, $line, $col );
        }
        else {
            my $needle = $self->_reflect_rodata( $pattern->pattern );
            if ( $pattern->anchored_start && $pattern->anchored_end ) {
                my $cmp = $builder->build_call( $self->_reflect_runtime( 'str_cmp', $ast, $line, $col ), [ $haystack, $needle ], undef, $line, $col );
                $found = $builder->build_icmp( 'eq', $cmp, $zero_i64, undef, $line, $col );
            }
            elsif ( $pattern->anchored_start ) {
                my $index = $builder->build_call(
                    $self->_reflect_runtime( 'str_index', $ast, $line, $col ),
                    [ $haystack, $needle, $zero_i64 ],
                    undef, $line, $col
                );
                $found = $builder->build_icmp( 'eq', $index, $zero_i64, undef, $line, $col );
            }
            elsif ( $pattern->anchored_end ) {
                my $hlen = $builder->build_call( $self->_reflect_runtime( 'str_len', $ast, $line, $col ), [$haystack], undef, $line, $col );
                my $nlen = $builder->build_call( $self->_reflect_runtime( 'str_len', $ast, $line, $col ), [$needle],   undef, $line, $col );
                my $last = $builder->build_call( $self->_reflect_runtime( 'str_rindex_end', $ast, $line, $col ), [ $haystack, $needle ], undef, $line,
                    $col );
                my $expected    = $builder->build_sub( $hlen, $nlen, undef, $line, $col );
                my $nonnegative = $builder->build_icmp( 'sge', $last, $zero_i64, undef, $line, $col );
                my $at_end      = $builder->build_icmp( 'eq',  $last, $expected, undef, $line, $col );
                $found = $builder->build_and( $nonnegative, $at_end, undef, $line, $col );
            }
            else {
                my $index = $builder->build_call(
                    $self->_reflect_runtime( 'str_index', $ast, $line, $col ),
                    [ $haystack, $needle, $zero_i64 ],
                    undef, $line, $col
                );
                $found = $builder->build_icmp( 'sge', $index, $zero_i64, undef, $line, $col );
            }
        }
        $self->_release_owned_call_temp( $raw, $line, $col );
        if ( $ast->op eq '!~' ) {
            my $false_i1 = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i1(), value => 0 );
            return $builder->build_icmp( 'eq', $found, $false_i1, undef, $line, $col );
        }
        return $found;
    }

    # Non-global `s///`: match once, then splice the literal replacement into the committed match range. A literal
    # pattern keeps the packed `regex_substitute` payload; a pattern written as `$re` lowers to the runtime `qr//`
    # descriptor and uses `regex_substitute_compiled`, which reuses the same matcher and splice rules. Both helpers
    # return a fresh String on success and null on failure, so a failed substitution leaves the target and the previous
    # match variables untouched. A successful substitution updates the match record from the original subject before
    # the target is rewritten, matching Perl's match-variable semantics. Write-back reuses the ordinary assignment path
    # so typed and boxed scalar slots keep their conversion and reference-count rules.
    method lower_substitution($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $target = $ast->target;
        Carp::croak( "Substitution must be bound to a scalar target at " . $self->_loc($ast) )
            unless $target && $target->isa('Brocken::Katsuro::AST::Expr::Var') && $target->sigil eq '$';
        Carp::croak( "s/// cannot be used with !~ at " . $self->_loc($ast) ) if ( $ast->op // '' ) eq '!~';
        my $pattern    = $ast->regex;
        my $is_literal = $pattern->isa('Brocken::Katsuro::AST::Expr::Regex');
        my %bit        = ( i => 1, m => 2, s => 4, x => 8 );
        my $bits       = 0;

        if ($is_literal) {
            for my $flag ( split //, $pattern->flags // '' ) {
                Carp::croak( "Unsupported regex modifier '$flag' at " . $self->_loc($ast) ) unless exists $bit{$flag};
                $bits |= $bit{$flag};
            }
        }
        my $raw  = $self->lower_expression($target);
        my $kind = $raw->type ? $raw->type->kind : '';
        Carp::croak( "The left operand of s/// must be a string or untyped scalar at " . $self->_loc($ast) )
            unless $kind eq 'ptr' || $kind eq 'dynamic';
        my $subject = $self->_stringify_value( $raw, $ast, $line, $col );
        $self->_emit_fuel_check( $line, $col );
        my $ptr_type   = Brocken::Lindsay::IR::Type::ptr();
        my $hb         = $builder->build_load( $ptr_type, $symbols->{'__heap_base'}, undef, $line, $col );
        my $state_cell = $self->_emit_match_state_cell( $line, $col );
        my $updated;

        if ($is_literal) {
            my $trailer = sprintf '%06X%01X%01X%01X', ( $pattern->start // 0 ), ( $pattern->anchored_start ? 1 : 0 ),
                ( $pattern->anchored_end ? 1 : 0 ), $bits;
            my $payload = $self->_reflect_rodata( ( $pattern->program // '' ) . "\0" . ( $ast->replacement // '' ) . "\0" . $trailer );
            $updated = $builder->build_call(
                $self->_reflect_runtime( 'regex_substitute', $ast, $line, $col ),
                [ $hb, $subject, $payload, $state_cell ],
                undef, $line, $col
            );
        }
        else {
            my $descriptor  = $self->_lower_regex_descriptor( $pattern, $ast, $line, $col, 'The pattern of s///' );
            my $replacement = $self->_reflect_rodata( $ast->replacement // '' );
            $updated = $builder->build_call(
                $self->_reflect_runtime( 'regex_substitute_compiled', $ast, $line, $col ),
                [ $hb, $subject, $descriptor, $replacement, $state_cell ],
                undef, $line, $col
            );
        }
        my $null_ptr   = Brocken::Lindsay::IR::Constant->new( type => $ptr_type, value => 0 );
        my $ok         = $builder->build_icmp( 'ne', $updated, $null_ptr, undef, $line, $col );
        my $stored     = $builder->build_select( $ok, $updated, $subject, undef, $line, $col );
        my $write_back = Brocken::Katsuro::AST::Stmt::Assign->new(
            line   => $line,
            col    => $col,
            op     => '=',
            target => $target,
            expr   => Brocken::Katsuro::AST::Expr::LoweredValue->new( line => $line, col => $col, value => $stored )
        );
        $self->lower_assign($write_back);
        $self->_release_owned_call_temp( $raw, $line, $col );
        return $ok;
    }

    # Concatenate two operands as strings. `_stringify_value` reads a dynamic box's tag at runtime, so a box holding a
    # string shows its payload rather than being unboxed as a number. Two rodata
    # constants fold to one; anything else goes through the managed `str_concat`, which copies both byte strings and
    # NUL-terminates the result (the old strlen+malloc+strcpy+strcat depended on libc, which a Wasm module cannot
    # import). Called before the numeric unification in `lower_binop`, so a dynamic operand is not unboxed to f64.
    #
    method _lower_concat( $lhs, $rhs, $line, $col, $node ) {
        $lhs = $self->_stringify_value( $lhs, $node, $line, $col );
        $rhs = $self->_stringify_value( $rhs, $node, $line, $col );
        if ( $lhs->isa('Brocken::Lindsay::IR::RodataRef') && $rhs->isa('Brocken::Lindsay::IR::RodataRef') ) {
            my $combined = substr( $lhs->bytes, 0, -1 ) . $rhs->bytes;
            my ( $label, $bytes ) = $self->_intern_rodata($combined);
            return Brocken::Lindsay::IR::RodataRef->new( label => $label, bytes => $bytes, type => Brocken::Lindsay::IR::Type::ptr() );
        }
        my $hb
            = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col ) :
            undef;
        Carp::croak( "String concat requires __heap_base at " . $self->_loc($node) ) unless $hb;
        my $concat_fn = $functions->{'Brocken::Runtime::str_concat'};
        Carp::croak( "Runtime function str_concat not found at " . $self->_loc($node) ) unless $concat_fn;
        return $builder->build_call( $concat_fn, [ $hb, $lhs, $rhs ], undef, $line, $col );
    }

    method lower_unop($ast) {
        my $operand = $self->lower_expression( $ast->expr );
        my $op      = $ast->op;
        my ( $line, $col ) = ( $ast->line, $ast->col );

        # Logical negation is a truthiness test, so a dynamic operand goes through the runtime helper rather than a
        # blind unbox: `!$box` is true exactly when the box holds `0`, `0.0`, `""`, `"0"`, or undef (a null box).
        if ( $op eq '!' ) {
            if ( $operand->type->kind eq 'dynamic' ) {
                my $fn   = $functions->{'Brocken::Runtime::is_truthy'} or Carp::croak("Runtime function is_truthy not found at line $line, col $col");
                my $t    = $builder->build_call( $fn, [$operand], undef, $line, $col );
                my $zero = Brocken::Lindsay::IR::Constant->new( type => $t->type, value => 0 );
                return $builder->build_icmp( 'eq', $t, $zero, undef, $line, $col );
            }
            my $zero = Brocken::Lindsay::IR::Constant->new( type => $operand->type, value => 0 );
            return $builder->build_icmp( 'eq', $operand, $zero, undef, $line, $col );
        }

        # Negation of an untyped (dynamic) operand dispatches on the box tag. Reading every box through `unbox_f64`
        # preserved a float's fraction but silently rounded a tag-6 integer wider than 53 bits, so `-18446744073709551617`
        # lost its low word. The runtime helper keeps tag 6 as a two-word box with its signedness key, keeps float boxes
        # as floats, and keeps ordinary integer boxes as integers. A constant operand is never dynamic, so the folds below
        # are untouched.
        if ( $op eq '-' && $operand->type->kind eq 'dynamic' ) {
            my $fn = $functions->{'Brocken::Runtime::neg_dyn'};
            my $hb
                = $symbols->{'__heap_base'} ?
                $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col ) :
                undef;
            if ( $fn && $hb ) {

                # The helper returns a fresh pointer at the ABI level, just like `hash_incdec` and `str_inc_bytes`. Use the
                # owned-call wrapper so the caller's IR sees `dynamic`, consumes the +1 reference, and does not retain or
                # release it twice. Reinterpreting the pointer through a local would hide the call from that ownership
                # bookkeeping and strand the reference.
                return $self->_owned_dynamic_runtime_call( 'neg_dyn', [ $hb, $operand ], $line, $col );
            }

            # A runtime helper compiling its own unary minus has no injected heap base; keep the old scalar path there.
            $operand = $self->maybe_convert_type( $operand, Brocken::Lindsay::IR::Type::f64() );
        }

        # Unbox remaining dynamic operands to i64 before the remaining unary ops
        if ( $operand->type->kind eq 'dynamic' ) {
            $operand = $self->maybe_convert_type( $operand, Brocken::Lindsay::IR::Type::i64() );
        }

        # Promote i1 before negation: neg(i1) wraps (-1==1 in 1-bit) but i8(-1) sign-extends correctly to wider types.
        # An unsigned source likewise has to become a signed result: leaving it unsigned made `my u8 $a = 71;
        # my i16 $b = -$a;` zero-extend the wrapped u8 (-71 as 185) into 185. Widen unsigned values to the next signed
        # width first so the full magnitude of the negation survives, then negate in that signed type.
        if ( $op eq '-' && $operand->type->kind eq 'int' ) {
            if ( $operand->type->bits == 1 ) {
                $operand = $self->maybe_convert_type( $operand, Brocken::Lindsay::IR::Type::i8() );
            }
            elsif ( !$operand->type->is_signed && $operand->type->bits < 128 ) {
                my $signed_type = Brocken::Lindsay::IR::Type::signed_for( $operand->type->bits * 2 );
                $operand = $self->maybe_convert_type( $operand, $signed_type, $line, $col );
            }
        }

        # Fold negation of a float literal, so `-1.5` is a negative constant rather than an fneg of a positive one.
        # Beyond saving a runtime op,
        # it is load-bearing for f32: the result of an unfolded neg is not a Constant, so there is nothing to re-tag and
        # `my f32 $a = -1.0;` died trying to widen it. Left to floats deliberately -- folding `-5` for an i64 as well is
        # a separate question, since an unsigned neg is defined as wrapping.
        if ( $op eq '-' && $operand->isa('Brocken::Lindsay::IR::Constant') && $operand->type->kind eq 'float' ) {
            return Brocken::Lindsay::IR::Constant->new( type => $operand->type, value => -( $operand->value ) );
        }

        # A wide integer literal reaches here as a positive Math::BigInt typed `Int`/i64. Lowering `-$lit` as an i64 neg
        # before the declaration widens it loses the magnitude: `-1e24` became the sign-extended low word. Fold the
        # negation into the constant so the existing constant-widening path can re-tag the full value to i128. Small
        # literals are left as runtime negs, preserving the existing wrapping behaviour for narrow types.
        if ( $op eq '-' && $operand->isa('Brocken::Lindsay::IR::Constant') && $operand->type->kind eq 'int' ) {
            my $v = $operand->value;
            if ( ref($v) && $v->isa('Math::BigInt') ) {
                require Math::BigInt;
                my $max_i64 = Math::BigInt->new('9223372036854775807');
                return Brocken::Lindsay::IR::Constant->new( type => $operand->type, value => $v->copy->bneg ) if $v->bcmp($max_i64) > 0;
            }
        }
        return $builder->build_neg( $operand, undef, $line, $col ) if $op eq '-';
        Carp::croak( "Unknown unary operator '$op' at " . $self->_loc($ast) );
    }

    # `++`/`--` (spec 4.4). The operand must be an lvalue -- a variable, a field access, or an array element. A numeric
    # slot is read, stepped in place, and written back with a plain store; a prefix form yields the post-value, a
    # postfix form the pre-value, and neither result owns a reference.
    #
    # An owned dynamic (`Any`) slot -- an `Any` local, a dynamic field, or an owned `Any` array element -- is stepped by
    # the runtime, which carries the owning-store contract (take a reference to the box it stores, release the one it
    # displaces) and returns an owned reference to the pre- or post-value. That call result is marked owned, so a store
    # consumes the reference and a discard releases it. A borrowed `Any` parameter is promoted to an owned slot first,
    # so the caller's box is never released.
    #
    # A `String` (ptr) slot takes the magical ASCII increment for `++`, or a numeric decrement for `--`; the fresh bytes
    # are stored plainly, since a string carries no reference count. A hash element holds a boxed `Any`, so it steps
    # through the runtime helpers below.
    method lower_incdec( $ast, $discard = 0 ) {
        my $op     = $ast->op;
        my $prefix = $ast->prefix;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $operand = $ast->operand;

        # `@a[i]++` is the element `$a[i]++`; a multi-element slice is not a step target.
        if ( $operand->isa('Brocken::Katsuro::AST::Expr::ArraySlice') ) {
            my $elem = $self->_array_slice_single_index($operand);
            Carp::croak( "++/-- on a multi-element slice is not supported at " . $self->_loc($ast) ) unless $elem;
            $operand = $elem;
        }
        my ( $addr, $stored_type, $is_field_target, $is_weak_field );
        my $target_name = undef;
        if ( $operand->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            $target_name = $operand->name;
            my $key = $operand->sigil eq '@' ? '@' . $operand->name : $operand->name;
            $addr = $symbols->{$key};
            Carp::croak( "Undefined variable '" . $operand->name . "' at " . $self->_loc($operand) ) unless $addr;
            if ( $addr->isa('Brocken::Lindsay::IR::Instruction::GetElementPtr') && $current_class ) {
                my $cd      = $classes->{$current_class};
                my ($field) = $cd ? grep { $_->{name} eq $operand->name } $cd->{own_fields}->@* : ();
                $stored_type     = $field ? $field->{ir_type} : Brocken::Lindsay::IR::Type::i64();
                $is_field_target = 1;
                $is_weak_field   = 1 if $field && $field->{weak};
            }
            else {
                $stored_type = $addr->allocated_type;
            }
        }
        elsif ( $operand->isa('Brocken::Katsuro::AST::Expr::FieldAccess') ) {
            $addr = $self->lower_field_addr($operand);
            my $cls     = $self->resolve_class_name($operand);
            my $cd      = $classes->{$cls};
            my ($field) = grep { $_->{name} eq $operand->field } $cd->{own_fields}->@*;
            Carp::croak( "Unknown field '" . $operand->field . "' in class '$cls' at " . $self->_loc($operand) ) unless $field;
            $stored_type     = $field->{ir_type};
            $is_field_target = 1;
            $is_weak_field   = 1 if $field->{weak};
        }
        elsif ( $operand->isa('Brocken::Katsuro::AST::Expr::ArrayIndex') ) {
            $addr        = $self->lower_array_addr($operand);
            $stored_type = $addr->base_type;
        }
        elsif ( $operand->isa('Brocken::Katsuro::AST::Expr::HashIndex') ) {

            # `$h{k}++` / `++$h{k}`: step the boxed value at that key and write it back. The table may grow, so the
            # helper loads the table from the `%h` slot and stores the fresh pointer back into it. The key is
            # evaluated once, before the step.
            my $base = $operand->hash;
            Carp::croak( "++/-- on a hash element needs a hash variable at " . $self->_loc($ast) )
                unless $base->isa('Brocken::Katsuro::AST::Expr::Var') && $base->sigil eq '%';
            my $slot = $symbols->{ '%' . $base->name } // $symbols->{ $base->name };
            Carp::croak( "Unknown hash variable '%" . $base->name . "' at " . $self->_loc($operand) ) unless $slot;
            my $key      = $self->_lower_hash_key( $operand->key, $line, $col );
            my $hb       = $self->_hash_heap_base( $line, $col );
            my $op_const = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $op eq '++' ? 0 : 1 );

            if ($discard) {
                $builder->build_call(
                    $self->_reflect_runtime( 'hash_incdec_discard', $ast, $line, $col ),
                    [ $hb, $slot, $key, $op_const ],
                    undef, $line, $col
                );
                return;
            }
            my $postfix_const = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $prefix ? 0 : 1 );
            return $self->_owned_dynamic_runtime_call( 'hash_incdec', [ $hb, $slot, $key, $op_const, $postfix_const ], $line, $col );
        }
        else {
            Carp::croak( "++/-- target must be a variable, field access, or array index at " . $self->_loc($ast) );
        }
        my $hb           = $self->_hash_heap_base( $line, $col );
        my $is_rc        = defined $target_name && $needs_rc->{$target_name};
        my $is_borrowed  = defined $target_name && $borrowed_params->{$target_name};
        my $is_dyn_field = $is_field_target     && $stored_type->kind eq 'dynamic' && !$is_weak_field;
        my $is_owned_elem
            = $operand->isa('Brocken::Katsuro::AST::Expr::ArrayIndex') &&
            $operand->array->isa('Brocken::Katsuro::AST::Expr::Var')   &&
            $operand->array->sigil eq '@'                              &&
            $array_owned_elem->{ '@' . $operand->array->name };
        my $is_dyn_rc     = $is_dyn_field || ( $stored_type->kind eq 'dynamic' && ( $is_rc || $is_borrowed || $is_owned_elem ) );
        my $postfix_const = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $prefix ? 0 : 1 );

        if ( $stored_type->kind eq 'dynamic' ) {
            if ($is_dyn_rc) {
                if ($is_borrowed) {
                    my $old = $builder->build_load( $stored_type, $addr, undef, $line, $col );
                    $self->_build_incref( $old, $line, $col );
                    delete $borrowed_params->{$target_name};
                    $self->_note_rc($target_name);
                }
                if ($discard) {

                    # Nobody keeps the pre-value, so step the slot in place instead of materialising a box that would be
                    # released on the very next instruction (and briefly buffered as a cycle suspect).
                    my $rt_name = $op eq '++' ? 'inc_slot_discard' : 'dec_slot_discard';
                    $builder->build_call( $self->_reflect_runtime( $rt_name, $ast, $line, $col ), [ $hb, $addr ], undef, $line, $col );
                    return;
                }
                my $rt_name = $op eq '++' ? 'inc_slot' : 'dec_slot';
                return $self->_owned_dynamic_runtime_call( $rt_name, [ $hb, $addr, $postfix_const ], $line, $col );
            }
            Carp::croak( "++/-- on a weak or borrowed dynamic slot is not supported at " . $self->_loc($ast) );
        }
        if ( $stored_type->kind eq 'float' ) {
            my $old = $builder->build_load( $stored_type, $addr, undef, $line, $col );
            my $one = Brocken::Lindsay::IR::Constant->new( type => $stored_type, value => 1.0 );
            my $new = $op eq '++' ? $builder->build_add( $old, $one, undef, $line, $col ) : $builder->build_sub( $old, $one, undef, $line, $col );
            $builder->build_store( $new, $addr, $line, $col );
            return $prefix ? $new : $old;
        }
        if ( $stored_type->kind eq 'int' ) {
            my $old = $builder->build_load( $stored_type, $addr, undef, $line, $col );
            my $one = Brocken::Lindsay::IR::Constant->new( type => $stored_type, value => 1 );
            my $new = $op eq '++' ? $builder->build_add( $old, $one, undef, $line, $col ) : $builder->build_sub( $old, $one, undef, $line, $col );
            $builder->build_store( $new, $addr, $line, $col );
            return $prefix ? $new : $old;
        }
        if ( $stored_type->kind eq 'ptr' ) {
            if ( defined $target_name && $var_class->{$target_name} ) {
                Carp::croak( "++/-- on a class instance is not supported at " . $self->_loc($ast) );
            }
            my $old     = $builder->build_load( $stored_type, $addr, undef, $line, $col );
            my $rt_name = $op eq '++' ? 'str_inc_bytes' : 'str_dec_bytes';
            my $new     = $builder->build_call( $self->_reflect_runtime( $rt_name, $ast, $line, $col ), [ $hb, $old ], undef, $line, $col );
            $builder->build_store( $new, $addr, $line, $col );
            return $prefix ? $new : $old;
        }
        Carp::croak( "++/-- needs a numeric, String, or Any target at " . $self->_loc($ast) );
    }

    # Call a runtime helper that hands back a freshly owned dynamic (`Any`) reference, marking it owned so the store and
    # discard sites release it exactly once (the same wrapper `lower_delete` uses for `hash_delete`).
    method _owned_dynamic_runtime_call( $name, $args, $line, $col ) {
        my $rt = $self->_reflect_runtime( $name, undef, $line, $col );
        my $fn
            = Brocken::Lindsay::IR::Function->new( name => $rt->name, return_type => Brocken::Lindsay::IR::Type::dynamic(), params => $rt->params );
        $returns_owned->{ $fn->name } = 1;
        return $builder->build_call( $fn, $args, undef, $line, $col );
    }

    # Lower an anonymous sub expression to a closure value: an environment record holding the hidden function's code
    # pointer followed by one pointer per captured cell, boxed as a tag-10 `Any`. The body was already hoisted to a
    # top-level function by the closure pre-pass, and every captured name in this scope is a `CellRef`, so the pointer
    # stored here is the very storage the declaring scope reads and writes through.
    method lower_anon_sub($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        Carp::croak( "Closures are not supported on the Wasm target at " . $self->_loc($ast) ) if $target_is_wasm;
        my $hidden = $ast->hidden_name;
        Carp::croak( "Anonymous sub was not hoisted at " . $self->_loc($ast) ) unless defined $hidden && length $hidden;
        my @caps = $ast->captures ? $ast->captures->@* : ();
        my $hb   = $self->_hash_heap_base( $line, $col );

        # The environment record is `[code, cell0, cell1, ...]`. It is immortal, exactly like the cells it points at.
        my $ncells = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => scalar @caps );
        my $env    = $builder->build_call( $self->_reflect_runtime( 'closure_alloc', $ast, $line, $col ), [ $hb, $ncells ], undef, $line, $col );
        my $fnptr  = $builder->build_func_addr( $hidden, undef, $line, $col );
        $builder->build_store( $fnptr, $env, $line, $col );
        my $i = 0;
        for my $cap (@caps) {
            my $sym = $symbols->{ $cap->{name} };
            Carp::croak( "Cannot capture '" .
                    $cap->{name} .
                    "': it is not stored in a heap cell (capturing a for-range or catch variable is not yet supported) at " .
                    $self->_loc($ast) )
                unless $sym && $sym->isa('Brocken::Lindsay::IR::CellRef');
            my $off  = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 8 * ( $i + 1 ) );
            my $slot = $builder->build_add( $env, $off, undef, $line, $col );
            $builder->build_store( $sym, $slot, $line, $col );
            $i++;
        }

        # Box the environment into a tag-10 dynamic value. The runtime helper returns the box as a `ptr`; a
        # dynamic-returning twin is declared so the front end treats the result as an `Any` box rather than re-boxing
        # the pointer.
        my $rt = $self->_reflect_runtime( 'make_closure', $ast, $line, $col );
        my $fn
            = Brocken::Lindsay::IR::Function->new( name => $rt->name, return_type => Brocken::Lindsay::IR::Type::dynamic(), params => $rt->params );
        return $builder->build_call( $fn, [ $hb, $env ], undef, $line, $col );
    }

    # `$c(args)` -- a call through a closure value. The value is a tag-10 box whose payload is the environment record,
    # and offset 0 of that record is the code pointer. The hidden function's signature is uniformly
    # `(%__heap_base, %__want, %__env, user...)` with every user argument and the result boxed as `Any`, so each
    # argument is converted to a box and the call is made indirectly.
    method lower_indirect_call($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $callee_box = $self->lower_expression( $ast->callee );

        # A dynamic value IS the box pointer; unboxing with `$unbox_ptr` reads the eight-byte payload at offset 8,
        # which is the environment pointer.
        my $env   = $self->maybe_convert_type( $callee_box, Brocken::Lindsay::IR::Type::ptr(), $line, $col, 1 );
        my $fnptr = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $env, undef, $line, $col );
        my @args;
        push @args, $self->_hash_heap_base( $line, $col );
        my $want_val;
        if ( defined $_want_override ) {
            $want_val = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $_want_override );
        }
        elsif ( $symbols->{'__want'} ) {
            $want_val = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $symbols->{'__want'}, undef, $line, $col );
        }
        else {
            $want_val = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 );
        }
        push @args, $want_val;
        push @args, $env;
        my $dyn = Brocken::Lindsay::IR::Type::dynamic();
        for my $arg_ast ( $ast->args->@* ) {
            my $raw = $self->_lower_in_list_context($arg_ast);
            push @args, $self->maybe_convert_type( $raw, $dyn, $line, $col );
        }
        $self->_emit_fuel_check( $line, $col );
        return $builder->build_call_indirect( $fnptr, \@args, $dyn, undef, $line, $col );
    }

    # `\$x`, `\@a`, `\%h`, `\"text"`, `\(a => 1)`, `\(1,2,3)`, `\(sub {...})`: hand back the address of the operand's
    # storage. The reference is a raw pointer; the shape of what it points at is kept on the AST node so a later
    # postderef can interpret the bits (there is no runtime tag on an ordinary scalar slot). A scalar's slot is already
    # an address; an array's is the element-0 base (stepping past the heap header for a runtime-sized array); a hash's
    # slot holds the table pointer. An anonymous literal is materialized into storage that outlives the expression.
    method lower_ref($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $operand = $ast->operand;
        if ( $operand->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            my $sigil = $operand->sigil;
            my $name  = $operand->name;
            if ( $sigil eq '$' ) {
                my $sym = $symbols->{$name} // Carp::croak( "Undefined variable '\$$name' at " . $self->_loc($ast) );
                Carp::croak( "Cannot take a reference to '\$$name' at " . $self->_loc($ast) )
                    unless $sym->isa('Brocken::Lindsay::IR::Instruction::Alloca');
                $ast->set_meta( { sigil => '$', ir_type => $sym->allocated_type } );
                return $sym;
            }
            if ( $sigil eq '@' ) {
                my ( $base, $elem_type ) = $self->_lower_array_element_base( $operand, $line, $col );
                my $key     = '@' . $name;
                my $is_heap = $needs_rc->{$key} ? 1 : 0;
                my $kind    = $elem_type->kind eq 'float' ? 1 : $elem_type->kind eq 'dynamic' ? 2 : 0;
                $ast->set_meta(
                    {   sigil     => '@',
                        name      => $name,
                        elem_type => $elem_type,
                        kind      => $kind,
                        count     => $is_heap ? undef : $array_counts->{$key},
                        is_heap   => $is_heap
                    }
                );
                return $base;
            }
            if ( $sigil eq '%' ) {
                my $h = $self->lower_expression($operand);
                $ast->set_meta( { sigil => '%', name => $name } );
                return $h;
            }
        }
        if ( $operand->isa('Brocken::Katsuro::AST::Expr::Const') && $operand->type eq 'String' ) {
            my $str  = $self->lower_expression($operand);
            my $cell = $self->_emit_cell_alloc( Brocken::Lindsay::IR::Type::ptr(), $line, $col );
            $builder->build_store( $str, $cell, $line, $col );
            $ast->set_meta( { sigil => '$', ir_type => Brocken::Lindsay::IR::Type::ptr(), anonymous => 1 } );
            return $cell;
        }
        if ( $operand->isa('Brocken::Katsuro::AST::Expr::Hash') ) {
            my $h = $self->lower_hash_expr($operand);
            $ast->set_meta( { sigil => '%', anonymous => 1 } );
            return $h;
        }

        # A list literal becomes a tag-9 growable `Any` array, the same representation a variadic callee's `@_` uses.
        # Every element is boxed with a reference the immortal array owns, so `->@*` and `->@[...]` can read it with the
        # existing kind-2 paths. As for `\@a`, the pointer handed out is the element-0 base, not the tag-9 header.
        if ( $operand->isa('Brocken::Katsuro::AST::Expr::List') ) {
            my @elements = map { $self->_box_owned_value( $self->_lower_in_list_context($_), $line, $col ) } $operand->elements->@*;
            my $count    = scalar @elements;
            my $arr      = $builder->build_call(
                $self->_reflect_runtime( 'alloc_array', undef, $line, $col ),
                [ $self->_hash_heap_base( $line, $col ), $self->_const_i64($count), $self->_const_i64(8) ],
                undef, $line, $col
            );
            for my $i ( 0 .. $#elements ) {
                my $offset    = $self->_const_i64( 24 + $i * 8 );
                my $elem_addr = $builder->build_add( $arr, $offset, undef, $line, $col );
                $builder->build_store( $elements[$i], $elem_addr, $line, $col );
            }
            my $base = $builder->build_add( $arr, $self->_const_i64(24), undef, $line, $col );
            $ast->set_meta(
                { sigil => '@', elem_type => Brocken::Lindsay::IR::Type::dynamic(), kind => 2, count => undef, is_heap => 1, anonymous => 1 } );
            return $base;
        }

        # A code reference is a scalar cell holding the closure box, so `->$*` recovers the box and `$r->()` calls it.
        if ( $operand->isa('Brocken::Katsuro::AST::Expr::AnonSub') ) {
            my $box  = $self->_box_owned_value( $self->lower_anon_sub($operand), $line, $col );
            my $cell = $self->_emit_cell_alloc( Brocken::Lindsay::IR::Type::dynamic(), $line, $col );
            $builder->build_store( $box, $cell, $line, $col );
            $ast->set_meta( { sigil => '$', ir_type => Brocken::Lindsay::IR::Type::dynamic(), anonymous => 1, code => 1 } );
            return $cell;
        }
        Carp::croak( "A reference needs a variable, string literal, list, hash literal, or anonymous sub at " . $self->_loc($ast) );
    }

    # The reference metadata a `$` variable holds, used to interpret a postderef on that variable. A parameter seeded
    # with a ref annotation stores the metadata hash directly; a local stores the Ref node whose meta was filled in.
    method _ref_meta_for($ast) {
        my $operand = $ast->operand;
        Carp::croak( "Postderef needs a variable holding a reference at " . $self->_loc($ast) )
            unless $operand->isa('Brocken::Katsuro::AST::Expr::Var') && $operand->sigil eq '$';
        my $ref  = $ref_info->{ $operand->name } // Carp::croak( "'\$" . $operand->name . "' does not hold a reference at " . $self->_loc($ast) );
        my $meta = ( ref($ref) eq 'HASH' && $ref->{sigil} ) ? $ref : $ref->meta;
        Carp::croak( "Reference metadata is unavailable at " . $self->_loc($ast) ) unless $meta;
        return $meta;
    }

    # The shape metadata an argument expression carries into a call. A `\...` expression records its own shape when
    # lowered; a `$` variable carries the shape recorded when it was bound to a reference, including an annotated
    # parameter. This is what lets a caller prove that an argument really has the shape the callee's annotation claims.
    method _ref_meta_from_expr($expr) {
        $expr = $expr->expr while $expr->isa('Brocken::Katsuro::AST::Expr::Paren');
        return $expr->meta if $expr->isa('Brocken::Katsuro::AST::Expr::Ref');
        return undef unless $expr->isa('Brocken::Katsuro::AST::Expr::Var') && $expr->sigil eq '$';
        my $ref = $ref_info->{ $expr->name } // return undef;
        return ( ref($ref) eq 'HASH' && $ref->{sigil} ) ? $ref : $ref->meta;
    }

    method _ref_types_compatible( $want, $got ) {
        return 0 unless $want->kind eq $got->kind && $want->bits == $got->bits;
        return $want->is_signed == $got->is_signed if $want->kind eq 'int';
        return 1;
    }

    method _ref_shapes_compatible( $want, $got ) {
        return 0 unless $want->{sigil} eq $got->{sigil};
        if ( $want->{sigil} eq '$' ) {
            return $self->_ref_types_compatible( $want->{ir_type}, $got->{ir_type} );
        }
        if ( $want->{sigil} eq '@' ) {
            return 0 unless $self->_ref_types_compatible( $want->{elem_type}, $got->{elem_type} );
            return 0 unless !!$want->{is_heap} == !!$got->{is_heap};
            return 0 if defined( $want->{count} ) != defined( $got->{count} );
            return 0 if defined( $want->{count} ) && $want->{count} != $got->{count};
            return 1;
        }
        return 1;    # every hash reference has the same shape
    }

    # Validate one argument against a callee's reference annotation. The ABI still passes a bare pointer, so without
    # this check a wrong-shaped argument would be reinterpreted by the callee's postderef with no runtime guard.
    method _check_ref_arg_slot( $shapes, $di, $arg_ast, $param_ir, $call_name, $loc ) {
        return unless $shapes && defined $shapes->[$di];
        my $pname = ( $param_ir && defined $param_ir->name ) ? $param_ir->name : '$' . ( $di + 1 );
        $pname =~ s/^%//;
        my $want = $shapes->[$di];
        my $got  = $self->_ref_meta_from_expr($arg_ast);
        Carp::croak("Argument for reference parameter '\$$pname' of '$call_name' must be a reference at $loc") unless $got && $got->{sigil};
        Carp::croak("Reference argument for '\$$pname' of '$call_name' has the wrong shape at $loc")
            unless $self->_ref_shapes_compatible( $want, $got );
    }

    method _postderef_index_values( $ast, $meta, $line, $col ) {
        my @values;
        for my $sub ( $ast->subscripts->@* ) {
            if ( $sub->isa('Brocken::Katsuro::AST::Expr::Range') ) {
                my $from = $self->lower_expression( $sub->from );
                my $to   = $self->lower_expression( $sub->to );
                Carp::croak( 'A postderef range needs constant bounds at ' . $self->_loc($ast) )
                    unless $from->isa('Brocken::Lindsay::IR::Constant') && $to->isa('Brocken::Lindsay::IR::Constant');
                push @values,
                    map { Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $_ ) } $from->value .. $to->value;
            }
            else {
                my $value = $self->lower_expression($sub);
                $value = $self->maybe_convert_type( $value, Brocken::Lindsay::IR::Type::i64(), $line, $col ) if $value->type->kind eq 'dynamic';
                push @values, $value;
            }
        }
        return \@values;
    }

    # Postfix dereference of a reference held in a `$` variable: `$r->$*`, `$r->@*`, `$r->%*`, `$r->@[...]`, `$r->@{...}`.
    method lower_postderef($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );

        # Capture the context before lowering the operand: lowering a plain variable clears `_list_ctx`, which would
        # otherwise make a postderef slice look scalar by the time its form is handled below.
        my $list_ctx = $_list_ctx;
        my $meta     = $self->_ref_meta_for($ast);
        my $ptr      = $self->lower_expression( $ast->operand );
        my $form     = $ast->form;
        if ( $form eq '$*' ) {
            Carp::croak( "Only a scalar reference supports ->\$* at " . $self->_loc($ast) ) unless $meta->{sigil} eq '$';
            return $builder->build_load( $meta->{ir_type}, $ptr, undef, $line, $col );
        }
        if ( $form eq '%*' ) {
            Carp::croak( "Only a hash reference supports ->%* at " . $self->_loc($ast) ) unless $meta->{sigil} eq '%';
            return $ptr;
        }
        if ( $form eq '@[]' ) {
            Carp::croak( "Only an array reference supports ->\@[] at " . $self->_loc($ast) ) unless $meta->{sigil} eq '@';
            my $indices = $self->_postderef_index_values( $ast, $meta, $line, $col );
            if ( !$list_ctx ) {
                return $self->lower_undef($ast) unless @$indices;
                my $addr = $builder->build_gep( $meta->{elem_type}, $ptr, [ $indices->[-1] ], undef, $line, $col );
                return $builder->build_load( $meta->{elem_type}, $addr, undef, $line, $col );
            }
            my $list = $self->_lower_ptr_list( $indices, $line, $col );
            return $builder->build_call(
                $self->_reflect_runtime( 'array_slice', $ast, $line, $col ),
                [   $self->_hash_heap_base( $line, $col ),                                                                    $ptr,
                    Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $meta->{kind} ), $list
                ],
                undef, $line, $col
            );
        }
        if ( $form eq '@{}' ) {
            Carp::croak( "Only a hash reference supports ->\@{} at " . $self->_loc($ast) ) unless $meta->{sigil} eq '%';
            my @keys = map { $self->_lower_hash_key( $_, $line, $col ) } $ast->subscripts->@*;
            if ( !$list_ctx ) {
                return $self->lower_undef($ast) unless @keys;
                my $val = $builder->build_call( $self->_reflect_runtime( 'hash_get', $ast, $line, $col ), [ $ptr, $keys[-1] ], undef, $line, $col );
                return $self->_reinterpret_dynamic( $val, $line, $col );
            }
            my $list = $self->_lower_ptr_list( \@keys, $line, $col );
            return $builder->build_call(
                $self->_reflect_runtime( 'hash_slice', $ast, $line, $col ),
                [ $self->_hash_heap_base( $line, $col ), $ptr, $list ],
                undef, $line, $col
            );
        }
        if ( $form eq '@*' ) {
            Carp::croak( "Only an array reference supports ->\@* at " . $self->_loc($ast) ) unless $meta->{sigil} eq '@';
            if ( !$list_ctx ) {
                if ( $meta->{is_heap} ) {
                    my $heap = $builder->build_gep(
                        Brocken::Lindsay::IR::Type::i8(),
                        $ptr,  [ Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => -24 ) ],
                        undef, $line, $col
                    );
                    return $builder->build_call( $self->_reflect_runtime( 'array_len', $ast, $line, $col ), [$heap], undef, $line, $col );
                }
                return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $meta->{count} // 0 );
            }
            if ( $meta->{is_heap} ) {
                my $elem = $meta->{elem_type};
                my $kind
                    = $elem->kind eq 'int' &&
                    $elem->bits == 64 &&
                    $elem->signed ? 0 : $elem->kind eq 'float' &&
                    $elem->bits == 64 ? 1 : $elem->kind eq 'dynamic' ? 2 : undef;
                Carp::croak( "->\@* does not support this array element kind at " . $self->_loc($ast) ) unless defined $kind;
                my $heap = $builder->build_gep(
                    Brocken::Lindsay::IR::Type::i8(),
                    $ptr,  [ Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => -24 ) ],
                    undef, $line, $col
                );
                return $builder->build_call(
                    $self->_reflect_runtime( 'array_to_list', $ast, $line, $col ),
                    [   $self->_hash_heap_base( $line, $col ),
                        $heap, Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $kind )
                    ],
                    undef, $line, $col
                );
            }
            my @indices = map { Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $_ ) }
                0 .. ( $meta->{count} // 0 ) - 1;
            my $list = $self->_lower_ptr_list( \@indices, $line, $col );
            return $builder->build_call(
                $self->_reflect_runtime( 'array_slice', $ast, $line, $col ),
                [   $self->_hash_heap_base( $line, $col ),                                                                    $ptr,
                    Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $meta->{kind} ), $list
                ],
                undef, $line, $col
            );
        }
        Carp::croak( "Unknown postderef form '$form' at " . $self->_loc($ast) );
    }

    method _emit_fuel_check( $line, $col ) {
        return unless $symbols->{'__heap_base'};
        return unless defined $fuel_exit_block;

        # Emit fuel decrement + overflow check in a dedicated block, then branch to fuel_exit_block or a fresh ok_block.
        # Keeping the memory ops in a separate block from any subsequent call_func avoids the register-allocator
        # pressure that previously corrupted PE binaries (Bug 9 - the load/add/load/sub/store/cmp sequence placed inline
        # right before a call_func confused the allocator when a physical register overlapped a call argument and the
        # ICB base).
        my $hb_fuel    = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
        my $fuel_off   = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::FUEL );
        my $fuel_addr  = $builder->build_add( $hb_fuel, $fuel_off, undef, $line, $col );
        my $fuel_val   = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $fuel_addr, undef, $line, $col );
        my $one        = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 );
        my $fuel_after = $builder->build_sub( $fuel_val, $one, undef, $line, $col );
        $builder->build_store( $fuel_after, $fuel_addr, $line, $col );
        my $zero      = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
        my $exhausted = $builder->build_icmp( 'sle', $fuel_after, $zero, undef, $line, $col );
        my $ok_block  = $current_func->append_block( $self->unique_block_name('fuel_cont') );
        $builder->build_cond_br( $exhausted, $fuel_exit_block, $ok_block, $line, $col );
        $builder->position_at_end($ok_block);
        $current_block = $ok_block;
    }

    method _emit_cap_check( $required_cap, $line, $col ) {
        return unless $symbols->{'__heap_base'};
        return unless defined $fuel_exit_block;
        my $hb         = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
        my $caps_off   = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::CAPABILITIES );
        my $caps_addr  = $builder->build_add( $hb, $caps_off, undef, $line, $col );
        my $caps_val   = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $caps_addr, undef, $line, $col );
        my $cap_mask   = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $required_cap );
        my $allowed    = $builder->build_and( $caps_val, $cap_mask, undef, $line, $col );
        my $zero       = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
        my $blocked    = $builder->build_icmp( 'eq', $allowed, $zero, undef, $line, $col );
        my $sec_block  = $current_func->append_block( $self->unique_block_name('cap_violation') );
        my $cont_block = $current_func->append_block( $self->unique_block_name('cap_cont') );
        $builder->build_cond_br( $blocked, $sec_block, $cont_block, $line, $col );
        $builder->position_at_end($sec_block);
        $current_block = $sec_block;
        my $err_off       = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::ERR_CODE );
        my $err_code_addr = $builder->build_add( $hb, $err_off, undef, $line, $col );
        my $err_code_val  = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::ERR_SECURITY );
        $builder->build_store( $err_code_val, $err_code_addr, $line, $col );
        $builder->build_br( $fuel_exit_block, $line, $col );
        $builder->position_at_end($cont_block);
        $current_block = $cont_block;
    }

    method _emit_div_zero_check( $rhs, $line, $col ) {
        return $rhs unless $symbols->{'__heap_base'};
        return $rhs unless defined $fuel_exit_block;
        my $rhs_type  = $rhs->type;
        my $zero      = Brocken::Lindsay::IR::Constant->new( type => $rhs_type, value => 0 );
        my $is_zero   = $builder->build_icmp( 'eq', $rhs, $zero, undef, $line, $col );
        my $err_block = $current_func->append_block( $self->unique_block_name('div_by_zero') );
        my $ok_block  = $current_func->append_block( $self->unique_block_name('div_ok') );
        $builder->build_cond_br( $is_zero, $err_block, $ok_block, $line, $col );
        $builder->position_at_end($err_block);
        $current_block = $err_block;
        my $hb       = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
        my $err_off  = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::ERR_CODE );
        my $err_addr = $builder->build_add( $hb, $err_off, undef, $line, $col );
        my $err_val  = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::ERR_DIV_ZERO );
        $builder->build_store( $err_val, $err_addr, $line, $col );
        $builder->build_br( $fuel_exit_block, $line, $col );
        $builder->position_at_end($ok_block);
        $current_block = $ok_block;
        return $rhs;
    }

    # Lower one element of an argument list. Perl evaluates every argument in list context, so a call sitting directly
    # in that position is told want=list -- a callee that consults want("list") then returns a list rather than boxing
    # a single scalar. The override covers only the argument's own outermost call; lower_expression drops it before
    # descending into any operator, which imposes its own (scalar) context.
    method _lower_in_list_context($expr) {
        my $saved          = $_want_override;
        my $saved_list_ctx = $_list_ctx;
        $_want_override = 2;
        $_list_ctx      = 1;
        my $val = $self->lower_expression($expr);
        $_want_override = $saved;
        $_list_ctx      = $saved_list_ctx;
        return $val;
    }

    # Box a lowered value for a slot that owns an `Any` reference, taking the reference the slot will later release. A
    # dynamic value keeps its box: a borrowed one (a local, a parameter) gets a fresh reference, while an owned call
    # result already carries one and is consumed. A native value is boxed fresh, and a fresh box starts at refcount 0,
    # so the owning slot takes the reference for it. Returns the dynamic value to store.
    method _box_owned_value( $val, $line, $col ) {
        if ( $val->type->kind eq 'dynamic' ) {
            $self->_build_incref( $val, $line, $col ) unless $self->_owned_call_result($val);
            return $val;
        }
        my $boxed = $self->maybe_convert_type( $val, Brocken::Lindsay::IR::Type::dynamic(), $line, $col );
        $self->_build_incref( $boxed, $line, $col );
        return $boxed;
    }

    # Build the argument array a variadic callee receives as `@_`: a fresh tag-9 growable array holding one boxed
    # argument per element. It is allocated through `alloc_array`, so it carries the capacity field the mutators
    # (push/shift/...) need, and each element is stored with a reference the callee's scope-exit release will drop.
    # Ownership of the array and of every box it holds transfers to the callee at the call, so the call site keeps no
    # reference of its own -- exactly the shape `_bind_variadic_args` binds on the other side.
    method _build_args_array( $arg_exprs, $line, $col ) {
        my $i64_type = Brocken::Lindsay::IR::Type::i64();
        my $hb       = $self->_hash_heap_base( $line, $col );
        my @elements;
        for my $arg ( $arg_exprs->@* ) {
            push @elements, $self->_box_owned_value( $self->_lower_in_list_context($arg), $line, $col );
        }
        my $count = scalar @elements;
        my $arr   = $builder->build_call(
            $self->_reflect_runtime( 'alloc_array', undef, $line, $col ),
            [ $hb, $self->_const_i64($count), $self->_const_i64(8) ],
            undef, $line, $col
        );
        for my $i ( 0 .. $#elements ) {
            my $offset    = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 24 + $i * 8 );
            my $elem_addr = $builder->build_add( $arr, $offset, undef, $line, $col );
            $builder->build_store( $elements[$i], $elem_addr, $line, $col );
        }
        return $arr;
    }

    # Fill a fixed-arity call's argument slots when the callee declares named parameters. Positional arguments fill
    # the leading slots in order; a trailing hash literal's pairs fill the named parameters by name (`port => 9000`).
    # Every parameter left unfilled takes its default, and a required one left unfilled is an error. The returned list
    # is in parameter order, ready to append after the hidden arguments. `$base` is the number of hidden parameters
    # (so `$base + $di` addresses user parameter `$di` in the IR function) and `$convert_flag` is the `maybe_convert_type`
    # unbox flag, which differs between free functions and methods.
    method _lower_named_args( $callee, $ast, $name, $base, $convert_flag, $user_params ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $named_map = $named_params->{$name};
        my $shapes    = $param_ref_shapes->{$name};
        my @raw       = $ast->args->@*;

        # A trailing hash literal is the named-argument list; without one every argument is positional.
        my @pairs;
        if ( @raw && $raw[-1]->isa('Brocken::Katsuro::AST::Expr::Hash') ) {
            my $hash = pop @raw;
            @pairs = $hash->pairs->@*;
        }
        my @positional = @raw;
        Carp::croak( "Too many arguments to '$name': $user_params expected, got " . @positional . " at " . $self->_loc($ast) )
            if @positional > $user_params;
        my @slot;    # user-parameter index -> lowered IR value
        my @saved;

        # A value that lands in a parameter is bound to that parameter's name while the rest of the call is lowered, so
        # a later default may reference an earlier argument. Binding is only needed when the callee has a default, for
        # the same shadowing reason as the positional path.
        my $defaults = $param_defaults->{$name};
        my $bind     = sub ( $di, $val ) {
            return unless $defaults;
            my $rec = $defaults->[$di];
            push @saved, [ $rec->{name}, $symbols->{ $rec->{name} } ];
            $symbols->{ $rec->{name} } = $val;
        };
        my $convert = sub ( $val, $di ) {
            return $self->maybe_convert_type( $val, $callee->params->[ $base + $di ]->type, $line, $col, $convert_flag );
        };
        for my $di ( 0 .. $#positional ) {
            my $arg = $positional[$di];
            my $val = $self->_lower_in_list_context($arg);
            $self->_shared_require_unmanaged( $arg, $val ) if $self->_is_shared_source_type( ( $function_param_types->{$name} // [] )->[$di] // '' );
            $self->_check_ref_arg_slot( $shapes, $di, $arg, $callee->params->[ $base + $di ], $name, $self->_loc($ast) );
            $val = $convert->( $val, $di );
            $slot[$di] = $val;
            $bind->( $di, $val );
        }

        # A named pair fills the parameter of that name. Naming a parameter that was already filled positionally, or
        # one the signature does not declare, is an error.
        for my $pair (@pairs) {
            my $key_node = $pair->{key};
            Carp::croak( "Named arguments must use a string key in a call to '$name' at " . $self->_loc($ast) )
                unless $key_node->isa('Brocken::Katsuro::AST::Expr::Const') && $key_node->type eq 'String';
            my $key = $key_node->value;
            my $di  = $named_map->{$key};
            Carp::croak( "Unknown named parameter '$key' in a call to '$name' at " . $self->_loc($ast) ) unless defined $di;
            Carp::croak( "Parameter '$key' is already set in a call to '$name' at " . $self->_loc($ast) ) if defined $slot[$di];
            my $arg = $pair->{value};
            my $val = $self->_lower_in_list_context($arg);
            $self->_shared_require_unmanaged( $arg, $val ) if $self->_is_shared_source_type( ( $function_param_types->{$name} // [] )->[$di] // '' );
            $self->_check_ref_arg_slot( $shapes, $di, $arg, $callee->params->[ $base + $di ], $name, $self->_loc($ast) );
            $val = $convert->( $val, $di );
            $slot[$di] = $val;
            $bind->( $di, $val );
        }

        # Every parameter still unfilled takes its default; a required one (no default) is an error.
        for my $di ( 0 .. $user_params - 1 ) {
            next if defined $slot[$di];
            my $rec = $defaults ? $defaults->[$di] : undef;
            if ( $rec && defined $rec->{default} ) {
                my $val = $convert->( $self->lower_expression( $rec->{default} ), $di );
                $slot[$di] = $val;
                $bind->( $di, $val );
            }
            else {
                my $missing = $di + 1;
                Carp::croak( "Missing required argument $missing of '$name' (its parameter has no default) at " . $self->_loc($ast) );
            }
        }
        $symbols->{ $_->[0] } = $_->[1] for @saved;
        return [ map { $slot[$_] } 0 .. $user_params - 1 ];
    }

    # Allocate the caller-side cells a tuple callee writes into. They are ordinary stack allocas of the result types;
    # only their addresses cross the call boundary, so no native backend has to grow a multi-result ABI.
    method _build_tuple_return_slots( $tuple_types, $line, $col ) {
        return [ map { $builder->build_alloca( $tuple_types->[$_], $self->unique_value_name( '%tuple.ret' . $_ ), undef, $line, $col ) }
                0 .. $#$tuple_types ];
    }

    method _tuple_slots_to_list_ptr( $tuple_types, $slots, $line, $col ) {
        my @values = map { $builder->build_load( $tuple_types->[$_], $slots->[$_], undef, $line, $col ) } 0 .. $#$tuple_types;
        return $self->_build_list_ptr_from_values( \@values, $line, $col );
    }

    method lower_call_expr($ast) {
        my $name = $ast->func_name;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        if ($pod_document) {
            return $self->_lower_pod_table_count( $ast, $line, $col ) if $name eq 'pod_blocks';
            return $self->_lower_pod_block_field( $ast, $line, $col ) if $name eq 'pod_block_field';
            return $self->_lower_pod_block_text( $ast, $line, $col )  if $name eq 'pod_block_text';
        }
        if ( $name eq 'pod_data' || $name eq 'WHY' || $name eq 'pod_for' ) {
            my $args    = $ast->args;
            my $literal = @$args == 1 && $args->[0]->isa('Brocken::Katsuro::AST::Expr::Const') && $args->[0]->type eq 'String';
            return $self->_lower_pod_read( $name, $ast, $line, $col )   if $pod_document && $literal;
            return $self->_lower_pod_lookup( $name, $ast, $line, $col ) if $pod_document && $pod_table_requested;

            # Preserve the old literal-only diagnostic when a Pod6 document exists but no table was requested.
            return $self->_lower_pod_read( $name, $ast, $line, $col ) if $pod_document && $name ne 'pod_for';
        }

        # File-backed handles use the fd-backed layer instead of an ordinary function call. The parser stamps these
        # nodes so a user-defined sub with the same name still resolves normally. `<$fh>` is always stamped, even if
        # `sub readline` exists, because it is operator syntax rather than a call.
        return $self->_lower_io_open( $ast, $line, $col )     if $ast->builtin_io && $name eq 'open';
        return $self->_lower_io_close( $ast, $line, $col )    if $ast->builtin_io && $name eq 'close';
        return $self->_lower_io_readline( $ast, $line, $col ) if $ast->builtin_io && $name eq 'readline';
        return $self->_lower_io_eof( $ast, $line, $col )      if $ast->builtin_io && $name eq 'eof';

        # An explicit bareword handle materialises its opaque singleton even when the write itself stays on the old
        # path. `STDOUT` keeps `puts` (and its trailing newline); `STDERR` uses the fd from the handle object. A file
        # handle expression (`print $fh ...`) goes through the same fd/writer selection as `STDERR`.
        if ( $name eq 'say' || $name eq 'print' ) {
            my $handle = $ast->handle // '';
            $self->_emit_handle_ptr( $handle, $line, $col )           if $handle eq 'STDOUT';
            return $self->_lower_io_print( $name, $ast, $line, $col ) if $handle eq 'STDERR' || $ast->handle_expr;
        }
        my $callee   = $functions->{$name};
        my $resolved = $name;
        if ( !$callee && defined $current_package && length $current_package ) {
            my $qualified = $current_package . '::' . $name;
            if ( my $f = $functions->{$qualified} ) { $callee = $f; $resolved = $qualified; }
        }
        unless ($callee) {
            if ( $name eq 'say' || $name eq 'print' ) {
                my $puts_name = $self->_puts_name;
                $callee = Brocken::Lindsay::IR::Function->new(
                    name => $puts_name,

                    # `puts` is C `int puts(const char *)`: a non-negative character count on success and EOF (-1) on
                    # failure. The declared type has to match that ABI so the result can be tested below.
                    return_type => Brocken::Lindsay::IR::Type::i32(),
                    params      => [ Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr() ) ]
                );
                $module->add_function($callee);
                $functions->{$name} = $callee;
            }
            elsif ( $name eq 'length' ) { return $self->_lower_str_length( $ast, $line, $col ) }
            elsif ( $name eq 'substr' ||
                $name eq 'index'   ||
                $name eq 'rindex'  ||
                $name eq 'lc'      ||
                $name eq 'uc'      ||
                $name eq 'lcfirst' ||
                $name eq 'ucfirst' ) {
                return $self->_lower_str_builtin( $name, $ast, $line, $col );
            }
            else {
                Carp::croak( "Undefined function '$name' at " . $self->_loc($ast) );
            }
        }

        # Wasm has no CRT to bind libc/libm to. The old `Brocken::libc(...)` intrinsic folded to a null pointer there,
        # which let the runtime's managed-arena and native-only paths fall back cleanly; typed Affix declarations have
        # to preserve that behaviour or their blockless externs become `unreachable` stubs in the Wasm module. Calls to
        # an explicitly named Wasm import are left alone -- this only covers the portable libc/libm helpers.
        if ( $target_is_wasm && $callee->is_foreign && ( $callee->foreign_library // '' ) =~ /\A(?:libc|libm)\z/ ) {
            my $type = $callee->return_type;
            return if $type->kind eq 'void';
            return Brocken::Lindsay::IR::Constant->new( type => $type, value => $type->kind eq 'float' ? 0.0 : 0 );
        }

        # `say`/`print` hand their argument to `puts(ptr)`, so a non-string value is stringified first: an int or float
        # would otherwise be passed straight through as a pointer and dereferenced (`say(42)` read address 42).
        my $list_ctx       = $_list_ctx;
        my $stringify_args = ( $resolved eq 'say' || $resolved eq 'print' );
        my $tuple_types    = $function_tuple_returns->{$resolved};
        my $ret_count      = $tuple_types ? scalar @$tuple_types : 0;
        my @args;
        my $callee_has_heap_base = $callee->params->@* && defined $callee->params->[0]->name && $callee->params->[0]->name eq '%__heap_base';
        my $is_foreign           = $callee->is_foreign                      ? 1 : 0;
        my $unbox_ptr            = ( $callee_has_heap_base || $is_foreign ) ? 1 : 0;

        if ($callee_has_heap_base) {
            my $hb = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
            push @args, $hb;
        }
        my $callee_has_want
            = $callee_has_heap_base && $callee->params->@* >= 2 && defined $callee->params->[1]->name && $callee->params->[1]->name eq '%__want';
        if ($callee_has_want) {
            my $want_val
                = defined $_want_override ?
                Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $_want_override ) :
                $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $symbols->{'__want'}, undef, $line, $col );
            push @args, $want_val;
        }
        my $param_idx = ( $callee_has_heap_base ? 1 : 0 ) + ( $callee_has_want ? 1 : 0 );
        my $defaults  = $param_defaults->{$resolved};
        my $shapes    = $param_ref_shapes->{$resolved};

        # Arity: an excess argument is a compile error rather than a silently ignored value. `say`/`print` are variadic
        # (they stringify and concatenate every argument), so they are exempt; every other named call is matched
        # one-to-one against the callee's user parameters (the hidden `%__heap_base`/`%__want` are not user arguments
        # and are excluded).
        my $hidden_prefix = ( $callee_has_heap_base ? 1 : 0 ) + ( $callee_has_want ? 1 : 0 );
        my $hidden_count  = $hidden_prefix + $ret_count;
        my $user_params   = $callee->params->@* - $hidden_count;
        my $user_limit    = $callee->params->@* - $ret_count;

        # A variadic callee (`sub f { ... }`) takes any number of arguments: they are boxed into one array it binds to
        # `@_`, so the fixed-arity checks below do not apply.
        my $is_variadic = $variadic_functions->{$resolved} ? 1 : 0;
        my $named_map   = $named_params->{$resolved};

        # A named-parameter callee receives its trailing hash literal as named arguments, not as one positional
        # argument, so the positional arity check would count it wrong; `_lower_named_args` validates it instead.
        if ( !$stringify_args && !$is_variadic && !$named_map && $ast->args->@* > $user_params ) {
            Carp::croak( "Too many arguments to '$name': $user_params expected, got " . $ast->args->@* . " at " . $self->_loc($ast) );
        }
        my @saved;
        if ($stringify_args) {

            # `say`/`print` are variadic: every argument is stringified and the pieces concatenated into the single
            # pointer `puts` takes, so `say('a', 'b')` prints "ab" rather than dropping every argument but the first.
            # `say()`/`print()` with no argument still prints one line, so an empty list becomes the empty string.
            push @args, $self->_concat_stringified( $ast->args, $ast, $line, $col );
        }
        elsif ($is_variadic) {

            # The arguments travel as the single hidden array the callee binds to `@_`; ownership of the array and of
            # every box it holds transfers to the callee, which releases them at its scope exit.
            push @args, $self->_build_args_array( $ast->args, $line, $col );
        }
        elsif ($named_map) {
            push @args, $self->_lower_named_args( $callee, $ast, $resolved, $hidden_prefix, $callee_has_heap_base ? 1 : 0, $user_params )->@*;
        }
        else {
            # A default for one omitted trailing argument may reference an earlier one, so each value that lands in a
            # parameter is bound to that parameter's name while the rest of the call is lowered. The bindings are
            # restored afterwards so they never leak into the caller's scope.
            for my $arg ( $ast->args->@* ) {
                my $val = $self->_lower_in_list_context($arg);
                my $di  = $param_idx - $hidden_prefix;
                $self->_shared_require_unmanaged( $arg, $val )
                    if $self->_is_shared_source_type( ( $function_param_types->{$resolved} // [] )->[$di] // '' );
                $self->_check_ref_arg_slot( $shapes, $di, $arg, $callee->params->[$param_idx], $resolved, $self->_loc($ast) );
                if ( $param_idx < $callee->params->@* ) {

                    # A user parameter whose Brocken type maps to `ptr` (`String`, a class, a raw `ptr`) wants the box's
                    # payload, so a dynamic argument is unboxed here; an `Any` parameter stays `dynamic` and keeps the box.
                    # `$callee_has_heap_base` is what separates a user function from a runtime helper (`length`'s `strlen`),
                    # which still receives the box it reads the header through.
                    $val = $self->maybe_convert_type( $val, $callee->params->[$param_idx]->type, $line, $col, $unbox_ptr );
                }
                push @args, $val;
                if ($defaults) {
                    my $di  = $param_idx - ( $callee_has_heap_base ? 1 : 0 ) - ( $callee_has_want ? 1 : 0 );
                    my $rec = $di < $defaults->@* ? $defaults->[$di] : undef;
                    if ($rec) {
                        push @saved, [ $rec->{name}, $symbols->{ $rec->{name} } ];
                        $symbols->{ $rec->{name} } = $val;
                    }
                }
                $param_idx++;
            }
        }

        # Omitted trailing parameters take their defaults in order. Filling stops at the first parameter without a
        # default: a required parameter cannot be skipped so that a later one can be provided. A named-parameter call
        # has already filled every slot (defaults included) in `_lower_named_args`.
        if ( $defaults && !$named_map ) {
            my $base = $hidden_prefix;
            while ( $param_idx < $user_limit ) {
                my $di  = $param_idx - $base;
                my $rec = $di < $defaults->@* ? $defaults->[$di] : undef;
                last unless $rec && defined $rec->{default};
                my $val = $self->lower_expression( $rec->{default} );
                $val = $self->maybe_convert_type( $val, $callee->params->[$param_idx]->type, $line, $col, $unbox_ptr );
                push @args,  $val;
                push @saved, [ $rec->{name}, $symbols->{ $rec->{name} } ];
                $symbols->{ $rec->{name} } = $val;
                $param_idx++;
            }
        }

        # ... and a required parameter left unfilled is the other half of the same check: the call site must supply every
        # argument that has no default, rather than leaving the callee to read an uninitialised slot. The arguments are
        # still lowered before this runs, so a bad argument is reported first and an arity error never hides one.
        if ( !$stringify_args && !$is_variadic && !$named_map && $param_idx < $user_limit ) {
            my $missing = $param_idx - $hidden_prefix + 1;    # 1-based index of the first unfilled user parameter
            Carp::croak( "Missing required argument $missing of '$name' (its parameter has no default) at " . $self->_loc($ast) );
        }
        my $tuple_slots = $tuple_types ? $self->_build_tuple_return_slots( $tuple_types, $line, $col ) : undef;
        push @args, @$tuple_slots if $tuple_slots;
        $symbols->{ $_->[0] } = $_->[1] for @saved;
        $self->_emit_cancel_check( $line, $col );
        $self->_emit_fuel_check( $line, $col );
        $self->_emit_cap_check( $Brocken::CAP_FFI // 16, $line, $col ) if $is_foreign;
        my $call = $builder->build_call( $callee, \@args, undef, $line, $col );

        # A tuple call has no single IR result: in list context its hidden slots become a tag-7 list for the usual
        # destructuring paths (`my ($a, $b) = f()`, `for (f())`, ...). In scalar context there is no sensible value to
        # hand back, so fail clearly instead of leaking a list pointer into an expression that expects a scalar.
        if ($tuple_types) {
            Carp::croak( "A call to '$name' returns a tuple and must be used in list context at " . $self->_loc($ast) ) unless $list_ctx;
            return $self->_tuple_slots_to_list_ptr( $tuple_types, $tuple_slots, $line, $col );
        }

        # `say`/`print` return true on success and false on a write error, as Perl's do. `puts` reports success as a
        # non-negative count and failure as EOF, so the call's result is compared against zero to yield the bool.
        if ($stringify_args) {
            my $zero = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i32(), value => 0 );
            return $builder->build_icmp( 'sge', $call, $zero, undef, $line, $col );
        }
        return $call;
    }

    method _lower_str_length( $ast, $line, $col ) {
        Carp::croak( "length expects 1 argument at " . $self->_loc($ast) ) unless $ast->args->@* == 1;
        my $raw = $self->lower_expression( $ast->args->[0] );
        my $s   = $self->_stringify_value( $raw, $ast, $line, $col );
        my $fn  = $self->_reflect_runtime( 'str_len', $ast, $line, $col );
        $self->_emit_fuel_check( $line, $col );
        my $res = $builder->build_call( $fn, [$s], undef, $line, $col );
        $self->_release_owned_call_temp( $raw, $line, $col );
        return $res;
    }

    method _lower_str_builtin( $name, $ast, $line, $col ) {
        my @args = $ast->args->@*;
        my $hb
            = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col ) :
            undef;
        if ( $name eq 'lc' || $name eq 'uc' || $name eq 'lcfirst' || $name eq 'ucfirst' ) {
            Carp::croak( "$name expects 1 argument at " . $self->_loc($ast) )   unless @args == 1;
            Carp::croak( "$name requires __heap_base at " . $self->_loc($ast) ) unless $hb;
            my $raw = $self->lower_expression( $args[0] );
            my $s   = $self->_stringify_value( $raw, $ast, $line, $col );
            my $fn  = $self->_reflect_runtime( 'str_' . $name, $ast, $line, $col );
            $self->_emit_fuel_check( $line, $col );
            my $res = $builder->build_call( $fn, [ $hb, $s ], undef, $line, $col );
            $self->_release_owned_call_temp( $raw, $line, $col );
            return $res;
        }
        if ( $name eq 'substr' ) {
            Carp::croak( "substr expects 2 or 3 arguments at " . $self->_loc($ast) ) unless @args == 2 || @args == 3;
            Carp::croak( "substr requires __heap_base at " . $self->_loc($ast) )     unless $hb;
            my $raw_s   = $self->lower_expression( $args[0] );
            my $s       = $self->_stringify_value( $raw_s, $ast, $line, $col );
            my $raw_off = $self->lower_expression( $args[1] );
            my $off     = $self->maybe_convert_type( $raw_off, Brocken::Lindsay::IR::Type::i64(), $line, $col );
            my $res;
            $self->_emit_fuel_check( $line, $col );

            if ( @args == 2 ) {
                my $fn = $self->_reflect_runtime( 'str_substr_rest', $ast, $line, $col );
                $res = $builder->build_call( $fn, [ $hb, $s, $off ], undef, $line, $col );
            }
            else {
                my $raw_len = $self->lower_expression( $args[2] );
                my $len     = $self->maybe_convert_type( $raw_len, Brocken::Lindsay::IR::Type::i64(), $line, $col );
                my $fn      = $self->_reflect_runtime( 'str_substr', $ast, $line, $col );
                $res = $builder->build_call( $fn, [ $hb, $s, $off, $len ], undef, $line, $col );
                $self->_release_owned_call_temp( $raw_len, $line, $col );
            }
            $self->_release_owned_call_temp( $raw_off, $line, $col );
            $self->_release_owned_call_temp( $raw_s,   $line, $col );
            return $res;
        }
        if ( $name eq 'index' || $name eq 'rindex' ) {
            Carp::croak( "$name expects 2 or 3 arguments at " . $self->_loc($ast) ) unless @args == 2 || @args == 3;
            my $raw_h = $self->lower_expression( $args[0] );
            my $h     = $self->_stringify_value( $raw_h, $ast, $line, $col );
            my $raw_n = $self->lower_expression( $args[1] );
            my $n     = $self->_stringify_value( $raw_n, $ast, $line, $col );
            my $res;
            $self->_emit_fuel_check( $line, $col );
            if ( @args == 2 ) {
                my $fn = $self->_reflect_runtime( $name eq 'index' ? 'str_index' : 'str_rindex_end', $ast, $line, $col );
                my @call_args
                    = $name eq 'index' ? ( $h, $n, Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 ) ) :
                    ( $h, $n );
                $res = $builder->build_call( $fn, \@call_args, undef, $line, $col );
            }
            else {
                my $raw_pos = $self->lower_expression( $args[2] );
                my $pos     = $self->maybe_convert_type( $raw_pos, Brocken::Lindsay::IR::Type::i64(), $line, $col );
                my $fn      = $self->_reflect_runtime( 'str_' . $name, $ast, $line, $col );
                $res = $builder->build_call( $fn, [ $h, $n, $pos ], undef, $line, $col );
                $self->_release_owned_call_temp( $raw_pos, $line, $col );
            }
            $self->_release_owned_call_temp( $raw_n, $line, $col );
            $self->_release_owned_call_temp( $raw_h, $line, $col );
            return $res;
        }
        Carp::croak( "Unknown string builtin '$name' at " . $self->_loc($ast) );
    }

    # Build the hidden class whose managed instance is the fiber handle. Its first field sits at offset 8 -- the same
    # slot a boxed pointer uses -- and holds the raw FCB, so the intrinsics can read it with one payload load. The
    # field is a plain `ptr`, deliberately outside the GC's owned-field table: the collector must never decref an
    # FCB. DESTROY reconstructs the allocation base by subtracting the fixed 64 KiB stack; putting the release here
    # (rather than only in the reclaim thunk) also covers fibers collected as cycles. On OpenBSD the block came from
    # mmap(MAP_STACK), so the release is munmap with the page-rounded length; elsewhere it is a plain free.
    method _build_fiber_record_class() {
        my $fcb   = Brocken::Katsuro::AST::Expr::Var->new( sigil => '$', name => 'fcb' );
        my $block = Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
            name => 'ptr_sub',
            args => [ $fcb, Brocken::Katsuro::AST::Expr::Const->new( value => FIBER_STACK_SIZE(), type => 'Int' ) ]
        );
        my $release;
        if ( $target_platform && $target_platform->is_openbsd ) {
            $release = Brocken::Katsuro::AST::Expr::Call->new(
                func_name => 'Brocken::Runtime::ffi_munmap',
                args      => [ $block, Brocken::Katsuro::AST::Expr::Const->new( value => FIBER_BLOCK_UNMAP_SIZE(), type => 'Int' ) ]
            );
        }
        else {
            $release = Brocken::Katsuro::AST::Expr::Call->new( func_name => 'Brocken::Runtime::ffi_free', args => [$block] );
        }
        my $destroy = Brocken::Katsuro::AST::Stmt::Adjust->new( body => Brocken::Katsuro::AST::Stmt::Block->new( statements => [$release] ) );
        my $field   = Brocken::Katsuro::AST::Stmt::FieldDecl->new( type => 'ptr', name => 'fcb' );
        return Brocken::Katsuro::AST::Stmt::ClassDecl->new( name => '__BrockenFiberRecord', fields => [$field], destroys => [$destroy] );
    }

    # The anonymous-sub expression behind `fiber_create`, accepting both `sub { ... }` and `\(sub { ... })`.
    method _fiber_body_anon($expr) {
        return $expr          if $expr->isa('Brocken::Katsuro::AST::Expr::AnonSub');
        return $expr->operand if $expr->isa('Brocken::Katsuro::AST::Expr::Ref') && $expr->operand->isa('Brocken::Katsuro::AST::Expr::AnonSub');
        return undef;
    }

    method _fiber_require_native($ast) {
        return unless $target_is_wasm;
        Carp::croak( "Fibers are not supported on Wasm targets at " . $self->_loc($ast) );
    }

    # Build a static fiber entry for an inline anonymous sub. The wrapper carries the hidden closure ABI so the
    # backend can seed its fixed arguments in the FCB, calls the hoisted body, then hands that result to the parent
    # and loops yielding undef. `FiberReturn` marks the FCB done before the first switch, which is what `fiber_await`
    # observes.
    method _lower_fiber_create($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_fiber_require_native($ast);
        my $arg_ast = $ast->args;
        Carp::croak( "Brocken::fiber_create expects one anonymous sub at " . $self->_loc($ast) ) unless $arg_ast->@* == 1;
        my $anon = $self->_fiber_body_anon( $arg_ast->[0] );
        Carp::croak( "Brocken::fiber_create expects an inline 'sub { ... }' body at " . $self->_loc($ast) ) unless $anon;
        Carp::croak( "Captured variables in a fiber body are not supported yet at " . $self->_loc($ast) ) if @{ $anon->captures // [] };
        Carp::croak( "Fiber body parameters are not supported yet at " . $self->_loc($ast) )              if @{ $anon->params   // [] };
        my $hidden = $anon->hidden_name;
        Carp::croak( "Fiber body was not hoisted at " . $self->_loc($ast) ) unless defined $hidden;
        my $callee = $functions->{$hidden};
        Carp::croak( "Unknown fiber body '$hidden' at " . $self->_loc($ast) ) unless $callee;
        my $wrapper_name = '__fiber_' . $fiber_wrapper_id++;
        my $ptr          = Brocken::Lindsay::IR::Type::ptr();
        my $i64          = Brocken::Lindsay::IR::Type::i64();
        my $dyn          = Brocken::Lindsay::IR::Type::dynamic();
        my @params       = (
            Brocken::Lindsay::IR::Value->new( type => $ptr, name => '%__heap_base' ),
            Brocken::Lindsay::IR::Value->new( type => $i64, name => '%__want' ),
            Brocken::Lindsay::IR::Value->new( type => $ptr, name => '%__env' )
        );
        my $wrapper = Brocken::Lindsay::IR::Function->new( name => $wrapper_name, return_type => $dyn, params => \@params );
        $module->add_function($wrapper);
        $functions->{$wrapper_name} = $wrapper;
        my $wb    = Brocken::Lindsay::IR::Builder->new();
        my $entry = $wrapper->append_block('entry');
        $wb->position_at_end($entry);
        my ( $hb, $want, $env ) = $wrapper->params->@*;
        my $result = $wb->build_call( $callee, [ $hb, $want, $env ], undef, $line, $col );
        $wb->build_incref( $result, $line, $col, $hb ) unless $returns_owned->{$hidden};
        $wb->build_fiber_return( $result, '%fiber.return', $line, $col );
        my $done_block = $wrapper->append_block('fiber.done');
        $wb->build_br( $done_block, $line, $col );
        $wb->position_at_end($done_block);
        my $undef = Brocken::Lindsay::IR::Constant->new( type => $dyn, value => 0 );
        $wb->build_fiber_yield( $undef, '%fiber.done.yield', $line, $col );
        $wb->build_br( $done_block, $line, $col );
        my $fcb
            = $builder->build_fiber_create( $wrapper,
            [ Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 ), Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 ) ],
            undef, $line, $col );

        # The backend hands back the raw FCB. Box it exactly as before, then retag the 16-byte box as an instance of
        # the hidden class: the payload slot at +8 is the class's only field and still holds the FCB. GC and refcount
        # release therefore see a real class instance with a destructor, while `fiber_call`/`fiber_await` keep using
        # the same single payload load as before.
        my $cd          = $classes->{'__BrockenFiberRecord'} or Carp::croak( "Fiber record class was not registered at " . $self->_loc($ast) );
        my $hb_sym      = $symbols->{'__heap_base'}          or Carp::croak( "Fiber create needs a heap base at " . $self->_loc($ast) );
        my $heap_base   = $builder->build_load( $ptr, $hb_sym, undef, $line, $col );
        my $handle      = $builder->build_box( $fcb, undef, $line, $col, $heap_base );
        my $class_id    = $cd->{id} // 0;
        my $has_dynamic = scalar grep { $self->_field_is_owned_ref($_) } $cd->{fields}->@*;
        my $gc_flags    = $has_dynamic ? 0 : 4;
        my $header_val  = 1 | ( $gc_flags << 16 ) | ( 4 << 24 ) | ( $class_id << 32 );
        $builder->build_store( Brocken::Lindsay::IR::Constant->new( type => $i64, value => $header_val ), $handle, $line, $col );
        return $handle;
    }

    # A suspended fiber keeps its stack while other fibers run, so v1 forbids suspending inside any scope that owns a
    # platform synchronization resource. The lock message stays byte-identical for existing callers; once and permit
    # get their own diagnostics so a failing program names the scope that actually blocks resumption.
    method _fiber_require_no_blocking( $op, $ast ) {
        Carp::croak( "$op cannot suspend while a mutex or rwlock lock is active at " . $self->_loc($ast) ) if $_active_lock_depth > 0;
        Carp::croak( "$op cannot suspend while a once initialization is active at " . $self->_loc($ast) )  if $_once_blocking_depth > 0;
        Carp::croak( "$op cannot suspend while a semaphore permit is active at " . $self->_loc($ast) )     if $_permit_blocking_depth > 0;
        return;
    }

    method _lower_fiber_call( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_fiber_require_no_blocking( 'fiber_call', $ast );
        $self->_fiber_require_native($ast);
        Carp::croak( "Brocken::fiber_call expects a fiber and a value at " . $self->_loc($ast) ) unless @$args == 2;

        # A handle is a managed record whose first field is the raw FCB. An `Any` handle therefore needs one payload
        # load; a `ptr` slot already holds that FCB because assigning the handle to one unboxing-loads it.
        my $fiber = $self->maybe_convert_type( $args->[0], Brocken::Lindsay::IR::Type::ptr(), $line, $col, 1 );
        my $value = $self->_box_owned_value( $args->[1], $line, $col );
        return $builder->build_fiber_transfer( $fiber, $value, undef, $line, $col );
    }

    method _lower_fiber_yield( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_fiber_require_no_blocking( 'fiber_yield', $ast );
        $self->_fiber_require_native($ast);
        Carp::croak( "Brocken::fiber_yield expects one value at " . $self->_loc($ast) ) unless @$args == 1;
        my $value = $self->_box_owned_value( $args->[0], $line, $col );
        return $builder->build_fiber_yield( $value, undef, $line, $col );
    }

    method _lower_fiber_await( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_fiber_require_no_blocking( 'fiber_await', $ast );
        $self->_fiber_require_native($ast);
        Carp::croak( "Brocken::fiber_await expects one fiber at " . $self->_loc($ast) ) unless @$args == 1;
        my $fiber        = $self->maybe_convert_type( $args->[0], Brocken::Lindsay::IR::Type::ptr(), $line, $col, 1 );
        my $undef        = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::dynamic(), value => 0 );
        my $resume_block = $current_func->append_block( $self->unique_block_name('fiber.await.resume') );
        my $check_block  = $current_func->append_block( $self->unique_block_name('fiber.await.check') );
        my $done_block   = $current_func->append_block( $self->unique_block_name('fiber.await.done') );
        $builder->build_br( $resume_block, $line, $col );
        $builder->position_at_end($resume_block);
        my $value = $builder->build_fiber_transfer( $fiber, $undef, undef, $line, $col );
        $builder->build_br( $check_block, $line, $col );
        $builder->position_at_end($check_block);
        my $done = $builder->build_fiber_done( $fiber, undef, $line, $col );
        $builder->build_cond_br( $done, $done_block, $resume_block, $line, $col );
        $builder->position_at_end($done_block);
        $current_block = $done_block;
        return $value;
    }

    method _isolate_require_native($ast) {
        return unless $target_is_wasm;
        Carp::croak( "Isolates are not supported on Wasm targets at " . $self->_loc($ast) );
    }

    # The source-domain type of an isolate argument. Keeping this separate from the lowered IR type lets inline worker
    # captures reject an ordinary pointer even though it has the same machine shape as a typed chan handle.
    method _isolate_source_type($ast) {
        return 'chan'
            if $ast->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && ( $ast->name eq 'chan_create' || $ast->name eq 'chan_create_shared' );
        return $source_types->{ $ast->name } if $ast->isa('Brocken::Katsuro::AST::Expr::Var');
        return undef;
    }

    # Isolate workers use the raw native ABI: slot 0 is the isolate ICB (which doubles as the hidden %__heap_base of a
    # compiled Brocken sub) and user operands follow from slot 1. A source-defined worker also carries the ordinary
    # hidden %__want, so synthesize a static wrapper that drops it and forwards only the user arguments. This keeps
    # the worker's own source-level signature intact while matching the existing Jenny trampoline.
    method _lower_isolate_create($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_isolate_require_native($ast);
        my $arg_asts = $ast->args;
        Carp::croak( "Brocken::isolate_create expects a sub name and up to 5 arguments at " . $self->_loc($ast) )
            unless $arg_asts->@* >= 1 && $arg_asts->@* <= 6;
        my $name_ast = $arg_asts->[0];
        my $name;
        my $worker_label;
        my $inline_worker = 0;

        if ( $name_ast->isa('Brocken::Katsuro::AST::Expr::AnonSub') ) {
            my $meta = $worker_bodies->{ refaddr($name_ast) } or Carp::croak( "Inline isolate worker was not hoisted at " . $self->_loc($name_ast) );
            $name = $name_ast->hidden_name;
            Carp::croak( "Inline isolate worker was not hoisted at " . $self->_loc($name_ast) ) unless defined $name && length $name;
            $worker_label  = 'inline isolate worker';
            $inline_worker = 1;
        }
        elsif ( $name_ast->isa('Brocken::Katsuro::AST::Expr::Ident') ) {
            $name = $name_ast->name;
        }
        elsif ( $name_ast->isa('Brocken::Katsuro::AST::Expr::Call') && !$name_ast->args->@* ) {

            # A known sub followed by `,` parses as a zero-argument parenless call. Here that is the sub name, not an
            # invocation whose result becomes the worker.
            $name = $name_ast->func_name;
        }
        elsif ( $name_ast->isa('Brocken::Katsuro::AST::Expr::Const') && $name_ast->type eq 'String' ) {
            $name = $name_ast->value;
        }
        else {
            Carp::croak( "First argument to Brocken::isolate_create must be a sub name at " . $self->_loc($ast) );
        }
        $worker_label //= "Isolate worker '$name'";
        my $unknown_label = $inline_worker ? $worker_label : "isolate worker '$name'";
        my $callee        = $self->_resolve_callee_function($name);
        Carp::croak( "Unknown $unknown_label at " . $self->_loc($ast) ) unless $callee;
        my ( @args, @arg_srcs );
        for my $i ( 1 .. $#$arg_asts ) {
            push @args,     $self->lower_expression( $arg_asts->[$i] );
            push @arg_srcs, $self->_isolate_source_type( $arg_asts->[$i] );
        }
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        for my $i ( 0 .. $#args ) {
            my $arg        = $args[$i];
            my $ty         = $arg->type;
            my $is_integer = $ty && $ty->kind eq 'int' && $ty->bits <= 64;
            my $is_channel = $ty && $ty->kind eq 'ptr' && $ty->bits <= 64;
            Carp::croak( "Isolate arguments must be 64-bit-or-narrow integer scalars or typed chan handles at " . $self->_loc($ast) )
                unless $is_integer || $is_channel;
            if ($inline_worker) {
                my $src         = $arg_srcs[$i];
                my $src_integer = defined $src && $TYPE_MAP{$src} && $TYPE_MAP{$src}->kind eq 'int' && $TYPE_MAP{$src}->bits <= 64;
                Carp::croak( "Isolate capture $i must be a narrow integer scalar or typed chan handle at " . $self->_loc($ast) )
                    unless defined $src && ( $src eq 'chan' || $src_integer );
            }
        }
        my @params = ( Brocken::Lindsay::IR::Value->new( type => $ptr, name => '%__icb' ) );
        for my $i ( 0 .. $#args ) {
            push @params, Brocken::Lindsay::IR::Value->new( type => $args[$i]->type, name => '%arg' . $i );
        }
        my $wrapper_name = '__isolate_' . $isolate_wrapper_id++;
        my $wrapper      = Brocken::Lindsay::IR::Function->new( name => $wrapper_name, return_type => $i64, params => \@params );
        $module->add_function($wrapper);
        $functions->{$wrapper_name} = $wrapper;
        my @callee_params = $callee->params->@*;
        my @call_args;
        if ( @callee_params && $callee_params[0]->name eq '%__heap_base' ) {
            push @call_args, $params[0];
            shift @callee_params;
            if ( @callee_params && $callee_params[0]->name eq '%__want' ) {
                push @call_args, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 );
                shift @callee_params;
            }
            for my $p (@callee_params) {
                Carp::croak( "$worker_label must not be variadic, closure-based, or tuple-returning at " . $self->_loc($ast) )
                    if $p->name eq '%__args' || $p->name eq '%__env' || $p->name =~ /^%__ret\d+$/;
            }
        }
        Carp::croak( "$worker_label expects " . scalar(@callee_params) . " argument(s), got " . scalar(@args) . " at " . $self->_loc($ast) )
            unless @callee_params == @args;
        my $wb    = Brocken::Lindsay::IR::Builder->new();
        my $entry = $wrapper->append_block('entry');
        $wb->position_at_end($entry);

        # Forward the wrapper's own parameters, never the parent function's lowered argument values. The latter are
        # instructions defined in the caller's block; emitting them here left the wrapper referring to an undefined
        # register, so a channel handle (or any variable-backed argument) arrived as arbitrary bits in the worker.
        for my $i ( 0 .. $#args ) {
            my $src    = $params[ $i + 1 ];
            my $dst    = $callee_params[$i];
            my $src_ty = $src->type;
            my $dst_ty = $dst->type;
            if ( $src_ty->kind eq $dst_ty->kind && $src_ty->bits == $dst_ty->bits ) {
                push @call_args, $src;
                next;
            }

            # Pointers and 64-bit integers share the machine ABI on every target here; the bits move verbatim.
            if ( $src_ty->bits == 64 &&
                $dst_ty->bits == 64 &&
                ( ( $src_ty->kind eq 'ptr' && $dst_ty->kind eq 'int' ) || ( $src_ty->kind eq 'int' && $dst_ty->kind eq 'ptr' ) ) ) {
                push @call_args, $src;
                next;
            }
            if ( $src_ty->kind eq 'int' && $dst_ty->kind eq 'int' ) {
                if ( $src_ty->bits < $dst_ty->bits ) {
                    my $wide = ( $src_ty->is_signed && $src_ty->bits > 1 ) ? $wb->build_sext( $src, $dst_ty, undef, $line, $col ) :
                        $wb->build_zext( $src, $dst_ty, undef, $line, $col );
                    push @call_args, $wide;
                    next;
                }
                if ( $src_ty->bits > $dst_ty->bits ) {
                    my $mask     = ( 1 << $dst_ty->bits ) - 1;
                    my $mask_val = Brocken::Lindsay::IR::Constant->new( type => $src_ty, value => $mask );
                    push @call_args, $wb->build_and( $src, $mask_val, undef, $line, $col, $dst_ty );
                    next;
                }
            }
            Carp::croak(
                "Isolate argument $i cannot be converted from " . $src_ty->as_string . " to " . $dst_ty->as_string . " at " . $self->_loc($ast) );
        }

        # The private arena arrives zeroed. A compiled Brocken worker starts with fuel/capability checks against its
        # heap base, so seed the same policy words the main entry uses before entering it; otherwise the worker's first
        # check sees zero fuel and returns 0 without running the body.
        for my $policy (
            [ Brocken::ICB::FUEL(), $fuel ], [ Brocken::ICB::MEMORY_LIMIT(), $mem_limit ],

            # A share-nothing isolate never inherits any shared capability: no threads, no shared handles, no atomics.
            [ Brocken::ICB::CAPABILITIES(), $capabilities & ~$Brocken::CAP_SHARED_CAPABILITIES ]
        ) {
            my ( $offset, $value ) = $policy->@*;
            my $addr = $wb->build_add( $params[0], Brocken::Lindsay::IR::Constant->new( type => $i64, value => $offset ) );
            $wb->build_store( Brocken::Lindsay::IR::Constant->new( type => $i64, value => $value ), $addr );
        }
        my $result   = $wb->build_call( $callee, \@call_args, undef, $line, $col );
        my $ret_type = $callee->return_type // Brocken::Lindsay::IR::Type::void();
        my $ret;
        if ( $ret_type->kind eq 'void' ) {
            $ret = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 );
        }
        elsif ( $ret_type->kind eq 'int' && $ret_type->bits <= 64 ) {
            if ( $ret_type->bits == 64 ) {
                $ret = $result;
            }
            else {
                $ret = $result->type->is_signed ? $wb->build_sext( $result, $i64, undef, $line, $col ) :
                    $wb->build_zext( $result, $i64, undef, $line, $col );
            }
        }
        else {
            Carp::croak( "$worker_label must return an integer scalar compatible with i64 at " . $self->_loc($ast) );
        }
        $wb->build_ret($ret);
        return $builder->build_isolate_create( $wrapper, \@args, undef, $line, $col );
    }

    method _lower_isolate_join( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_isolate_require_native($ast);
        Carp::croak( "Brocken::isolate_join expects one isolate handle at " . $self->_loc($ast) ) unless @$args == 1;
        my $handle = $self->maybe_convert_type( $args->[0], Brocken::Lindsay::IR::Type::i64(), $line, $col, 1 );
        return $builder->build_isolate_join( $handle, undef, $line, $col );
    }

    # v1 forbids shared cycles. A typed `shared` slot is a raw pointer to process-owned storage or an immediate scalar
    # cell, never a Brocken box, class instance, aggregate, or closure. All of those lower to plain pointer bits, so the
    # ownership decision has to be made here from the AST and the source-type metadata before the value is stored.
    method _shared_value_is_managed( $ast, $value ) {
        return 1 if defined $value && $value->type && $value->type->kind eq 'dynamic';
        return 0 unless defined $ast && ref $ast;
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::Paren') ) {
            return $self->_shared_value_is_managed( $ast->expr, $value );
        }
        return 1
            if $ast->isa('Brocken::Katsuro::AST::Expr::AnonSub') ||
            $ast->isa('Brocken::Katsuro::AST::Expr::Ref')        ||
            $ast->isa('Brocken::Katsuro::AST::Expr::List')       ||
            $ast->isa('Brocken::Katsuro::AST::Expr::ListOp')     ||
            $ast->isa('Brocken::Katsuro::AST::Expr::Hash')       ||
            $ast->isa('Brocken::Katsuro::AST::Expr::ArrayIndex') ||
            $ast->isa('Brocken::Katsuro::AST::Expr::ArraySlice') ||
            $ast->isa('Brocken::Katsuro::AST::Expr::HashIndex')  ||
            $ast->isa('Brocken::Katsuro::AST::Expr::HashSlice')  ||
            $ast->isa('Brocken::Katsuro::AST::Expr::FieldAccess');
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            my $name = $ast->name;
            return 1 if $ast->sigil ne '$';
            return 1 if $var_class->{$name} || $needs_rc->{$name} || $ref_info->{$name} || $hash_var->{$name};
            my $src = $source_types->{$name};
            return 0 unless defined $src;
            return 1 if $src eq 'Any' || $src eq 'String';
            return 1 if $self->is_class_type_name($src);
            return 0;
        }
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') ) {
            return 1 if $ast->name eq 'fiber_create' || $ast->name eq 'thread_join_result';
            return 0;
        }
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::MethodCall') ) {
            my $class = eval { $self->_expr_class($ast) };
            return 1 if defined $class        && $classes->{$class};
            return 1 if $ast->method eq 'new' && $ast->obj->isa('Brocken::Katsuro::AST::Expr::Ident');
            return 0;
        }
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::Call') ) {
            my $name = $ast->func_name;
            my $full
                = exists $function_return_class->{$name} ? $name :
                ( defined $current_package &&
                    exists $function_return_class->{ $current_package . '::' . $name } ? $current_package . '::' . $name : undef );
            my $class = defined $full ? $function_return_class->{$full} : undef;
            return 1 if defined $class && $classes->{$class};
            return 0;
        }
        return 0;
    }

    method _shared_require_unmanaged( $ast, $value ) {
        Carp::croak( "Brocken::shared storage cannot hold a managed box, object, or aggregate at " . $self->_loc($ast) )
            if $self->_shared_value_is_managed( $ast, $value );
        return $value;
    }

    method _thread_require_feature( $name, $ast ) {
        Carp::croak( "Brocken::$name requires use feature 'brocken_shared_threads' at " . $self->_loc($ast) )
            unless $features->{'brocken_shared_threads'};
        return;
    }

    method _thread_require_native($ast) {
        Carp::croak( "Shared-memory threads are not supported on Wasm targets at " . $self->_loc($ast) ) if $target_is_wasm;
        return;
    }

    method _thread_source_type($ast) {
        return 'thread'                      if $ast->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && $ast->name eq 'thread_create';
        return $source_types->{ $ast->name } if $ast->isa('Brocken::Katsuro::AST::Expr::Var');
        return undef;
    }

    # Consumption is a source-level property of a typed handle. A variable's alloca (or captured cell) is the stable
    # identity across separate uses; a direct `thread_create(...)` result has no storage, so its lowered IR value is the
    # identity. The set records the consuming source node, not just a boolean, because a synthesized finally body is
    # lowered on both its cleanup and normal-exit paths and must not reject its own second lowering. Typed copies share
    # one handle, so aliases are resolved transitively before checking or recording consumption.
    method _thread_handle_key( $ast, $lowered ) {
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::Var') && defined $symbols->{ $ast->name } ) {
            return refaddr( $symbols->{ $ast->name } );
        }
        return refaddr($lowered);
    }

    method _thread_handle_keys($key) {
        my %keys  = ( $key => 1 );
        my @queue = ($key);
        while (@queue) {
            my $current = shift @queue;
            for my $alias ( keys %{ $_thread_aliases->{$current} // {} } ) {
                push @queue, $alias unless $keys{$alias}++;
            }
        }
        return keys %keys;
    }

    method _thread_clear_alias_group($key) {
        for my $other ( keys %{ $_thread_aliases->{$key} // {} } ) {
            delete $_thread_aliases->{$other}{$key};
            delete $_thread_aliases->{$other} unless %{ $_thread_aliases->{$other} };
        }
        delete $_thread_aliases->{$key};
        return;
    }

    method _thread_alias_handles( $target_key, $source_key ) {
        return if !defined $source_key || $source_key == $target_key;
        $self->_thread_clear_alias_group($target_key);
        my %group = ( $source_key => 1, $target_key => 1 );
        for my $member ( $self->_thread_handle_keys($source_key) ) {
            $group{$member} = 1;
        }
        for my $key ( keys %group ) {
            $_thread_aliases->{$key} = { map { $_ != $key ? ( $_ => 1 ) : () } keys %group };
        }
        return;
    }

    method _thread_state_snapshot() {
        my %consumers;
        for my $key ( keys %$_thread_consumers ) {
            $consumers{$key} = { %{ $_thread_consumers->{$key} } };
        }
        my %aliases;
        for my $key ( keys %$_thread_aliases ) {
            $aliases{$key} = { %{ $_thread_aliases->{$key} } };
        }
        return { consumers => \%consumers, aliases => \%aliases };
    }

    method _thread_state_restore($snapshot) {
        $_thread_consumers = {};
        for my $key ( keys %{ $snapshot->{consumers} } ) {
            $_thread_consumers->{$key} = { %{ $snapshot->{consumers}{$key} } };
        }
        $_thread_aliases = {};
        for my $key ( keys %{ $snapshot->{aliases} } ) {
            $_thread_aliases->{$key} = { %{ $snapshot->{aliases}{$key} } };
        }
        return;
    }

    method _thread_state_merge( $into, $from ) {
        for my $key ( keys %{ $from->{consumers} } ) {
            $into->{consumers}{$key} //= {};
            for my $consumer ( keys %{ $from->{consumers}{$key} } ) {
                $into->{consumers}{$key}{$consumer} = $from->{consumers}{$key}{$consumer};
            }
        }
        for my $key ( keys %{ $from->{aliases} } ) {
            $into->{aliases}{$key} //= {};
            for my $alias ( keys %{ $from->{aliases}{$key} } ) {
                $into->{aliases}{$key}{$alias} = 1;
            }
        }
        return;
    }

    method _thread_require_unconsumed( $ast, $key, $op ) {
        my $self_consumer = refaddr($ast);
        for my $handle_key ( $self->_thread_handle_keys($key) ) {
            for my $consumer ( keys %{ $_thread_consumers->{$handle_key} // {} } ) {
                next if $consumer == $self_consumer;
                Carp::croak( "Brocken::$op expects an unconsumed thread handle at " . $self->_loc($ast) );
            }
        }
        return;
    }

    method _thread_note_consumed( $ast, $lowered, $op ) {
        my $key      = $self->_thread_handle_key( $ast, $lowered );
        my $consumer = refaddr($ast);
        for my $handle_key ( $self->_thread_handle_keys($key) ) {
            $_thread_consumers->{$handle_key}{$consumer} = $op;
        }
        return;
    }

    method _thread_require_handle( $ast, $lowered, $op, $consume = 0 ) {
        my $src = $self->_thread_source_type($ast);
        Carp::croak( "Brocken::$op expects a typed thread handle at " . $self->_loc($ast) ) unless defined $src && $src eq 'thread';
        my $key = $self->_thread_handle_key( $ast, $lowered );
        $self->_thread_require_unconsumed( $ast, $key, $op );
        $self->_thread_note_consumed( $ast, $lowered, $op ) if $consume;
        return $self->maybe_convert_type( $lowered, Brocken::Lindsay::IR::Type::ptr(), $ast->line, $ast->col, 1 );
    }

    # Mutexes use the same source-type discipline as thread handles: a pointer-shaped IR value is not enough, because
    # an untyped `ptr` or a `shared` cell must not be passed to the synchronization intrinsics. The map below carries
    # typing across the synthesized release statement a `lock` installs in its hidden `finally`.
    method _mutex_source_type($ast) {
        return 'mutex' if $ast->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && $ast->name eq 'mutex_create';
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::LoweredValue') ) {
            return 'mutex' if $_mutex_lowered_handles->{ refaddr( $ast->value ) };
            return undef;
        }
        return $source_types->{ $ast->name } if $ast->isa('Brocken::Katsuro::AST::Expr::Var');
        return undef;
    }

    method _mutex_require_handle( $ast, $lowered, $op ) {
        my $src = $self->_mutex_source_type($ast);
        Carp::croak( "Brocken::$op expects a typed mutex handle at " . $self->_loc($ast) ) unless defined $src && $src eq 'mutex';
        return $self->maybe_convert_type( $lowered, Brocken::Lindsay::IR::Type::ptr(), $ast->line, $ast->col, 1 );
    }

    method _mutex_require_feature( $name, $ast ) {
        Carp::croak( "Brocken::$name requires use feature 'brocken_shared_threads' at " . $self->_loc($ast) )
            unless $features->{'brocken_shared_threads'};
        return;
    }

    method _lower_mutex_create($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_mutex_require_feature( 'mutex_create', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::mutex_create expects no arguments at " . $self->_loc($ast) ) if $ast->args->@*;
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $builder->build_mutex_create( undef, $line, $col );
    }

    method _lower_mutex_op( $ast, $args, $op ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_mutex_require_feature( $op, $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::$op expects one mutex handle at " . $self->_loc($ast) ) unless @$args == 1;
        my $handle = $self->_mutex_require_handle( $ast->args->[0], $args->[0], $op );
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $op eq 'mutex_acquire' ? $builder->build_mutex_acquire( $handle, $line, $col ) : $builder->build_mutex_release( $handle, $line, $col );
    }

    # Condition variables use the same source-type discipline as mutexes: pointer-shaped IR is not enough, because an
    # untyped `ptr`, `shared`, or mutex cell must not be passed to the condvar intrinsics. `wait` additionally requires
    # the matching `lock` to be statically active, so the active-lock stack carries the source expression and the exact
    # lowered handle captured by that lock.
    method _condvar_source_type($ast) {
        return 'condvar'                     if $ast->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && $ast->name eq 'condvar_create';
        return $source_types->{ $ast->name } if $ast->isa('Brocken::Katsuro::AST::Expr::Var');
        return undef;
    }

    method _condvar_require_handle( $ast, $lowered, $op ) {
        my $src = $self->_condvar_source_type($ast);
        Carp::croak( "Brocken::$op expects a typed condvar handle at " . $self->_loc($ast) ) unless defined $src && $src eq 'condvar';
        return $self->maybe_convert_type( $lowered, Brocken::Lindsay::IR::Type::ptr(), $ast->line, $ast->col, 1 );
    }

    method _condvar_require_feature( $name, $ast ) {
        Carp::croak( "Brocken::$name requires use feature 'brocken_shared_threads' at " . $self->_loc($ast) )
            unless $features->{'brocken_shared_threads'};
        return;
    }

    method _lower_condvar_create($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_condvar_require_feature( 'condvar_create', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::condvar_create expects no arguments at " . $self->_loc($ast) ) if $ast->args->@*;
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $builder->build_condvar_create( undef, $line, $col );
    }

    method _lower_condvar_op( $ast, $args, $op ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_condvar_require_feature( $op, $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::$op expects one condvar handle at " . $self->_loc($ast) ) unless @$args == 1;
        my $handle = $self->_condvar_require_handle( $ast->args->[0], $args->[0], $op );
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $op eq 'condvar_signal' ? $builder->build_condvar_signal( $handle, $line, $col ) :
            $builder->build_condvar_broadcast( $handle, $line, $col );
    }

    method _lower_condvar_wait( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_condvar_require_feature( 'condvar_wait', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::condvar_wait expects a condvar handle and a mutex handle at " . $self->_loc($ast) ) unless @$args == 2;
        my $condvar = $self->_condvar_require_handle( $ast->args->[0], $args->[0], 'condvar_wait' );
        my $mutex   = $self->_mutex_require_handle( $ast->args->[1], $args->[1], 'condvar_wait' );
        my $active  = $_active_lock_handles->[-1] or Carp::croak( "Brocken::condvar_wait requires an active lock scope at " . $self->_loc($ast) );
        Carp::croak( "Brocken::condvar_wait requires a mutex lock scope at " . $self->_loc($ast) ) unless ( $active->{kind} // 'mutex' ) eq 'mutex';
        my $mutex_ast = $ast->args->[1];
        my $lock_ast  = $active->{ast};
        my $matches   = 0;

        if ( $mutex_ast->isa('Brocken::Katsuro::AST::Expr::Var') &&
            $lock_ast->isa('Brocken::Katsuro::AST::Expr::Var') &&
            $mutex_ast->name eq $lock_ast->name ) {
            $matches = 1;
        }
        $matches = 1 if !$matches && refaddr($mutex) == refaddr( $active->{handle} );
        Carp::croak( "Brocken::condvar_wait mutex must be the active lock handle at " . $self->_loc($ast) ) unless $matches;
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $builder->build_condvar_wait( $condvar, $active->{handle}, $line, $col );
    }

    # Reader-writer locks follow the same typed-handle discipline as mutexes and condvars. Scoped read/write locks
    # capture the exact lowered handle in a hidden finalizer, so the source-type helper must accept that already-lowered
    # value just as the mutex helper does.
    method _rwlock_source_type($ast) {
        return 'rwlock' if $ast->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && $ast->name eq 'rwlock_create';
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::LoweredValue') ) {
            return 'rwlock' if $_rwlock_lowered_handles->{ refaddr( $ast->value ) };
            return undef;
        }
        return $source_types->{ $ast->name } if $ast->isa('Brocken::Katsuro::AST::Expr::Var');
        return undef;
    }

    method _rwlock_require_handle( $ast, $lowered, $op ) {
        my $src = $self->_rwlock_source_type($ast);
        Carp::croak( "Brocken::$op expects a typed rwlock handle at " . $self->_loc($ast) ) unless defined $src && $src eq 'rwlock';
        return $self->maybe_convert_type( $lowered, Brocken::Lindsay::IR::Type::ptr(), $ast->line, $ast->col, 1 );
    }

    method _rwlock_require_feature( $name, $ast ) {
        Carp::croak( "Brocken::$name requires use feature 'brocken_shared_threads' at " . $self->_loc($ast) )
            unless $features->{'brocken_shared_threads'};
        return;
    }

    method _lower_rwlock_create($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_rwlock_require_feature( 'rwlock_create', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::rwlock_create expects no arguments at " . $self->_loc($ast) ) if $ast->args->@*;
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $builder->build_rwlock_create( undef, $line, $col );
    }

    method _lower_rwlock_op( $ast, $args, $op ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_rwlock_require_feature( $op, $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::$op expects one rwlock handle at " . $self->_loc($ast) ) unless @$args == 1;
        my $handle = $self->_rwlock_require_handle( $ast->args->[0], $args->[0], $op );
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $builder->build_rwlock_read_lock( $handle, $line, $col )   if $op eq 'rwlock_read_lock';
        return $builder->build_rwlock_read_unlock( $handle, $line, $col ) if $op eq 'rwlock_read_unlock';
        return $builder->build_rwlock_write_lock( $handle, $line, $col )  if $op eq 'rwlock_write_lock';
        return $builder->build_rwlock_write_unlock( $handle, $line, $col );
    }

    # Barriers follow the same typed-handle discipline as the other synchronization handles: pointer-shaped IR alone is
    # not enough, because an untyped `ptr` or `shared` cell must not be passed to a barrier wait. Counts are ordinary
    # narrow integers, but they are validated here rather than left to the platform primitive.
    method _barrier_source_type($ast) {
        return 'barrier'                     if $ast->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && $ast->name eq 'barrier_create';
        return $source_types->{ $ast->name } if $ast->isa('Brocken::Katsuro::AST::Expr::Var');
        return undef;
    }

    method _barrier_require_handle( $ast, $lowered, $op ) {
        my $src = $self->_barrier_source_type($ast);
        Carp::croak( "Brocken::$op expects a typed barrier handle at " . $self->_loc($ast) ) unless defined $src && $src eq 'barrier';
        return $self->maybe_convert_type( $lowered, Brocken::Lindsay::IR::Type::ptr(), $ast->line, $ast->col, 1 );
    }

    method _barrier_require_count( $ast, $lowered, $op ) {
        Carp::croak( "Brocken::$op expects a 64-bit-or-narrow integer count at " . $self->_loc($ast) )
            unless $lowered->type && $lowered->type->kind eq 'int' && $lowered->type->bits <= 64;
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::Const') && $ast->type =~ /\A(?:Int|int|i\d+|u\d+)\z/ && 0 + $ast->value <= 0 ) {
            Carp::croak( "Brocken::$op count must be positive at " . $self->_loc($ast) );
        }
        return $self->maybe_convert_type( $lowered, Brocken::Lindsay::IR::Type::i64(), $ast->line, $ast->col, 1 );
    }

    method _barrier_require_feature( $name, $ast ) {
        Carp::croak( "Brocken::$name requires use feature 'brocken_shared_threads' at " . $self->_loc($ast) )
            unless $features->{'brocken_shared_threads'};
        return;
    }

    method _lower_barrier_create($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_barrier_require_feature( 'barrier_create', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::barrier_create expects one count at " . $self->_loc($ast) ) unless $ast->args->@* == 1;
        my $count_ast = $ast->args->[0];
        my $count     = $self->_barrier_require_count( $count_ast, $self->lower_expression($count_ast), 'barrier_create' );
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $builder->build_barrier_create( $count, undef, $line, $col );
    }

    method _lower_barrier_wait( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_barrier_require_feature( 'barrier_wait', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::barrier_wait expects one barrier handle at " . $self->_loc($ast) ) unless @$args == 1;
        my $barrier = $self->_barrier_require_handle( $ast->args->[0], $args->[0], 'barrier_wait' );
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $builder->build_barrier_wait( $barrier, $line, $col );
    }

    # Tooling-only lock-order graph. The active-lock stack is authoritative for which locks are simultaneously held
    # while a body is lowered, so each nested acquisition adds an edge from every enclosing lock to the new lock.
    # Labels come from source expressions where possible; hidden guard locks get a stable short label rather than
    # leaking their generated variable name. Nothing here emits IR or changes release-mode lowering.
    method _lock_order_identity($ast) {
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::Var') ) {
            my $raw   = $ast->sigil . $ast->name;
            my $label = $raw;
            $label = "guard lock #$1" if $ast->name =~ /^__bkn_guard_lock_(\d+)\z/;
            return { key => "var:$raw", label => $label };
        }
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') ) {
            return { key => 'call:' . join( ':', $ast->name, $ast->line, $ast->col ), label => $ast->name . '() at ' . $ast->line . ':' . $ast->col };
        }
        return { key => 'expr:' . join( ':', ref($ast), $ast->line, $ast->col ), label => 'lock at ' . $ast->line . ':' . $ast->col };
    }
    method _lock_order_label($key) { $_lock_order_labels->{$key} // $key }

    method _lock_order_path( $start, $target ) {
        my @queue = ( [$start] );
        my %seen  = ( $start => 1 );
        while (@queue) {
            my $path = shift @queue;
            my $tail = $path->[-1];
            return $path if $tail eq $target;
            for my $next ( sort keys %{ $_lock_order_edges->{$tail} // {} } ) {
                next if $seen{$next}++;
                push @queue, [ @$path, $next ];
            }
        }
        return undef;
    }

    method _add_lock_order_edge( $from, $to, $ast ) {
        $_lock_order_labels->{ $from->{key} } //= $from->{label};
        $_lock_order_labels->{ $to->{key} }   //= $to->{label};
        $_lock_order_edges->{ $from->{key} }  //= {};
        return if $_lock_order_edges->{ $from->{key} }{ $to->{key} };
        $_lock_order_edges->{ $from->{key} }{ $to->{key} } = 1;
        my $path  = $self->_lock_order_path( $to->{key}, $from->{key} ) or return;
        my @cycle = ( $from->{key}, @$path );
        Carp::croak( "Brocken tooling: deterministic lock-order cycle: " .
                join( ' -> ', map { $self->_lock_order_label($_) } @cycle ) . " at " . $self->_loc($ast) );
    }

    method _track_lock_order( $identity, $active, $ast ) {
        return unless $tooling_build;
        for my $outer (@$active) {
            my $from = $outer->{lock_order} or next;
            $self->_add_lock_order_edge( $from, $identity, $ast );
        }
        return;
    }

    # `lock`, `read_lock`, and `write_lock` become an acquire, a hidden try/finally over the original body, and a
    # release in the finalizer. Routing cleanup through the existing try machinery is what makes `return`, `last`,
    # `next`, and `throw` release the lock on every exit. The handle is lowered once and captured as an
    # already-lowered value so a side-effecting lock expression is never evaluated a second time during cleanup.
    method lower_lock($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $mode       = $ast->mode // 'mutex';
        my $is_rw      = $mode ne 'mutex';
        my $keyword    = $mode eq 'read' ? 'read_lock'          : $mode eq 'write' ? 'write_lock'          : 'lock';
        my $acquire_op = $mode eq 'read' ? 'rwlock_read_lock'   : $mode eq 'write' ? 'rwlock_write_lock'   : 'mutex_acquire';
        my $release_op = $mode eq 'read' ? 'rwlock_read_unlock' : $mode eq 'write' ? 'rwlock_write_unlock' : 'mutex_release';
        if ($is_rw) {
            $self->_rwlock_require_feature( $keyword, $ast );
        }
        else {
            $self->_mutex_require_feature( $keyword, $ast );
        }
        $self->_thread_require_native($ast);
        my $handle = $self->lower_expression( $ast->expr );
        if ($is_rw) {
            $handle = $self->_rwlock_require_handle( $ast->expr, $handle, $keyword );
            $_rwlock_lowered_handles->{ refaddr($handle) } = 1;
        }
        else {
            $handle = $self->_mutex_require_handle( $ast->expr, $handle, $keyword );
            $_mutex_lowered_handles->{ refaddr($handle) } = 1;
        }
        my $lock_identity = $self->_lock_order_identity( $ast->expr );
        $self->_track_lock_order( $lock_identity, $_active_lock_handles, $ast );
        my $handle_expr = Brocken::Katsuro::AST::Expr::LoweredValue->new( line => $line, col => $col, value => $handle );
        $self->lower_intrinsic(
            Brocken::Katsuro::AST::Expr::IntrinsicCall->new( line => $line, col => $col, name => $acquire_op, args => [$handle_expr] ) );
        my $release    = Brocken::Katsuro::AST::Expr::IntrinsicCall->new( line => $line, col => $col, name => $release_op, args => [$handle_expr] );
        my $finally    = Brocken::Katsuro::AST::Stmt::Block->new( line => $line, col => $col, statements => [$release] );
        my $hidden_try = Brocken::Katsuro::AST::Stmt::TryCatch->new(
            line         => $line,
            col          => $col,
            try_body     => $ast->body,
            catch_var    => undef,
            catch_body   => undef,
            finally_body => $finally
        );
        my $depth_before   = $_active_lock_depth;
        my $handles_before = scalar $_active_lock_handles->@*;
        $_active_lock_depth = $depth_before + 1;
        push $_active_lock_handles->@*, { ast => $ast->expr, handle => $handle, kind => $mode, lock_order => $lock_identity };
        $self->lower_statement($hidden_try);
        $_active_lock_depth = $depth_before;
        splice @$_active_lock_handles, $handles_before;
        return;
    }

    # Once objects and semaphores follow the same typed-handle discipline as mutexes and barriers: pointer bits alone
    # are never enough to pass one of these intrinsics. Their scoped forms capture the lowered handle once, exactly as
    # `lock` does, so a side-effecting expression is never evaluated twice during cleanup.
    method _once_source_type($ast) {
        return 'once' if $ast->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && $ast->name eq 'once_create';
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::LoweredValue') ) {
            return 'once' if $_once_lowered_handles->{ refaddr( $ast->value ) };
            return undef;
        }
        return $source_types->{ $ast->name } if $ast->isa('Brocken::Katsuro::AST::Expr::Var');
        return undef;
    }

    method _once_require_handle( $ast, $lowered, $op ) {
        my $src = $self->_once_source_type($ast);
        Carp::croak( "Brocken::$op expects a typed once handle at " . $self->_loc($ast) ) unless defined $src && $src eq 'once';
        return $self->maybe_convert_type( $lowered, Brocken::Lindsay::IR::Type::ptr(), $ast->line, $ast->col, 1 );
    }

    method _semaphore_source_type($ast) {
        return 'semaphore' if $ast->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && $ast->name eq 'semaphore_create';
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::LoweredValue') ) {
            return 'semaphore' if $_semaphore_lowered_handles->{ refaddr( $ast->value ) };
            return undef;
        }
        return $source_types->{ $ast->name } if $ast->isa('Brocken::Katsuro::AST::Expr::Var');
        return undef;
    }

    method _semaphore_require_handle( $ast, $lowered, $op ) {
        my $src = $self->_semaphore_source_type($ast);
        Carp::croak( "Brocken::$op expects a typed semaphore handle at " . $self->_loc($ast) ) unless defined $src && $src eq 'semaphore';
        return $self->maybe_convert_type( $lowered, Brocken::Lindsay::IR::Type::ptr(), $ast->line, $ast->col, 1 );
    }

    method _lower_once_create($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( 'once_create', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::once_create expects no arguments at " . $self->_loc($ast) ) if $ast->args->@*;
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $builder->build_once_create( undef, $line, $col );
    }

    method _lower_once_op( $ast, $args, $op ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( $op, $ast );
        $self->_thread_require_native($ast);
        my $expected = $op eq 'once_finish' ? 2                 : 1;
        my $what     = $expected == 1       ? 'one once handle' : '2 arguments';
        Carp::croak( "Brocken::$op expects $what at " . $self->_loc($ast) ) unless @$args == $expected;
        my $once = $self->_once_require_handle( $ast->args->[0], $args->[0], $op );
        my $status;

        if ( $op eq 'once_finish' ) {
            $status = $args->[1];
            Carp::croak( "Brocken::once_finish status must be a 64-bit-or-narrow integer at " . $self->_loc($ast) )
                unless $status->type && $status->type->kind eq 'int' && $status->type->bits <= 64;
            $status = $self->maybe_convert_type( $status, Brocken::Lindsay::IR::Type::i64(), $line, $col, 1 );
        }
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $builder->build_once_enter( $once, undef, $line, $col ) if $op eq 'once_enter';
        return $builder->build_once_finish( $once, $status, $line, $col );
    }

    method _semaphore_require_count( $ast, $lowered, $op ) {
        Carp::croak( "Brocken::$op expects a 64-bit-or-narrow integer count at " . $self->_loc($ast) )
            unless $lowered->type && $lowered->type->kind eq 'int' && $lowered->type->bits <= 64;

        # The lexer keeps the minus as a unary node, and a small literal stays a runtime `neg` rather than folding to a
        # negative IR constant. Recognise both shapes so a literal count is checked while a genuinely dynamic count is
        # left alone (the emitter stores whatever integer it is given).
        my $constant_count;
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::Const') && $ast->type =~ /\A(?:Int|int|i\d+|u\d+)\z/ ) {
            $constant_count = 0 + $ast->value;
        }
        elsif ( $ast->isa('Brocken::Katsuro::AST::Expr::UnOp') &&
            $ast->op eq '-' &&
            $ast->expr->isa('Brocken::Katsuro::AST::Expr::Const') &&
            $ast->expr->type =~ /\A(?:Int|int|i\d+|u\d+)\z/ ) {
            $constant_count = -( 0 + $ast->expr->value );
        }
        elsif ( $lowered->isa('Brocken::Lindsay::IR::Constant') && defined $lowered->value ) {
            $constant_count = 0 + $lowered->value;
        }
        Carp::croak( "Brocken::$op initial permits cannot be negative at " . $self->_loc($ast) ) if defined $constant_count && $constant_count < 0;
        return $self->maybe_convert_type( $lowered, Brocken::Lindsay::IR::Type::i64(), $ast->line, $ast->col, 1 );
    }

    method _lower_semaphore_create($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( 'semaphore_create', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::semaphore_create expects one count at " . $self->_loc($ast) ) unless $ast->args->@* == 1;
        my $count_ast = $ast->args->[0];
        my $count     = $self->_semaphore_require_count( $count_ast, $self->lower_expression($count_ast), 'semaphore_create' );
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $builder->build_semaphore_create( $count, undef, $line, $col );
    }

    method _lower_semaphore_op( $ast, $args, $op ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( $op, $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::$op expects one semaphore handle at " . $self->_loc($ast) ) unless @$args == 1;
        my $sem = $self->_semaphore_require_handle( $ast->args->[0], $args->[0], $op );
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        return $builder->build_semaphore_wait( $sem, $line, $col ) if $op eq 'semaphore_wait';
        return $builder->build_semaphore_post( $sem, $line, $col );
    }

    # `once` claims under the platform mutex, stores the claim token in a hidden local, and runs the body only for the
    # claimant. A hidden catch records failure and saves the thrown value; a hidden finally publishes success or resets
    # the object so a later caller may retry, then the wrapper rethrows the saved value. Waiting callers see a zero token
    # and skip both paths, so no cleanup can publish twice.
    method lower_once($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( 'once', $ast );
        $self->_thread_require_native($ast);
        my $handle = $self->lower_expression( $ast->expr );
        $handle = $self->_once_require_handle( $ast->expr, $handle, 'once' );
        $_once_lowered_handles->{ refaddr($handle) } = 1;
        my $handle_expr = Brocken::Katsuro::AST::Expr::LoweredValue->new( line => $line, col => $col, value => $handle );
        my $status      = $self->lower_intrinsic(
            Brocken::Katsuro::AST::Expr::IntrinsicCall->new( line => $line, col => $col, name => 'once_enter', args => [$handle_expr] ) );
        my $id          = $_once_scope_id++;
        my $status_name = '__bkn_once_status_' . $id;
        my $failed_name = '__bkn_once_failed_' . $id;
        my $error_name  = '__bkn_once_error_' . $id;
        my $catch_name  = '__bkn_once_catch_' . $id;
        my $status_decl = Brocken::Katsuro::AST::Stmt::VarDecl->new(
            line  => $line,
            col   => $col,
            sigil => '$',
            name  => $status_name,
            type  => 'i64',
            init  => Brocken::Katsuro::AST::Expr::LoweredValue->new( line => $line, col => $col, value => $status )
        );
        my $status_var  = Brocken::Katsuro::AST::Expr::Var->new( line => $line, col => $col, sigil => '$', name => $status_name );
        my $failed_decl = Brocken::Katsuro::AST::Stmt::VarDecl->new(
            line  => $line,
            col   => $col,
            sigil => '$',
            name  => $failed_name,
            type  => 'i64',
            init  => Brocken::Katsuro::AST::Expr::Const->new( line => $line, col => $col, value => 0, type => 'i64' )
        );
        my $failed_var = Brocken::Katsuro::AST::Expr::Var->new( line => $line, col => $col, sigil => '$', name => $failed_name );
        my $error_decl = Brocken::Katsuro::AST::Stmt::VarDecl->new( line => $line, col => $col, sigil => '$', name => $error_name, type => 'Any' );
        my $error_var  = Brocken::Katsuro::AST::Expr::Var->new( line => $line, col => $col, sigil => '$', name => $error_name );
        my $catch_var  = Brocken::Katsuro::AST::Expr::Var->new( line => $line, col => $col, sigil => '$', name => $catch_name );
        my $catch_body = Brocken::Katsuro::AST::Stmt::Block->new(
            line       => $line,
            col        => $col,
            statements => [
                Brocken::Katsuro::AST::Stmt::Assign->new( line => $line, col => $col, target => $error_var, expr => $catch_var ),
                Brocken::Katsuro::AST::Stmt::Assign->new(
                    line   => $line,
                    col    => $col,
                    target => $status_var,
                    expr   => Brocken::Katsuro::AST::Expr::Const->new( line => $line, col => $col, value => 3, type => 'i64' )
                ),
                Brocken::Katsuro::AST::Stmt::Assign->new(
                    line   => $line,
                    col    => $col,
                    target => $failed_var,
                    expr   => Brocken::Katsuro::AST::Expr::Const->new( line => $line, col => $col, value => 1, type => 'i64' )
                )
            ]
        );
        my $finally_body = Brocken::Katsuro::AST::Stmt::Block->new(
            line       => $line,
            col        => $col,
            statements => [
                Brocken::Katsuro::AST::Expr::IntrinsicCall->new(
                    line => $line,
                    col  => $col,
                    name => 'once_finish',
                    args => [ $handle_expr, $status_var ]
                )
            ]
        );
        my $hidden_try = Brocken::Katsuro::AST::Stmt::TryCatch->new(
            line         => $line,
            col          => $col,
            try_body     => $ast->body,
            catch_var    => $catch_name,
            catch_body   => $catch_body,
            finally_body => $finally_body
        );
        my $wrapper = Brocken::Katsuro::AST::Stmt::Block->new(
            line       => $line,
            col        => $col,
            statements => [
                $status_decl,
                $failed_decl,
                $error_decl,
                Brocken::Katsuro::AST::Stmt::If->new(
                    line => $line,
                    col  => $col,
                    cond => $status_var,
                    then => Brocken::Katsuro::AST::Stmt::Block->new( line => $line, col => $col, statements => [$hidden_try] )
                ),
                Brocken::Katsuro::AST::Stmt::If->new(
                    line => $line,
                    col  => $col,
                    cond => $failed_var,
                    then => Brocken::Katsuro::AST::Stmt::Block->new(
                        line       => $line,
                        col        => $col,
                        statements => [ Brocken::Katsuro::AST::Stmt::Throw->new( line => $line, col => $col, expr => $error_var ) ]
                    )
                )
            ]
        );
        my $depth_before = $_once_blocking_depth;
        $_once_blocking_depth = $depth_before + 1;
        $self->lower_statement($wrapper);
        $_once_blocking_depth = $depth_before;
        return;
    }

    # A permit scope waits for one semaphore permit, then posts it back from a hidden finalizer. This mirrors `lock`
    # cleanup, including non-local exits; unlike locks, permits are deliberately outside the tooling lock-order graph.
    method lower_permit($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( 'permit', $ast );
        $self->_thread_require_native($ast);
        my $handle = $self->lower_expression( $ast->expr );
        $handle = $self->_semaphore_require_handle( $ast->expr, $handle, 'permit' );
        $_semaphore_lowered_handles->{ refaddr($handle) } = 1;
        my $handle_expr = Brocken::Katsuro::AST::Expr::LoweredValue->new( line => $line, col => $col, value => $handle );
        $self->lower_intrinsic(
            Brocken::Katsuro::AST::Expr::IntrinsicCall->new( line => $line, col => $col, name => 'semaphore_wait', args => [$handle_expr] ) );
        my $post = Brocken::Katsuro::AST::Expr::IntrinsicCall->new( line => $line, col => $col, name => 'semaphore_post', args => [$handle_expr] );
        my $hidden_try = Brocken::Katsuro::AST::Stmt::TryCatch->new(
            line         => $line,
            col          => $col,
            try_body     => $ast->body,
            catch_var    => undef,
            catch_body   => undef,
            finally_body => Brocken::Katsuro::AST::Stmt::Block->new( line => $line, col => $col, statements => [$post] )
        );
        my $depth_before = $_permit_blocking_depth;
        $_permit_blocking_depth = $depth_before + 1;
        $self->lower_statement($hidden_try);
        $_permit_blocking_depth = $depth_before;
        return;
    }

    method _lower_thread_create($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( 'thread_create', $ast );
        $self->_thread_require_native($ast);
        $self->_emit_cancel_check( $line, $col );
        my $arg_asts = $ast->args;
        Carp::croak( "Brocken::thread_create expects a sub name and up to 5 arguments at " . $self->_loc($ast) )
            unless $arg_asts->@* >= 1 && $arg_asts->@* <= 6;
        my $name_ast = $arg_asts->[0];
        my $name;
        my $worker_label;

        if ( $name_ast->isa('Brocken::Katsuro::AST::Expr::AnonSub') ) {
            my $meta = $worker_bodies->{ refaddr($name_ast) } or Carp::croak( "Inline thread worker was not hoisted at " . $self->_loc($name_ast) );
            $name = $name_ast->hidden_name;
            Carp::croak( "Inline thread worker was not hoisted at " . $self->_loc($name_ast) ) unless defined $name && length $name;
            $worker_label = 'inline thread worker';
        }
        elsif ( $name_ast->isa('Brocken::Katsuro::AST::Expr::Ident') ) {
            $name = $name_ast->name;
        }
        elsif ( $name_ast->isa('Brocken::Katsuro::AST::Expr::Call') && !$name_ast->args->@* ) {
            $name = $name_ast->func_name;
        }
        elsif ( $name_ast->isa('Brocken::Katsuro::AST::Expr::Const') && $name_ast->type eq 'String' ) {
            $name = $name_ast->value;
        }
        else {
            Carp::croak( "First argument to Brocken::thread_create must be a sub name at " . $self->_loc($ast) );
        }
        $worker_label //= "Thread worker '$name'";
        my $unknown_label = $name_ast->isa('Brocken::Katsuro::AST::Expr::AnonSub') ? $worker_label : "thread worker '$name'";
        my $callee        = $self->_resolve_callee_function($name);
        Carp::croak( "Unknown $unknown_label at " . $self->_loc($ast) ) unless $callee;
        my ( @args, @arg_srcs );
        for my $i ( 1 .. $#$arg_asts ) {
            my $value = $self->lower_expression( $arg_asts->[$i] );
            my $src   = $self->_thread_source_type( $arg_asts->[$i] );
            $self->_shared_require_unmanaged( $arg_asts->[$i], $value ) if defined $src && $self->_is_shared_source_type($src);
            push @args,     $value;
            push @arg_srcs, $src;
        }
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        for my $i ( 0 .. $#args ) {
            my $ty         = $args[$i]->type;
            my $src        = $arg_srcs[$i];
            my $is_integer = $ty && $ty->kind eq 'int' && $ty->bits <= 64;
            my $is_shared  = defined $src && $self->_is_shared_source_type($src) && $ty && $ty->kind eq 'ptr';
            Carp::croak( "Thread arguments must be 64-bit-or-narrow integer scalars or typed shared handles at " . $self->_loc($ast) )
                unless $is_integer || $is_shared;
        }

        # The backend hands the wrapper a process-owned record, not an alloca. Slot +8 of that record is the ICB view
        # the worker uses as its hidden heap base; the wrapper frees the whole record on exit so join never races with
        # a detached worker and no parent frame owns worker state.
        my @params = ( Brocken::Lindsay::IR::Value->new( type => $ptr, name => '%__record' ) );
        for my $i ( 0 .. $#args ) {
            push @params, Brocken::Lindsay::IR::Value->new( type => $args[$i]->type, name => '%arg' . $i );
        }
        my $wrapper_name = '__thread_' . $thread_wrapper_id++;
        my $wrapper      = Brocken::Lindsay::IR::Function->new( name => $wrapper_name, return_type => $i64, params => \@params );
        $module->add_function($wrapper);
        $functions->{$wrapper_name} = $wrapper;
        my @callee_params = $callee->params->@*;
        my @call_args;
        my $has_hidden_hb = @callee_params && $callee_params[0]->name eq '%__heap_base' ? 1 : 0;
        my $wb            = Brocken::Lindsay::IR::Builder->new();
        my $entry         = $wrapper->append_block('entry');
        $wb->position_at_end($entry);
        my $record   = $params[0];
        my $icb_addr = $wb->build_add( $record, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 8 ), undef, $line, $col );
        my $icb      = $wb->build_load( $ptr, $icb_addr, undef, $line, $col );

        if ($has_hidden_hb) {
            push @call_args, $icb;
            shift @callee_params;
            if ( @callee_params && $callee_params[0]->name eq '%__want' ) {
                push @call_args, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 );
                shift @callee_params;
            }
            for my $p (@callee_params) {
                Carp::croak( "$worker_label must not be variadic, closure-based, or tuple-returning at " . $self->_loc($ast) )
                    if $p->name eq '%__args' || $p->name eq '%__env' || $p->name =~ /^%__ret\d+$/;
            }
        }
        Carp::croak( "$worker_label expects " . scalar(@callee_params) . " argument(s), got " . scalar(@args) . " at " . $self->_loc($ast) )
            unless @callee_params == @args;
        for my $i ( 0 .. $#args ) {
            my $src    = $params[ $i + 1 ];
            my $dst    = $callee_params[$i];
            my $src_ty = $src->type;
            my $dst_ty = $dst->type;
            if ( $src_ty->kind eq $dst_ty->kind && $src_ty->bits == $dst_ty->bits ) {
                push @call_args, $src;
                next;
            }
            if ( $src_ty->bits == 64 &&
                $dst_ty->bits == 64 &&
                ( ( $src_ty->kind eq 'ptr' && $dst_ty->kind eq 'int' ) || ( $src_ty->kind eq 'int' && $dst_ty->kind eq 'ptr' ) ) ) {
                push @call_args, $src;
                next;
            }
            if ( $src_ty->kind eq 'int' && $dst_ty->kind eq 'int' ) {
                if ( $src_ty->bits < $dst_ty->bits ) {
                    my $wide = ( $src_ty->is_signed && $src_ty->bits > 1 ) ? $wb->build_sext( $src, $dst_ty, undef, $line, $col ) :
                        $wb->build_zext( $src, $dst_ty, undef, $line, $col );
                    push @call_args, $wide;
                    next;
                }
                if ( $src_ty->bits > $dst_ty->bits ) {
                    my $mask     = ( 1 << $dst_ty->bits ) - 1;
                    my $mask_val = Brocken::Lindsay::IR::Constant->new( type => $src_ty, value => $mask );
                    push @call_args, $wb->build_and( $src, $mask_val, undef, $line, $col, $dst_ty );
                    next;
                }
            }
            Carp::croak(
                "Thread argument $i cannot be converted from " . $src_ty->as_string . " to " . $dst_ty->as_string . " at " . $self->_loc($ast) );
        }

        # A shared worker keeps private control words; allocator state is redirected by the SHARED_HEAP field the
        # backend seeds from the process-owned block returned by thread_shared_state_init.
        for my $policy ( [ Brocken::ICB::FUEL(), $fuel ], [ Brocken::ICB::MEMORY_LIMIT(), $mem_limit ],
            [ Brocken::ICB::CAPABILITIES(), $capabilities ] ) {
            my ( $offset, $value ) = $policy->@*;
            my $addr = $wb->build_add( $icb, Brocken::Lindsay::IR::Constant->new( type => $i64, value => $offset ) );
            $wb->build_store( Brocken::Lindsay::IR::Constant->new( type => $i64, value => $value ), $addr );
        }

        # Publish this worker's platform id on its private ICB view. The main and isolate ICBs leave THREAD_ID at zero,
        # so the new diagnostics tag appears only inside shared-memory workers and never alters single-thread output.
        my $worker_tid = $wb->build_thread_id( undef, $line, $col );
        my $tid_addr
            = $wb->build_add( $icb, Brocken::Lindsay::IR::Constant->new( type => $i64, value => Brocken::ICB::THREAD_ID() ), undef, $line, $col );
        $wb->build_store( $worker_tid, $tid_addr, $line, $col );

        # Exception containment happens in the synthesized wrapper, not at join. The worker pushes a catch-capable
        # dispatch node onto its own handler chain so a bare `die` cannot take down the process; the landing publishes
        # the boxed thrown value into the record for an explicit checked join. The node lives on the worker stack:
        # rt_push_handler would allocate it from the process-shared heap, which a detached parent can exit before the
        # worker returns. Join never touches the joining thread's ICB thrown_value or handler chain.
        my $native_eh      = $self->_native_eh_active;
        my $coerce_box     = $self->_reflect_runtime( 'coerce_thrown_box', undef, $line, $col );
        my $set_thrown     = $self->_reflect_runtime( 'set_thrown_value',  undef, $line, $col );
        my $native_cleanup = $native_eh ? $self->_reflect_runtime( $self->_native_cleanup_helper, undef, $line, $col ) : undef;
        $self->_ensure_setjmp() unless $native_eh;
        my $zero_i64       = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 );
        my $one_i64        = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 );
        my $zero_ptr       = Brocken::Lindsay::IR::Constant->new( type => $ptr, value => 0 );
        my $handler_offset = Brocken::Lindsay::IR::Constant->new( type => $i64, value => Brocken::ICB::EXCEPTION_HANDLER_STACK() );
        my $call_block     = $wrapper->append_block('thread_worker_call');
        my $landing_block  = $wrapper->append_block('thread_worker_landing');
        my $finish_block   = $wrapper->append_block('thread_worker_finish');

        # The record pointer, handler node, jmp_buf, and raw result/state words live in allocas: longjmp invalidates
        # values computed after setjmp, and a native unwind may repurpose caller-saved registers before the landing runs.
        my $record_slot = $wb->build_alloca( $ptr, $self->unique_value_name('%__thread_record.addr'), undef, $line, $col );
        my $ret_slot    = $wb->build_alloca( $i64, $self->unique_value_name('%__thread_ret.addr'),    undef, $line, $col );
        my $state_slot  = $wb->build_alloca( $i64, $self->unique_value_name('%__thread_state.addr'),  undef, $line, $col );
        $wb->build_store( $record, $record_slot, $line, $col );

        # A handler node is { next ptr, jmp_buf ptr, has_catch i64 }; rt_native_throw only reads has_catch, while the
        # SJLJ path also needs the 256-byte buffer. Both are stack storage owned by this call frame.
        my $handler   = $wb->build_alloca( $i64, $self->unique_value_name('%__thread_handler'), 3, $line, $col );
        my $head_addr = $wb->build_add( $icb, $handler_offset, undef, $line, $col );
        my $prev_head = $wb->build_load( $ptr, $head_addr, undef, $line, $col );
        $wb->build_store( $prev_head, $handler, $line, $col );
        my $jmp_buf = $native_eh ? undef : $wb->build_alloca( $i64, $self->unique_value_name('%__thread_jmp_buf'), 32, $line, $col );
        $wb->build_store(
            $jmp_buf // $zero_ptr,
            $wb->build_add( $handler, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 8 ), undef, $line, $col ),
            $line, $col
        );
        $wb->build_store( $one_i64, $wb->build_add( $handler, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 16 ), undef, $line, $col ),
            $line, $col );
        $wb->build_store( $handler, $head_addr, $line, $col );
        my $pop_handler = sub ($hb) {
            my $addr = $wb->build_add( $hb, $handler_offset, undef, $line, $col );
            my $head = $wb->build_load( $ptr, $addr, undef, $line, $col );
            my $next = $wb->build_load( $ptr, $head, undef, $line, $col );
            $wb->build_store( $next, $addr, $line, $col );
            return;
        };
        if ($native_eh) {
            $wb->build_br( $call_block, $line, $col );
        }
        else {
            my $sj_ret = $wb->build_call( $functions->{'setjmp'}, [$jmp_buf], undef, $line, $col );
            my $is_exc = $wb->build_icmp( 'ne', $sj_ret, $zero_i64, undef, $line, $col );
            $wb->build_cond_br( $is_exc, $landing_block, $call_block, $line, $col );
        }

        # --- normal worker exit ---
        $wb->position_at_end($call_block);
        my $result   = $wb->build_call( $callee, \@call_args, undef, $line, $col );
        my $ret_type = $callee->return_type // Brocken::Lindsay::IR::Type::void();
        my $ret;
        if ( $ret_type->kind eq 'void' ) {
            $ret = $zero_i64;
        }
        elsif ( $ret_type->kind eq 'int' && $ret_type->bits <= 64 ) {
            $ret
                = $ret_type->bits == 64 ? $result :
                ( $result->type->is_signed ? $wb->build_sext( $result, $i64, undef, $line, $col ) :
                    $wb->build_zext( $result, $i64, undef, $line, $col ) );
        }
        else {
            Carp::croak( "$worker_label must return an integer scalar compatible with i64 at " . $self->_loc($ast) );
        }
        my $result_addr = $wb->build_add( $record, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 56 ), undef, $line, $col );
        $wb->build_store( $ret, $result_addr, $line, $col );
        $wb->build_store( $ret, $ret_slot,    $line, $col );
        $pop_handler->($icb);
        $wb->build_br( $finish_block, $line, $col );

        # --- exception landing ---
        $wb->position_at_end($landing_block);
        my $landing_record   = $wb->build_load( $ptr, $record_slot, undef, $line, $col );
        my $landing_icb_addr = $wb->build_add( $landing_record, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 8 ), undef, $line, $col );
        my $landing_icb      = $wb->build_load( $ptr, $landing_icb_addr, undef, $line, $col );
        if ($native_eh) {

            # The personality publishes the native exception object in the ICB; free the wrapper before reusing the
            # boxed payload that the throw site parked in thrown_value.
            my $exc_addr = $wb->build_add( $landing_icb, Brocken::Lindsay::IR::Constant->new( type => $i64, value => Brocken::ICB::UNWIND_EXCEPTION ),
                undef, $line, $col );
            my $exc = $wb->build_load( $ptr, $exc_addr, undef, $line, $col );
            $wb->build_call( $native_cleanup, [ $zero_i64, $exc ], undef, $line, $col );
        }
        my $thrown_box = $wb->build_call( $coerce_box, [$landing_icb], undef, $line, $col );
        $pop_handler->($landing_icb);

        # Transfer the ICB's thrown-box reference into the record: op 4 hands it to a checked join and op 2 drops it
        # for an unconsumed join. Clearing without decref is intentional because the record now owns that reference.
        $wb->build_call( $set_thrown, [ $landing_icb, $zero_i64 ], undef, $line, $col );
        my $landing_result_addr
            = $wb->build_add( $landing_record, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 56 ), undef, $line, $col );
        my $landing_exception_addr
            = $wb->build_add( $landing_record, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 64 ), undef, $line, $col );
        $wb->build_store( $zero_i64,   $landing_result_addr,    $line, $col );
        $wb->build_store( $thrown_box, $landing_exception_addr, $line, $col );
        $wb->build_store( $zero_i64,   $ret_slot,               $line, $col );
        $wb->build_br( $finish_block, $line, $col );

        if ($native_eh) {
            $wrapper->add_unwind_region(
                {   body_blocks => [ $call_block->name ],
                    landing     => $landing_block->name,
                    merge       => $finish_block->name,
                    has_catch   => 1,
                    has_finally => 0,
                    line        => $line,
                    col         => $col
                }
            );
        }

        # --- shared release path ---
        $wb->position_at_end($finish_block);
        my $finish_record = $wb->build_load( $ptr, $record_slot, undef, $line, $col );
        my $finish_ret    = $wb->build_load( $i64, $ret_slot,    undef, $line, $col );
        my $finish_state_addr
            = $wb->build_add( $finish_record, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 48 ), undef, $line, $col );
        my $state_before = $wb->build_load( $i64, $finish_state_addr, undef, $line, $col );
        $wb->build_store( $state_before, $state_slot, $line, $col );

        # Save the result and the pre-release ownership state across the release call (which may clobber the return
        # register and, for a detached worker, free the record). A joined worker returns its result for
        # pthread_join/GetExitCodeThread. A detached worker returns 0: the raw PE entry stub turns the last exiting
        # thread's status into the process status, so returning a user value could overwrite the program's exit code.
        my $release = $functions->{'Brocken::Runtime::thread_record_release'} or
            Carp::croak( "thread_create requires the shared-heap runtime at " . $self->_loc($ast) );
        $wb->build_call( $release, [ $finish_record, $zero_i64 ], undef, $line, $col );
        $finish_ret = $wb->build_load( $i64, $ret_slot, undef, $line, $col );
        my $state    = $wb->build_load( $i64, $state_slot, undef, $line, $col );
        my $detached = $wb->build_icmp( 'eq', $state, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 ), undef, $line, $col );
        $finish_ret = $wb->build_select( $detached, $zero_i64, $finish_ret, undef, $line, $col );
        $wb->build_ret($finish_ret);
        $self->_emit_cap_check( $Brocken::CAP_THREAD_CREATE, $line, $col );
        my $init = $functions->{'Brocken::Runtime::thread_shared_state_init'} or
            Carp::croak( "thread_create requires the shared-heap runtime at " . $self->_loc($ast) );
        my $hb_sym = $symbols->{'__heap_base'} or Carp::croak( "thread_create requires a heap base at " . $self->_loc($ast) );
        my $hb     = $builder->build_load( $ptr, $hb_sym, undef, $line, $col );
        my $shared = $builder->build_call( $init, [$hb], undef, $line, $col );
        return $builder->build_thread_create( $wrapper, [ $shared, @args ], undef, $line, $col );
    }

    method _lower_thread_join( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( 'thread_join', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::thread_join expects one thread handle at " . $self->_loc($ast) ) unless @$args == 1;
        my $handle = $self->_thread_require_handle( $ast->args->[0], $args->[0], 'thread_join', 1 );
        $self->_emit_cap_check( $Brocken::CAP_THREAD_CREATE, $line, $col );
        return $builder->build_thread_join( $handle, undef, $line, $col );
    }

    # Checked join: consume the handle and return a tag-7 list of two boxed `Any` values -- the worker result and an
    # optional exception box (null when the worker exited normally). The list is built here from caller-side slots the
    # native backend fills, so no extra multi-result ABI is needed. Like tuple calls, it has no scalar meaning.
    method _lower_thread_join_result( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( 'thread_join_result', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::thread_join_result expects one thread handle at " . $self->_loc($ast) ) unless @$args == 1;
        my $handle = $self->_thread_require_handle( $ast->args->[0], $args->[0], 'thread_join_result' );
        Carp::croak( "Brocken::thread_join_result returns a (value, exception) pair and must be used in list context at " . $self->_loc($ast) )
            unless $_list_ctx;
        $self->_thread_note_consumed( $ast->args->[0], $args->[0], 'thread_join_result' );
        $self->_emit_cap_check( $Brocken::CAP_THREAD_CREATE, $line, $col );
        my $i64_type       = Brocken::Lindsay::IR::Type::i64();
        my $ptr_type       = Brocken::Lindsay::IR::Type::ptr();
        my $value_slot     = $builder->build_alloca( $i64_type, $self->unique_value_name('%thread.join.value.addr'),     undef, $line, $col );
        my $exception_slot = $builder->build_alloca( $ptr_type, $self->unique_value_name('%thread.join.exception.addr'), undef, $line, $col );
        $builder->build_thread_join_result( $handle, $value_slot, $exception_slot, $line, $col );

        # The worker publishes a raw result word; boxing it here keeps the boxing cost and ownership on the joining
        # ICB, so a detached worker never allocates after its body returns. The exception box pointer is transferred
        # from the record; reinterpret it without taking a second reference, just like a tuple result slot.
        my $raw_value = $builder->build_load( $i64_type, $value_slot, undef, $line, $col );
        my $make_box  = $self->_reflect_runtime( 'make_box_i64', $ast, $line, $col );
        my $value_box = $builder->build_call( $make_box, [ $self->_hash_heap_base( $line, $col ), $raw_value ], undef, $line, $col );
        my $value     = $self->_reinterpret_dynamic( $value_box,                                                             $line, $col );
        my $exception = $self->_reinterpret_dynamic( $builder->build_load( $ptr_type, $exception_slot, undef, $line, $col ), $line, $col );
        return $self->_build_list_ptr_from_values( [ $value, $exception ], $line, $col );
    }

    method _lower_thread_detach( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( 'thread_detach', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::thread_detach expects one thread handle at " . $self->_loc($ast) ) unless @$args == 1;
        my $handle = $self->_thread_require_handle( $ast->args->[0], $args->[0], 'thread_detach', 1 );
        $self->_emit_cap_check( $Brocken::CAP_THREAD_CREATE, $line, $col );
        return $builder->build_thread_detach( $handle, $line, $col );
    }

    method _lower_thread_id( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( 'thread_id', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::thread_id expects no arguments at " . $self->_loc($ast) ) if @$args;
        $self->_emit_cap_check( $Brocken::CAP_THREAD_CREATE, $line, $col );
        return $builder->build_thread_id( undef, $line, $col );
    }

    method _lower_thread_yield( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( 'thread_yield', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::thread_yield expects no arguments at " . $self->_loc($ast) ) if @$args;
        $self->_emit_cap_check( $Brocken::CAP_THREAD_CREATE, $line, $col );
        return $builder->build_thread_yield( $line, $col );
    }

    method _lower_thread_sleep( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( 'thread_sleep', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::thread_sleep expects one duration argument at " . $self->_loc($ast) ) unless @$args == 1;
        my $ms = $self->_atomic_require_value( $ast->args->[0], $args->[0], 'i64', 'thread_sleep' );
        $self->_emit_cap_check( $Brocken::CAP_THREAD_CREATE, $line, $col );

        # A negative duration is a no-op rather than a huge unsigned wait. Derive the POSIX timespec split here so every
        # backend consumes the same canonical operands; Windows uses only the clamped millisecond operand.
        my $zero     = $self->_const_i64(0);
        my $negative = $builder->build_icmp( 'slt', $ms, $zero, undef, $line, $col );
        my $clamped  = $builder->build_select( $negative, $zero, $ms, undef, $line, $col );
        my $seconds  = $builder->build_div( $clamped, $self->_const_i64(1000), undef, $line, $col );
        my $rest     = $builder->build_rem( $clamped, $self->_const_i64(1000), undef, $line, $col );
        my $nanos    = $builder->build_mul( $rest, $self->_const_i64(1000000), undef, $line, $col );
        return $builder->build_thread_sleep( $clamped, $seconds, $nanos, $line, $col );
    }

    method _lower_thread_is_alive( $ast, $args ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_thread_require_feature( 'thread_is_alive', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "Brocken::thread_is_alive expects one thread handle at " . $self->_loc($ast) ) unless @$args == 1;
        my $handle = $self->_thread_require_handle( $ast->args->[0], $args->[0], 'thread_is_alive' );
        $self->_emit_cap_check( $Brocken::CAP_THREAD_CREATE, $line, $col );
        return $builder->build_thread_is_alive( $handle, undef, $line, $col );
    }

    # Atomics carry the published shared state block as an explicit operand so native backends can derive the process
    # mutex without a hidden global. Cancellation uses the same publication path as the typed atomic intrinsics.
    method _atomic_shared_state( $line, $col ) {
        my $init = $functions->{'Brocken::Runtime::thread_shared_state_init'} or
            Carp::croak("shared atomics require the shared-heap runtime at $line:$col");
        my $hb_sym = $symbols->{'__heap_base'} or Carp::croak("shared atomics require a heap base at $line:$col");
        my $hb     = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $hb_sym, undef, $line, $col );
        return $builder->build_call( $init, [$hb], undef, $line, $col );
    }

    method _require_cancel_token( $ast_arg, $value, $op ) {
        my $cell    = $self->_atomic_require_shared_cell( $ast_arg, $value, $op );
        my $element = $self->_atomic_element_type( $self->_atomic_source_type($ast_arg) );
        Carp::croak( "$op expects an Atomic<i64> cancellation token at " . $self->_loc($ast_arg) ) unless defined $element && $element eq 'i64';
        return $cell;
    }

    method _lower_cancel_token_create($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_atomic_require_feature( 'cancel_token_create', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "__cancel_token_create expects no arguments at " . $self->_loc($ast) ) if $ast->args->@*;
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        my $cell = $self->_emit_cell_alloc( Brocken::Lindsay::IR::Type::i64(), $line, $col );
        $builder->build_store( $self->_const_i64(0), $cell, $line, $col );
        return $cell;
    }

    method _lower_cancel_scope_enter($ast) {
        $self->_atomic_require_feature( 'cancel_scope_enter', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "__cancel_scope_enter expects one token at " . $self->_loc($ast) ) unless $ast->args->@* == 1;
        my $arg   = $ast->args->[0];
        my $value = $self->lower_expression($arg);
        push $_cancel_tokens->@*, $self->_require_cancel_token( $arg, $value, 'cancel_scope_enter' );
        return;
    }

    method _lower_cancel_scope_leave($ast) {
        Carp::croak( "__cancel_scope_leave expects no arguments at " . $self->_loc($ast) ) if $ast->args->@*;
        Carp::croak( "__cancel_scope_leave has no active cancellation scope at " . $self->_loc($ast) ) unless @$_cancel_tokens;
        pop $_cancel_tokens->@*;
        return;
    }

    method _lower_cancel_request($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_atomic_require_feature( 'cancel', $ast );
        $self->_thread_require_native($ast);
        Carp::croak( "cancel expects one token at " . $self->_loc($ast) ) unless $ast->args->@* == 1;
        my $arg   = $ast->args->[0];
        my $value = $self->lower_expression($arg);
        my $token = $self->_require_cancel_token( $arg, $value, 'cancel' );
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        my $state = $self->_atomic_shared_state( $line, $col );
        $builder->build_atomic_store_i64( $state, $token, $self->_const_i64(1), 'release', $line, $col );
        return;
    }

    # A safepoint is a cooperative branch, never a forced kill. Safepoints observe every active token, so requesting an
    # outer token from a nested scope still stops the inner work. A request writes ERR_CANCELLED and joins the function's
    # common exit, which already preserves an error code set by the check. Loops, calls, channel operations, and thread
    # creation call this hook only while a cancellation scope is active.
    method _emit_cancel_check( $line, $col ) {
        return unless @$_cancel_tokens && defined $fuel_exit_block && $symbols->{'__heap_base'};
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );
        my $state = $self->_atomic_shared_state( $line, $col );
        my $asked;
        for my $token ( $_cancel_tokens->@* ) {
            my $flag = $builder->build_atomic_load_i64( $state, $token, 'acquire', undef, $line, $col );
            my $one  = $builder->build_icmp( 'ne', $flag, $self->_const_i64(0), undef, $line, $col );
            $asked = defined $asked ? $builder->build_or( $asked, $one, undef, $line, $col ) : $one;
        }
        my $cancel_block = $current_func->append_block( $self->unique_block_name('cancel_exit') );
        my $cont_block   = $current_func->append_block( $self->unique_block_name('cancel_cont') );
        $builder->build_cond_br( $asked, $cancel_block, $cont_block, $line, $col );
        $builder->position_at_end($cancel_block);
        my $hb       = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
        my $err_addr = $builder->build_add( $hb, $self->_const_i64(Brocken::ICB::ERR_CODE), undef, $line, $col );
        $builder->build_store( $self->_const_i64(Brocken::ICB::ERR_CANCELLED), $err_addr, $line, $col );
        $builder->build_br( $fuel_exit_block, $line, $col );
        $builder->position_at_end($cont_block);
        $current_block = $cont_block;
        return;
    }

    method _atomic_require_feature( $name, $ast ) {
        Carp::croak( "Brocken::$name requires use feature 'brocken_shared_threads' at " . $self->_loc($ast) )
            unless $features->{'brocken_shared_threads'};
        return;
    }

    method _atomic_order( $ast, $index, $name, $allowed ) {
        my $node = $ast->args->[$index];
        Carp::croak( "Brocken::$name expects a string literal memory order at " . $self->_loc($ast) )
            unless $node && $node->isa('Brocken::Katsuro::AST::Expr::Const') && $node->type eq 'String';
        my $order = $node->value;
        Carp::croak( "Unknown memory order '$order' for Brocken::$name at " . $self->_loc($ast) ) unless $allowed->{$order};
        return $order;
    }

    method _atomic_source_type($ast) {
        return undef unless $ast;
        return $source_types->{ $ast->name } if $ast->isa('Brocken::Katsuro::AST::Expr::Var');

        # An offset into a shared block remains a shared cell: ptr_add/ptr_sub preserve the source-domain type.
        if ( $ast->isa('Brocken::Katsuro::AST::Expr::IntrinsicCall') && ( $ast->name eq 'ptr_add' || $ast->name eq 'ptr_sub' ) && $ast->args->@* ) {
            return $self->_atomic_source_type( $ast->args->[0] );
        }
        return undef;
    }

    method _atomic_require_shared_cell( $ast_arg, $lowered, $op ) {
        my $src          = $self->_atomic_source_type($ast_arg);
        my $element      = $self->_atomic_element_type($src);
        my $is_generic   = $op =~ /^atomic_(?:load|store|exchange|cmpxchg|fetch_add)$/;
        my $accepts_cell = $is_generic ? defined $element : ( ( defined $src && $src eq 'shared' ) || ( defined $element && $element eq 'i64' ) );
        my $valid        = $lowered->type && $lowered->type->kind eq 'ptr' && $accepts_cell;
        Carp::croak( "Brocken::$op expects a typed shared cell at " . $self->_loc($ast_arg) ) unless $valid;
        $self->_shared_require_unmanaged( $ast_arg, $lowered );
        return $self->maybe_convert_type( $lowered, Brocken::Lindsay::IR::Type::ptr(), $ast_arg->line, $ast_arg->col, 1 );
    }

    method _atomic_require_value( $ast_arg, $lowered, $element, $op ) {
        my $target = $self->_atomic_ir_type($element);
        if ( $element eq 'ptr' ) {
            my $ok = $lowered->type && ( $lowered->type->kind eq 'ptr' || ( $lowered->type->kind eq 'int' && $lowered->type->bits <= 64 ) );
            Carp::croak( "Brocken::$op expects a pointer value at " . $self->_loc($ast_arg) ) unless $ok;
        }
        else {
            Carp::croak( "Brocken::$op expects a 64-bit-or-narrow integer value at " . $self->_loc($ast_arg) )
                unless $lowered->type && $lowered->type->kind eq 'int' && $lowered->type->bits <= 64;
        }
        return $self->maybe_convert_type( $lowered, $target, $ast_arg->line, $ast_arg->col, 1 );
    }

    method _lower_atomic( $ast, $name ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        $self->_atomic_require_feature( $name, $ast );
        $self->_thread_require_native($ast);
        my %specs = (
            atomic_load          => { args => [0],         order => 1, allowed => \%ATOMIC_LOAD_ORDERS },
            atomic_store         => { args => [ 0, 1 ],    order => 2, allowed => \%ATOMIC_STORE_ORDERS },
            atomic_exchange      => { args => [ 0, 1 ],    order => 2, allowed => \%ATOMIC_RMW_ORDERS },
            atomic_cmpxchg       => { args => [ 0, 1, 2 ], order => 3, allowed => \%ATOMIC_RMW_ORDERS },
            atomic_fetch_add     => { args => [ 0, 1 ],    order => 2, allowed => \%ATOMIC_RMW_ORDERS },
            atomic_load_i64      => { args => [0],         order => 1, allowed => \%ATOMIC_LOAD_ORDERS },
            atomic_store_i64     => { args => [ 0, 1 ],    order => 2, allowed => \%ATOMIC_STORE_ORDERS },
            atomic_exchange_i64  => { args => [ 0, 1 ],    order => 2, allowed => \%ATOMIC_RMW_ORDERS },
            atomic_cmpxchg_i64   => { args => [ 0, 1, 2 ], order => 3, allowed => \%ATOMIC_RMW_ORDERS },
            atomic_fetch_add_i64 => { args => [ 0, 1 ],    order => 2, allowed => \%ATOMIC_RMW_ORDERS },
            atomic_fence         => { args => [],          order => 0, allowed => \%ATOMIC_RMW_ORDERS }
        );
        my $spec     = $specs{$name};
        my $arg_asts = $ast->args;
        my $expected = $spec->{order} + 1;
        Carp::croak( "Brocken::$name expects $expected argument(s) at " . $self->_loc($ast) ) unless @$arg_asts == $expected;
        my $cell_src = @$arg_asts ? $self->_atomic_source_type( $arg_asts->[0] ) : undef;
        my $element  = $self->_atomic_element_type($cell_src) // 'i64';

        if ( $name eq 'atomic_fetch_add' && ( $element eq 'bool' || $element eq 'ptr' ) ) {
            Carp::croak( "Brocken::$name requires an Atomic<i64> or Atomic<u64> cell at " . $self->_loc($ast) );
        }
        my $order = $self->_atomic_order( $ast, $spec->{order}, $name, $spec->{allowed} );
        my @values;
        for my $index ( $spec->{args}->@* ) {
            my $arg_ast = $arg_asts->[$index];
            my $value   = $self->lower_expression($arg_ast);
            if ( $index == 0 ) {
                push @values, $self->_atomic_require_shared_cell( $arg_ast, $value, $name );
            }
            else {
                push @values, $self->_atomic_require_value( $arg_ast, $value, $element, $name );
            }
        }
        $self->_emit_cap_check( $Brocken::CAP_SHARED_MEMORY, $line, $col );

        # The atomic IR carries the published shared state block rather than a private ICB: native backends derive the
        # process mutex from it. Publishing here makes atomics usable in the main thread before the first thread_create,
        # while workers reuse the same block through their private ICB views.
        my $init = $functions->{'Brocken::Runtime::thread_shared_state_init'} or
            Carp::croak( "Brocken::$name requires the shared-heap runtime at " . $self->_loc($ast) );
        my $hb_sym     = $symbols->{'__heap_base'} or Carp::croak( "Brocken::$name requires a heap base at " . $self->_loc($ast) );
        my $hb         = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $hb_sym, undef, $line, $col );
        my $state      = $builder->build_call( $init, [$hb], undef, $line, $col );
        my $value_type = $self->_atomic_ir_type($element);
        return $builder->build_atomic_load_i64( $state, $values[0], $order, undef, $line, $col )                 if $name eq 'atomic_load_i64';
        return $builder->build_atomic_store_i64( $state, $values[0], $values[1], $order, $line, $col )           if $name eq 'atomic_store_i64';
        return $builder->build_atomic_exchange_i64( $state, $values[0], $values[1], $order, undef, $line, $col ) if $name eq 'atomic_exchange_i64';
        return $builder->build_atomic_cmpxchg_i64( $state, $values[0], $values[1], $values[2], $order, undef, $line, $col )
            if $name eq 'atomic_cmpxchg_i64';
        return $builder->build_atomic_fetch_add_i64( $state, $values[0], $values[1], $order, undef, $line, $col ) if $name eq 'atomic_fetch_add_i64';
        return $builder->build_atomic_load( $state, $values[0], $value_type, $order, undef, $line, $col )         if $name eq 'atomic_load';
        return $builder->build_atomic_store( $state, $values[0], $values[1], $value_type, $order, $line, $col )   if $name eq 'atomic_store';
        return $builder->build_atomic_exchange( $state, $values[0], $values[1], $value_type, $order, undef, $line, $col )
            if $name eq 'atomic_exchange';
        return $builder->build_atomic_cmpxchg( $state, $values[0], $values[1], $values[2], $value_type, $order, undef, $line, $col )
            if $name eq 'atomic_cmpxchg';
        return $builder->build_atomic_fetch_add( $state, $values[0], $values[1], $value_type, $order, undef, $line, $col )
            if $name eq 'atomic_fetch_add';
        return $builder->build_atomic_fence( $state, $order, $line, $col ) if $name eq 'atomic_fence';
        Carp::croak( "Unknown atomic intrinsic '$name' at " . $self->_loc($ast) );
    }

    method lower_intrinsic($ast) {
        my $name = $ast->name;
        my @args;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        return $self->lower_builtin( substr( $name, length('builtin::') ), $ast ) if $name =~ /^builtin::/;
        return $self->_lower_cancel_token_create($ast)                            if $name eq '__cancel_token_create';
        return $self->_lower_cancel_scope_enter($ast)                             if $name eq '__cancel_scope_enter';
        return $self->_lower_cancel_scope_leave($ast)                             if $name eq '__cancel_scope_leave';
        return $self->_lower_cancel_request($ast)                                 if $name eq '__cancel_request';
        return $self->_lower_fiber_create($ast)                                   if $name eq 'fiber_create';
        return $self->_lower_isolate_create($ast)                                 if $name eq 'isolate_create';
        return $self->_lower_thread_create($ast)                                  if $name eq 'thread_create';
        return $self->_lower_mutex_create($ast)                                   if $name eq 'mutex_create';
        return $self->_lower_condvar_create($ast)                                 if $name eq 'condvar_create';
        return $self->_lower_rwlock_create($ast)                                  if $name eq 'rwlock_create';
        return $self->_lower_barrier_create($ast)                                 if $name eq 'barrier_create';
        return $self->_lower_once_create($ast)                                    if $name eq 'once_create';
        return $self->_lower_semaphore_create($ast)                               if $name eq 'semaphore_create';

        # Atomic orders are string constants; dispatch before generic argument lowering so they are not interned as
        # rodata pointers before validation.
        return $self->_lower_atomic( $ast, $name )
            if $name =~ /^atomic_(?:load|store|exchange|cmpxchg|fetch_add|load_i64|store_i64|exchange_i64|cmpxchg_i64|fetch_add_i64|fence)$/;

        # A checked join is a list-producing intrinsic, so its own context has to survive lowering the handle argument;
        # lowering a plain variable clears `_list_ctx`. Restore it only for this op so the scalar intrinsics below keep
        # their existing context behavior.
        my $thread_join_result_ctx = $_list_ctx;
        for my $arg ( $ast->args->@* ) {
            push @args, $self->lower_expression($arg);
        }
        if ( $name eq 'thread_join_result' ) {
            $_list_ctx = $thread_join_result_ctx;
            return $self->_lower_thread_join_result( $ast, \@args );
        }
        return $self->_lower_mutex_op( $ast, \@args, 'mutex_acquire' )        if $name eq 'mutex_acquire';
        return $self->_lower_mutex_op( $ast, \@args, 'mutex_release' )        if $name eq 'mutex_release';
        return $self->_lower_condvar_wait( $ast, \@args )                     if $name eq 'condvar_wait';
        return $self->_lower_condvar_op( $ast, \@args, 'condvar_signal' )     if $name eq 'condvar_signal';
        return $self->_lower_condvar_op( $ast, \@args, 'condvar_broadcast' )  if $name eq 'condvar_broadcast';
        return $self->_lower_rwlock_op( $ast, \@args, 'rwlock_read_lock' )    if $name eq 'rwlock_read_lock';
        return $self->_lower_rwlock_op( $ast, \@args, 'rwlock_read_unlock' )  if $name eq 'rwlock_read_unlock';
        return $self->_lower_rwlock_op( $ast, \@args, 'rwlock_write_lock' )   if $name eq 'rwlock_write_lock';
        return $self->_lower_rwlock_op( $ast, \@args, 'rwlock_write_unlock' ) if $name eq 'rwlock_write_unlock';
        return $self->_lower_barrier_wait( $ast, \@args )                     if $name eq 'barrier_wait';
        return $self->_lower_once_op( $ast, \@args, 'once_enter' )            if $name eq 'once_enter';
        return $self->_lower_once_op( $ast, \@args, 'once_finish' )           if $name eq 'once_finish';
        return $self->_lower_semaphore_op( $ast, \@args, 'semaphore_wait' )   if $name eq 'semaphore_wait';
        return $self->_lower_semaphore_op( $ast, \@args, 'semaphore_post' )   if $name eq 'semaphore_post';
        return $self->_lower_fiber_call( $ast, \@args )                       if $name eq 'fiber_call';
        return $self->_lower_fiber_yield( $ast, \@args )                      if $name eq 'fiber_yield';
        return $self->_lower_fiber_await( $ast, \@args )                      if $name eq 'fiber_await';
        return $self->_lower_isolate_join( $ast, \@args )                     if $name eq 'isolate_join';
        return $self->_lower_thread_join( $ast, \@args )                      if $name eq 'thread_join';
        return $self->_lower_thread_detach( $ast, \@args )                    if $name eq 'thread_detach';
        return $self->_lower_thread_id( $ast, \@args )                        if $name eq 'thread_id';
        return $self->_lower_thread_yield( $ast, \@args )                     if $name eq 'thread_yield';
        return $self->_lower_thread_sleep( $ast, \@args )                     if $name eq 'thread_sleep';
        return $self->_lower_thread_is_alive( $ast, \@args )                  if $name eq 'thread_is_alive';

        # Pointer arithmetic is typed `ptr` regardless of its operands: the result is an address, not the untagged fat
        # scalar the left operand's `dynamic` type would otherwise make it. Without the explicit result type,
        # `my ptr $p = Brocken::ptr_add($any, 0)` reads the sum as a box and pulls out its payload, turning the box
        # pointer into the value it wraps (a `gc_drain` suspect has to stay a pointer).
        return $builder->build_add( $args[0], $args[1], undef, $line, $col, Brocken::Lindsay::IR::Type::ptr() ) if $name eq 'ptr_add';
        return $builder->build_sub( $args[0], $args[1], undef, $line, $col, Brocken::Lindsay::IR::Type::ptr() ) if $name eq 'ptr_sub';
        return $builder->build_icmp( 'ugt', $args[0], $args[1], undef, $line, $col )                            if $name eq 'ptr_cmp_gt';
        return $builder->build_icmp( 'ult', $args[0], $args[1], undef, $line, $col )                            if $name eq 'ptr_cmp_lt';
        return $builder->build_icmp( 'uge', $args[0], $args[1], undef, $line, $col )                            if $name eq 'ptr_cmp_ge';
        return $builder->build_icmp( 'ule', $args[0], $args[1], undef, $line, $col )                            if $name eq 'ptr_cmp_le';
        return $builder->build_icmp( 'eq', $args[0], $args[1], undef, $line, $col )                             if $name eq 'ptr_cmp_eq';
        return $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $args[0], undef, $line, $col )          if $name eq 'load_i64';

        # Load a slot as a dynamic (`Any`) value: the eight bytes are read back as the box pointer they already are,
        # with no boxing. A tag-7 list stores its elements as box pointers, so a runtime helper that hands an element
        # to a closure needs this -- reading it as `i64` and letting the uniform closure ABI box it again would wrap
        # the pointer in a second box.
        return $builder->build_load( Brocken::Lindsay::IR::Type::dynamic(), $args[0], undef, $line, $col ) if $name eq 'load_dynamic';
        if ( $name eq 'store_i64' ) {
            $builder->build_store( $args[1], $args[0], $line, $col, Brocken::Lindsay::IR::Type::i64() );
            return undef;
        }
        return $builder->build_load( Brocken::Lindsay::IR::Type::u8(), $args[0], undef, $line, $col ) if $name eq 'load_u8';
        return $builder->build_load( Brocken::Lindsay::IR::Type::i8(), $args[0], undef, $line, $col ) if $name eq 'load_i8';
        if ( $name eq 'store_i8' || $name eq 'store_u8' ) {
            $builder->build_store( $args[1], $args[0], $line, $col, Brocken::Lindsay::IR::Type::u8() );
            return undef;
        }
        return $builder->build_load( Brocken::Lindsay::IR::Type::i32(), $args[0], undef, $line, $col ) if $name eq 'load_i32';
        return $builder->build_load( Brocken::Lindsay::IR::Type::u32(), $args[0], undef, $line, $col ) if $name eq 'load_u32';
        if ( $name eq 'store_i32' || $name eq 'store_u32' ) {
            $builder->build_store( $args[1], $args[0], $line, $col, Brocken::Lindsay::IR::Type::u32() );
            return undef;
        }

        # WASI hands back an array of 32-bit linear-memory addresses. Widening one to the 64-bit pointer Brocken uses
        # everywhere else is a plain zero extension; native targets never take this path.
        if ( $name eq 'i32_to_ptr' ) {
            return $builder->build_zext( $args[0], Brocken::Lindsay::IR::Type::ptr(), undef, $line, $col );
        }

        # A boxed float has to be read as a float. load_i64 on an f64 payload hands back the bit pattern instead of the
        # value, which is what an unbox in an integer context used to see.
        return $builder->build_load( Brocken::Lindsay::IR::Type::f64(), $args[0], undef, $line, $col ) if $name eq 'load_f64';
        if ( $name eq 'store_f64' ) {
            $builder->build_store( $args[1], $args[0], $line, $col, Brocken::Lindsay::IR::Type::f64() );
            return undef;
        }
        return $builder->build_load( Brocken::Lindsay::IR::Type::u16(), $args[0], undef, $line, $col ) if $name eq 'load_u16';
        if ( $name eq 'store_u16' ) {
            $builder->build_store( $args[1], $args[0], $line, $col, Brocken::Lindsay::IR::Type::u16() );
            return undef;
        }
        return $builder->build_add( $args[0], $args[1], undef, $line, $col ) if $name eq 'i64_add';
        return $builder->build_sub( $args[0], $args[1], undef, $line, $col ) if $name eq 'i64_sub';
        return $builder->build_and( $args[0], $args[1], undef, $line, $col ) if $name eq 'band';
        return $builder->build_or( $args[0], $args[1], undef, $line, $col )  if $name eq 'bor';
        return $builder->build_xor( $args[0], $args[1], undef, $line, $col ) if $name eq 'bxor';
        if ( $name eq 'shl' || $name eq 'shr' ) {
            return $self->_emit_shift_ir( $name eq 'shl' ? '<<' : '>>', $args[0], $args[1], $line, $col, $ast, $name eq 'shr' ? 1 : 0 );
        }
        if ( $name eq 'syscall' ) {
            $self->_emit_cap_check( $Brocken::CAP_FFI // 16, $line, $col );
            return $builder->build_syscall( \@args, undef, $line, $col );
        }
        if ( $name eq 'syscall_by_name' ) {
            my $name_ast = $ast->args->[0];
            Carp::croak( "First argument to syscall_by_name must be a string literal at " . $self->_loc($ast) )
                unless $name_ast->isa('Brocken::Katsuro::AST::Expr::Const') && $name_ast->type eq 'String';
            Carp::croak( "syscall_by_name requires a platform to resolve syscall names at " . $self->_loc($ast) ) unless $platform;
            my $syscall_name = $name_ast->value;
            my $syscall_num  = $platform->syscall($syscall_name);
            Carp::croak( "Unknown syscall name '$syscall_name' at " . $self->_loc($ast) ) unless defined $syscall_num;
            my @syscall_args = ( Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $syscall_num ) );
            for my $i ( 1 .. $#args ) {
                push @syscall_args, $args[$i];
            }
            $self->_emit_cap_check( $Brocken::CAP_FFI // 16, $line, $col );
            return $builder->build_syscall( \@syscall_args, undef, $line, $col );
        }
        if ( $name eq 'libc' ) {
            Carp::croak( "Brocken::libc(...) has been replaced by an Affix-style declaration at " .
                    $self->_loc($ast) . "; write `sub name(Type \\\$x) :returns(Type) :affix(libc(), 'symbol');` and call `name(\\\$x)`" );
        }
        if ( $name eq 'heap_base' ) {
            my $hb = $symbols->{'__heap_base'} or Carp::croak( "heap_base intrinsic requires __heap_base symbol at " . $self->_loc($ast) );
            return $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $hb, undef, $line, $col );
        }

        # Heap geometry is defined once in Brocken::ICB; core.brocken reaches it through these intrinsics instead of
        # hardcoding the ICB size and the block trailer offsets a second time.
        if ( $name eq 'icb_size' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::SIZE() );
        }
        if ( $name eq 'icb_shared_heap' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::SHARED_HEAP() );
        }
        if ( $name eq 'icb_shared_lock' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::SHARED_LOCK() );
        }
        if ( $name eq 'icb_shared_lock_owner' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::SHARED_LOCK_OWNER() );
        }
        if ( $name eq 'icb_shared_lock_depth' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::SHARED_LOCK_DEPTH() );
        }
        if ( $name eq 'icb_thread_id' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::THREAD_ID() );
        }
        if ( $name eq 'process_ptr_size' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $target_is_wasm ? 4 : 8 );
        }
        if ( $name eq 'process_state_is_wasi' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $target_is_wasm ? 1 : 0 );
        }
        if ( $name eq 'icb_process_argc' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::PROCESS_ARGC() );
        }
        if ( $name eq 'icb_process_argv' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::PROCESS_ARGV() );
        }
        if ( $name eq 'icb_process_envc' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::PROCESS_ENVC() );
        }
        if ( $name eq 'icb_process_envp' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::PROCESS_ENVP() );
        }
        if ( $name eq 'icb_process_argv_value' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::PROCESS_ARGV_VALUE() );
        }
        if ( $name eq 'icb_process_env_value' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::PROCESS_ENV_VALUE() );
        }
        if ( $name eq 'icb_unwind_ip' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::UNWIND_IP() );
        }
        if ( $name eq 'icb_unwind_fp' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::UNWIND_FP() );
        }
        if ( $name eq 'icb_unwind_landing' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::UNWIND_LANDING() );
        }
        if ( $name eq 'icb_unwind_frame_size' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::UNWIND_FRAME_SIZE() );
        }
        if ( $name eq 'icb_unwind_action' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::UNWIND_ACTION() );
        }
        if ( $name eq 'icb_unwind_exception' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::UNWIND_EXCEPTION() );
        }
        if ( $name eq 'block_size' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::BLOCK_SIZE() );
        }
        if ( $name eq 'block_live_count_offset' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::BLOCK_LIVE_COUNT_OFFSET() );
        }
        if ( $name eq 'block_next_free_offset' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => Brocken::ICB::BLOCK_NEXT_FREE_OFFSET() );
        }
        if ( $name eq 'frame_addr' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 ) if $target_is_wasm;
            return $builder->build_frame_addr( undef, $line, $col );
        }
        if ( $name eq 'func_addr' ) {
            my $sym_ast = $ast->args->[0];
            Carp::croak( "Argument to func_addr must be a string literal at " . $self->_loc($ast) )
                unless $sym_ast && $sym_ast->isa('Brocken::Katsuro::AST::Expr::Const') && $sym_ast->type eq 'String';
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 ) if $target_is_wasm;
            return $builder->build_func_addr( $sym_ast->value, undef, $line, $col );
        }
        if ( $name eq 'rodata_addr' ) {
            my $sym_ast = $ast->args->[0];
            Carp::croak( "Argument to rodata_addr must be a string literal at " . $self->_loc($ast) )
                unless $sym_ast && $sym_ast->isa('Brocken::Katsuro::AST::Expr::Const') && $sym_ast->type eq 'String';
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 ) if $target_is_wasm;
            return Brocken::Lindsay::IR::RodataRef->new( label => $sym_ast->value, bytes => '', type => Brocken::Lindsay::IR::Type::ptr() );
        }

        # The native unwinder is enabled for x86-64 ELF (libgcc) and x86-64 PE (SEH). The same runtime source is lowered
        # for every target, so these selectors resolve at compile time and non-native targets keep only the SJLJ helpers.
        my $i64 = Brocken::Lindsay::IR::Type::i64();
        my $ptr = Brocken::Lindsay::IR::Type::ptr();
        if ( $name eq 'native_eh' ) {
            return Brocken::Lindsay::IR::Constant->new( type => $i64, value => $self->_native_eh_active ? 1 : 0 );
        }
        if ( $name eq 'unwind_raise' || $name eq 'unwind_resume' ) {
            return Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) unless $self->_native_eh_active;
            my $rname = $name eq 'unwind_raise' ? $self->_native_raise_helper : $self->_native_resume_helper;
            my $fn    = $self->_reflect_runtime( $rname, $ast, $line, $col );
            return $builder->build_call( $fn, [ $args[0] ], undef, $line, $col );
        }
        if ( $name eq 'sjlj_longjmp' ) {
            return Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) if $self->_native_eh_active;
            my $fn = $self->_ensure_extern( 'longjmp', $i64, [ $ptr, $i64 ] );
            return $builder->build_call( $fn, [ $args[0], $args[1] ], undef, $line, $col );
        }
        if ( $name eq 'unwind_resume_frame' ) {

            # Both dispatchers keep the saved exception object as the unwind cursor, so no separate IP/FP/frame-size
            # handoff is needed. The extra arguments are accepted for source compatibility but unused on this backend.
            return Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) unless $self->_native_eh_active;
            my $fn = $self->_reflect_runtime( $self->_native_resume_helper, $ast, $line, $col );
            return $builder->build_call( $fn, [ $args[3] ], undef, $line, $col );
        }

        # Synchronisation primitives backing the runtime's bounded channels. These are runtime plumbing rather than
        # user-facing FFI, so they deliberately skip the capability gate. The same source runs on three very different
        # platforms: pthread mutexes/condvars on POSIX, SRWLOCK/CONDITION_VARIABLE on Windows, and no-ops on Wasm
        # (single-threaded). The selectors resolve here, at compile time, so no platform branch survives into the binary.
        if ( $name =~ /^(mutex_init|mutex_lock|mutex_unlock|cond_init|cond_wait|cond_signal|cond_broadcast)$/ ) {
            my $op  = $1;
            my $i64 = Brocken::Lindsay::IR::Type::i64();
            return Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) if $target_is_wasm;
            my @call_args = @args;
            my $fname;
            if ( $target_platform && $target_platform->is_windows ) {
                $fname = {
                    mutex_init     => undef,                           # an SRWLOCK needs no constructor; the zeroed CCB is already valid
                    mutex_lock     => 'AcquireSRWLockExclusive',
                    mutex_unlock   => 'ReleaseSRWLockExclusive',
                    cond_init      => 'InitializeConditionVariable',
                    cond_wait      => 'SleepConditionVariableSRW',
                    cond_signal    => 'WakeConditionVariable',
                    cond_broadcast => 'WakeAllConditionVariable'
                }->{$op};
                if ( $op eq 'cond_wait' ) {
                    push @call_args, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0xFFFFFFFF );    # INFINITE
                    push @call_args, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 );             # exclusive
                }
            }
            else {
                $fname = {
                    mutex_init     => 'pthread_mutex_init',
                    mutex_lock     => 'pthread_mutex_lock',
                    mutex_unlock   => 'pthread_mutex_unlock',
                    cond_init      => 'pthread_cond_init',
                    cond_wait      => 'pthread_cond_wait',
                    cond_signal    => 'pthread_cond_signal',
                    cond_broadcast => 'pthread_cond_broadcast'
                }->{$op};
                push @call_args, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) if $op eq 'mutex_init' || $op eq 'cond_init';
            }
            return Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ) unless defined $fname;
            my $extern_fn = Brocken::Lindsay::IR::Function->new( name => $fname, return_type => $i64, params => [] );
            return $builder->build_call( $extern_fn, \@call_args, undef, $line, $col );
        }

        # Bounded channels. `chan` is the source-level name for the CCB handle; it lowers to the same IR pointer as a
        # raw `ptr`, so both spellings remain accepted while new code can name the handle precisely. The value-taking
        # forms return void so a bare `Brocken::chan_send(...)` statement cannot be mistaken for an owned return value.
        if ( $name =~ /^chan_(?:send|recv|close|try_send|try_recv)$/ ) {
            Carp::croak( "The first argument to Brocken::$name must be a chan handle at " . $self->_loc($ast) )
                unless @args && $args[0]->type && $args[0]->type->kind eq 'ptr';
        }
        if ( $name =~ /^chan_(?:create|create_shared|send|recv|close|try_send|try_recv)$/ ) {
            $self->_emit_cancel_check( $line, $col );
        }
        if ( $name eq 'chan_create' ) {
            return $builder->build_chan_create( $args[0], undef, $line, $col );
        }
        if ( $name eq 'chan_create_shared' ) {
            return $builder->build_chan_create_shared( $args[0], undef, $line, $col );
        }
        if ( $name eq 'chan_send' ) {
            $builder->build_chan_send( $args[0], $args[1], $line, $col );
            return undef;
        }
        if ( $name eq 'chan_recv' ) {
            return $builder->build_chan_recv( $args[0], undef, $line, $col );
        }
        if ( $name eq 'chan_close' ) {
            $builder->build_chan_close( $args[0], $line, $col );
            return undef;
        }
        if ( $name eq 'chan_try_send' ) {
            return $builder->build_chan_try_send( $args[0], $args[1], undef, $line, $col );
        }
        if ( $name eq 'chan_try_recv' ) {
            return $builder->build_chan_try_recv( $args[0], undef, $line, $col );
        }
        Carp::croak( "Unknown intrinsic '$name' at " . $self->_loc($ast) );
    }

    # == builtin:: namespace ==
    # Mirrors Perl's `builtin` pragma: utility functions present in the interpreter and callable by their
    # fully-qualified `builtin::NAME` name. Pure value builtins lower to a constant or an op; the weak-reference
    # builtins (`weaken`, `unweaken`, `is_weak`) operate on a variable's ownership rather than its value. Brocken has
    # no dynamic value provenance and no taint model, so a few of Perl's builtins are intentionally absent (see
    # docs/spec.md, `builtin::`).
    method lower_builtin( $name, $ast ) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i1(), value => 1 ) if $name eq 'true';
        return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i1(), value => 0 ) if $name eq 'false';

        # There is no taint model: a value is never tainted. The argument is still evaluated for side effects.
        if ( $name eq 'is_tainted' ) {
            $self->lower_expression( $ast->args->[0] ) if $ast->args->@*;
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i1(), value => 0 );
        }
        return $self->lower_weaken_builtin( $name, $ast, $line, $col ) if $name eq 'weaken' || $name eq 'unweaken' || $name eq 'is_weak';
        return $self->lower_reflect_builtin( $name, $ast, $line, $col )
            if $name eq 'is_bool'        ||
            $name eq 'created_as_string' ||
            $name eq 'created_as_number' ||
            $name eq 'stringify'         ||
            $name eq 'numify'            ||
            $name eq 'reftype'           ||
            $name eq 'blessed'           ||
            $name eq 'refaddr';
        return $self->lower_round_builtin( $name, $ast, $line, $col )         if $name eq 'ceil' || $name eq 'floor';
        return $self->lower_special_float_builtin( $name, $ast, $line, $col ) if $name eq 'inf'  || $name eq 'nan';
        return $self->lower_trim_builtin( $ast, $line, $col )                 if $name eq 'trim';
        return $self->lower_indexed_builtin( $ast, $line, $col )              if $name eq 'indexed';
        return $self->lower_caller_builtin( $ast, $line, $col )               if $name eq 'caller';
        return $self->lower_backtrace_builtin( $ast, $line, $col )            if $name eq 'backtrace';
        return $self->lower_backtrace_string_builtin( $ast, $line, $col )     if $name eq 'backtrace_string';
        Carp::croak( "Unknown builtin 'builtin::$name' at " . $self->_loc($ast) );
    }

    # `caller($frame)` is context-sensitive like Perl's: scalar context yields the caller package, list context yields
    # the eleven documented fields. Both forms are answered by runtime helpers that walk the native FP chain, so the
    # runtime frames that implement the builtin are invisible to the numbering.
    method lower_caller_builtin( $ast, $line, $col ) {
        my @args = $ast->args->@*;
        Carp::croak( "builtin::caller expects at most one argument at " . $self->_loc($ast) ) if @args > 1;

        # Capture the caller's context before lowering the frame argument: a literal argument is not itself a list
        # position, and lowering it clears the flag that tells us which runtime helper to call.
        my $list  = $_list_ctx || ( defined($_want_override) && $_want_override == 2 );
        my $frame = @args ? $self->lower_expression( $args[0] ) : $self->_const_i64(0);
        my $hb    = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
        my $fn    = $self->_reflect_runtime( $list ? 'rt_caller_list' : 'rt_caller_package', $ast, $line, $col );
        return $builder->build_call( $fn, [ $hb, $frame ], undef, $line, $col );
    }

    # `builtin::backtrace` returns a tag-7 list with five boxed fields per frame: subroutine, package, file, line,
    # column. `builtin::backtrace_string` returns the same frames in the human-readable form rt_print_backtrace uses.
    method lower_backtrace_builtin( $ast, $line, $col ) {
        my @args = $ast->args->@*;
        Carp::croak( "builtin::backtrace expects at most two arguments at " . $self->_loc($ast) ) if @args > 2;
        my $skip = @args > 0 ? $self->lower_expression( $args[0] ) : $self->_const_i64(0);
        my $max  = @args > 1 ? $self->lower_expression( $args[1] ) : $self->_const_i64(64);
        my $hb   = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
        my $fn   = $self->_reflect_runtime( 'rt_backtrace_flat', $ast, $line, $col );
        return $builder->build_call( $fn, [ $hb, $skip, $max ], undef, $line, $col );
    }

    method lower_backtrace_string_builtin( $ast, $line, $col ) {
        my @args = $ast->args->@*;
        Carp::croak( "builtin::backtrace_string expects at most two arguments at " . $self->_loc($ast) ) if @args > 2;
        my $skip = @args > 0 ? $self->lower_expression( $args[0] ) : $self->_const_i64(0);
        my $max  = @args > 1 ? $self->lower_expression( $args[1] ) : $self->_const_i64(64);
        my $hb   = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
        my $fn   = $self->_reflect_runtime( 'rt_backtrace_string', $ast, $line, $col );
        return $builder->build_call( $fn, [ $hb, $skip, $max ], undef, $line, $col );
    }

    # `builtin::weaken`/`unweaken`/`is_weak` take a variable, not a value. Weakness is a static property of the
    # storage (like a `:weak` field or local): a weak slot stores without taking a reference and is skipped by the
    # scope-exit release. `weaken` drops the reference the variable currently holds, so an object it alone owned may
    # be freed and leave the slot dangling -- the documented weak hazard; Brocken has no weak-ref hook that could null
    # it. `unweaken` re-takes a reference. `is_weak` folds to a compile-time boolean.
    method lower_weaken_builtin( $name, $ast, $line, $col ) {
        my $arg = $ast->args->[0];
        Carp::croak( "builtin::$name expects a variable argument at " . $self->_loc($ast) )
            unless $arg && $arg->isa('Brocken::Katsuro::AST::Expr::Var');
        my $vname = $arg->name;
        my $addr  = $symbols->{$vname};
        Carp::croak( "Undefined variable '$vname' for builtin::$name at " . $self->_loc($ast) ) unless $addr;
        if ( $name eq 'is_weak' ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i1(), value => ( $weak_var->{$vname} ? 1 : 0 ) );
        }
        if ( $name eq 'weaken' ) {
            return undef if $weak_var->{$vname};
            if ( $needs_rc->{$vname} ) {
                my $hb = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
                $self->_emit_rc_release( $vname, $hb );
                $self->_forget_rc($vname);
            }
            $weak_var->{$vname} = 1;
            return undef;
        }

        # unweaken: re-take a reference to the value the variable currently holds.
        return undef unless $weak_var->{$vname};
        delete $weak_var->{$vname};
        my $loaded = $builder->build_load( $addr->allocated_type // Brocken::Lindsay::IR::Type::ptr(), $addr, undef, $line, $col );
        $self->_build_incref( $loaded, $line, $col );
        if ( my $class = $var_class->{$vname} ) {
            $self->_note_class( $vname, $class );
        }
        else {
            $self->_note_rc($vname);
        }
        return undef;
    }

    # == builtin:: reflection ==
    # Perl's `builtin` reflection helpers inspect a value's type. Brocken is statically typed, so a value whose IR
    # type is known answers at compile time (a class pointer uses its statically-known class). A value typed `Any`
    # is a runtime box, so the answer is read from the box header: `box_tag` returns the tag every box carries --
    # 1/2 narrow/wide int, 3 float, 4 pointer (String or class instance), 6 i128, 7/9 array, 8 hash. A box carries
    # only the tag, not a class id, so a boxed class instance is indistinguishable from a boxed String or bare
    # pointer. What Brocken cannot recover from a box is the fine-grained Perl provenance: a bool box and a
    # narrow-int box share tag 1, and a String box and a boxed instance share tag 4. Those cases are documented in
    # docs/spec.md.
    method lower_reflect_builtin( $name, $ast, $line, $col ) {
        my $arg = $ast->args->[0];
        Carp::croak( "builtin::$name expects an argument at " . $self->_loc($ast) ) unless $arg;
        my $val  = $self->lower_expression($arg);
        my $kind = $val->type->kind;
        if ( $name eq 'is_bool' ) {
            return $self->_icmp_eq_i64( $self->_reflect_box_tag( $val, $line, $col ), 1, $line, $col ) if $kind eq 'dynamic';
            my $is_bool = $kind eq 'int' && $val->type->bits == 1 ? 1 : 0;
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i1(), value => $is_bool );
        }
        if ( $name eq 'created_as_number' ) {
            if ( $kind eq 'dynamic' ) {
                my $tag = $self->_reflect_box_tag( $val, $line, $col );
                my $low = $builder->build_or( $self->_icmp_eq_i64( $tag, 1, $line, $col ), $self->_icmp_eq_i64( $tag, 2, $line, $col ), undef, $line,
                    $col );
                my $high = $builder->build_or( $self->_icmp_eq_i64( $tag, 3, $line, $col ), $self->_icmp_eq_i64( $tag, 6, $line, $col ), undef, $line,
                    $col );
                return $builder->build_or( $low, $high, undef, $line, $col );
            }
            my $is_num = ( $kind eq 'int' || $kind eq 'float' ) ? 1 : 0;
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i1(), value => $is_num );
        }
        if ( $name eq 'created_as_string' ) {
            return $self->_icmp_eq_i64( $self->_reflect_box_tag( $val, $line, $col ), 4, $line, $col ) if $kind eq 'dynamic';
            my $is_str = $kind eq 'ptr' && !defined $self->_reflect_static_class($arg) ? 1 : 0;
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i1(), value => $is_str );
        }
        if ( $name eq 'refaddr' ) {
            return $self->_reflect_ptr_to_u64( $val, $line, $col ) if $kind eq 'dynamic' || $kind eq 'ptr';
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::u64(), value => 0 );
        }
        if ( $name eq 'reftype' ) {
            my $scalar = $self->_reflect_rodata('SCALAR');
            return $scalar                         if $kind eq 'int' || $kind eq 'float';
            return $self->_reflect_rodata('ARRAY') if $kind eq 'list';
            return $self->_reflect_rodata('HASH')  if $kind eq 'hash';
            if ( $kind eq 'ptr' ) {
                return defined $self->_reflect_static_class($arg) ? $self->_reflect_rodata('OBJECT') : $scalar;
            }
            if ( $kind eq 'dynamic' ) {
                my $tag = $self->_reflect_box_tag( $val, $line, $col );
                my $is_arr
                    = $builder->build_or( $self->_icmp_eq_i64( $tag, 7, $line, $col ), $self->_icmp_eq_i64( $tag, 9, $line, $col ), undef, $line,
                    $col );
                my $is_hash = $self->_icmp_eq_i64( $tag, 8, $line, $col );
                my $type    = $builder->build_select( $is_hash, $self->_reflect_rodata('HASH'), $scalar, undef, $line, $col );
                $type = $builder->build_select( $is_arr, $self->_reflect_rodata('ARRAY'), $type, undef, $line, $col );
                return $type;
            }
            return $scalar;
        }
        if ( $name eq 'blessed' ) {
            my $class = $self->_reflect_static_class($arg);
            return $self->_reflect_rodata($class) if defined $class;

            # A box's class id cannot be turned back into a name: the runtime carries no class-name table. An `Any`
            # holding an instance is reported as undef, as a non-object always is.
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
        }
        if ( $name eq 'stringify' ) {
            return $self->_stringify_value( $val, $ast, $line, $col );
        }
        if ( $name eq 'numify' ) {

            # A String numifies by parsing its leading number, the way Perl's string-to-number conversion does. The
            # runtime has no such helper, so `numify` calls the C library's `strtod` directly, the way `_stringify`
            # calls `sprintf` for a float.
            my $str_to_f64 = sub ($ptr_val) {
                my $fn = Brocken::Lindsay::IR::Function->new(
                    name        => $self->_crt_name('strtod'),
                    return_type => Brocken::Lindsay::IR::Type::f64(),
                    params      => [
                        Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr() ),
                        Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr() )
                    ]
                );
                my $null = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
                return $builder->build_call( $fn, [ $ptr_val, $null ], undef, $line, $col );
            };
            if ( $kind eq 'dynamic' ) {
                my $tag      = $self->_reflect_box_tag( $val, $line, $col );
                my $is_float = $self->_icmp_eq_i64( $tag, 3, $line, $col );
                my $is_str   = $self->_icmp_eq_i64( $tag, 4, $line, $col );
                my $f        = $builder->build_call( $self->_reflect_runtime( 'unbox_f64', $ast, $line, $col ), [$val], undef, $line, $col );
                my $i        = $builder->build_call( $self->_reflect_runtime( 'unbox_i64', $ast, $line, $col ), [$val], undef, $line, $col );
                my $fi       = $self->maybe_convert_type( $i, Brocken::Lindsay::IR::Type::f64(), $line, $col );
                my $num      = $builder->build_select( $is_float, $f, $fi, undef, $line, $col );
                my $pstr     = $builder->build_call( $self->_reflect_runtime( 'unbox_ptr', $ast, $line, $col ), [$val], undef, $line, $col );

                # Both select arms are evaluated, and `strtod` dereferences its pointer, so a non-string payload (an
                # integer or float box) must not be handed through raw: `strtod(42, NULL)` reads address 42 and traps.
                # A non-string box parses the empty string instead, and the select discards that zero.
                my $empty = $self->_reflect_rodata('');
                my $safe  = $builder->build_select( $is_str, $pstr, $empty, undef, $line, $col );
                my $snum  = $str_to_f64->($safe);
                return $builder->build_select( $is_str, $snum, $num, undef, $line, $col );
            }
            return $val                                                                              if $kind eq 'float';
            return $self->maybe_convert_type( $val, Brocken::Lindsay::IR::Type::f64(), $line, $col ) if $kind eq 'int';
            return $str_to_f64->($val) if $kind eq 'ptr' && !defined $self->_reflect_static_class($arg);
            Carp::croak(
                "builtin::numify cannot convert a " . ( $kind eq 'ptr' ? 'class instance' : $kind ) . " to a number at " . $self->_loc($ast) );
        }
        Carp::croak( "Unknown builtin 'builtin::$name' at " . $self->_loc($ast) );
    }

    # == builtin:: rounding ==
    # `ceil`/`floor` answer an `i64` for any numeric argument. An integer argument is already integral, so it passes
    # through. For a float, `fptosi` truncates toward zero, which is exactly right when the value is already
    # integral and off by one in the direction the rounding wants otherwise -- so the truncated value is converted
    # back and compared, and adjusted by one only when it lands on the wrong side. Doing it in the IR rather than
    # calling libm keeps the linker free of a `-lm` dependency (`ceil`/`floor` are not libc symbols) and covers every
    # backend through the same `fptosi`/`sitofp`/`fcmp` it already supports. A value too large for an `i64` is
    # undefined, the same range limit every integer conversion has.
    method lower_round_builtin( $name, $ast, $line, $col ) {
        my $arg = $ast->args->[0];
        Carp::croak( "builtin::$name expects a numeric argument at " . $self->_loc($ast) ) unless $arg;
        my $val         = $self->lower_expression($arg);
        my $kind        = $val->type->kind;
        my $round_float = sub ($f) {
            my $trunc   = $builder->build_fptosi( $f, Brocken::Lindsay::IR::Type::i64(), undef, $line, $col );
            my $trunc_f = $builder->build_sitofp( $trunc, Brocken::Lindsay::IR::Type::f64(), undef, $line, $col );
            my $cmp     = $name eq 'ceil' ? $builder->build_icmp( 'lt', $trunc_f, $f, undef, $line, $col ) :
                $builder->build_icmp( 'gt', $trunc_f, $f, undef, $line, $col );
            my $one = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 );
            my $adj
                = $name eq 'ceil' ? $builder->build_add( $trunc, $one, undef, $line, $col ) : $builder->build_sub( $trunc, $one, undef, $line, $col );
            return $builder->build_select( $cmp, $adj, $trunc, undef, $line, $col );
        };
        if ( $kind eq 'int' ) {
            return $self->maybe_convert_type( $val, Brocken::Lindsay::IR::Type::i64(), $line, $col );
        }
        if ( $kind eq 'float' ) {
            if ( $val->isa('Brocken::Lindsay::IR::Constant') ) {
                my $v   = $val->value;
                my $int = int($v);
                $int -= 1 if $name eq 'floor' && $int > $v;
                $int += 1 if $name eq 'ceil'  && $int < $v;
                return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $int );
            }
            return $round_float->($val);
        }
        if ( $kind eq 'dynamic' ) {

            # A float box rounds; an int box is returned as-is. `unbox_f64` would widen a large integer to a double
            # and lose bits beyond 2^53, so the tag selects between the rounded float and the untouched integer
            # rather than routing everything through the float path.
            my $tag      = $self->_reflect_box_tag( $val, $line, $col );
            my $is_float = $self->_icmp_eq_i64( $tag, 3, $line, $col );
            my $f        = $builder->build_call( $self->_reflect_runtime( 'unbox_f64', $ast, $line, $col ), [$val], undef, $line, $col );
            my $i        = $builder->build_call( $self->_reflect_runtime( 'unbox_i64', $ast, $line, $col ), [$val], undef, $line, $col );
            return $builder->build_select( $is_float, $round_float->($f), $i, undef, $line, $col );
        }
        Carp::croak( "builtin::$name cannot round a $kind at " . $self->_loc($ast) );
    }

    # == builtin:: inf / nan ==
    # `inf`/`nan` return an `f64`. An optional sign argument picks the sign of the infinity; a non-constant sign is
    # honoured as a runtime comparison (the argument is a sign, exactly as Perl treats it), and `nan` ignores its
    # sign but still evaluates the argument for side effects. The values are the floating-point infinities and a
    # quiet NaN, which the backends pack from the constant's bits (`Inf`/`NaN` survive `pack 'd'`).
    method lower_special_float_builtin( $name, $ast, $line, $col ) {
        state $POS_INF = 9**9**9;
        state $NEG_INF = -( 9**9**9 );
        state $NAN     = ( 9**9**9 ) - ( 9**9**9 );
        my $f64 = sub ($v) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::f64(), value => $v );
        };
        my $arg = $ast->args->[0];
        if ( $name eq 'nan' ) {
            $self->lower_expression($arg) if $arg;
            return $f64->($NAN);
        }
        return $f64->($POS_INF) unless $arg;
        my $val = $self->lower_expression($arg);
        return $f64->( $val->value < 0 ? $NEG_INF : $POS_INF ) if $val->isa('Brocken::Lindsay::IR::Constant');
        $val = $self->maybe_convert_type( $val, Brocken::Lindsay::IR::Type::f64(), $line, $col ) if $val->type->kind eq 'dynamic';
        my $zero = Brocken::Lindsay::IR::Constant->new( type => $val->type, value => 0 );

        # The ordering predicate is spelled per type: a float uses the plain `lt`, an integer the signed/unsigned
        # `slt`/`ult` the comparison lowering uses. A bare `lt` on an integer operand is a predicate no `set`
        # condition names, so it silently produced a `set` with no suffix.
        my $pred = $val->type->kind eq 'float' ? 'lt' : ( $val->type->is_signed ? 'slt' : 'ult' );
        my $neg  = $builder->build_icmp( $pred, $val, $zero, undef, $line, $col );
        return $builder->build_select( $neg, $f64->($NEG_INF), $f64->($POS_INF), undef, $line, $col );
    }

    # == builtin:: trim ==
    # A fresh string with leading and trailing ASCII whitespace removed. Brocken strings are byte strings, so the
    # Unicode whitespace Perl's `trim` also strips is out of reach (the runtime helper matches ASCII `\s`). A static
    # String is a plain pointer; a boxed string contributes its pointer payload, with a non-string box collapsing to
    # the empty string because both `select` arms are evaluated and the runtime would otherwise read a non-pointer
    # payload as characters.
    method lower_trim_builtin( $ast, $line, $col ) {
        my $arg = $ast->args->[0];
        Carp::croak( "builtin::trim expects an argument at " . $self->_loc($ast) ) unless $arg;
        my $val  = $self->lower_expression($arg);
        my $kind = $val->type->kind;
        my $hb
            = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col ) :
            undef;
        Carp::croak( "builtin::trim requires __heap_base at " . $self->_loc($ast) ) unless $hb;
        my $trim_fn = $self->_reflect_runtime( 'str_trim', $ast, $line, $col );
        if ( $kind eq 'ptr' && !defined $self->_reflect_static_class($arg) ) {
            return $builder->build_call( $trim_fn, [ $hb, $val ], undef, $line, $col );
        }
        if ( $kind eq 'dynamic' ) {
            my $tag    = $self->_reflect_box_tag( $val, $line, $col );
            my $is_str = $self->_icmp_eq_i64( $tag, 4, $line, $col );
            my $pstr   = $builder->build_unbox( $val, Brocken::Lindsay::IR::Type::ptr(), undef, $line, $col );
            my $safe   = $builder->build_select( $is_str, $pstr, $self->_reflect_rodata(''), undef, $line, $col );
            return $builder->build_call( $trim_fn, [ $hb, $safe ], undef, $line, $col );
        }
        Carp::croak( "builtin::trim cannot trim a " . ( $kind eq 'ptr' ? 'class instance' : $kind ) . " at " . $self->_loc($ast) );
    }

    # == builtin:: indexed ==
    # `builtin::indexed LIST` returns a flat list of `(index, value)` pairs: 0, e0, 1, e1, ... A `for my ($i, $v)`
    # loop then walks it two slots at a time. `LIST` is the argument list, so `builtin::indexed(10, 20)` is two pairs;
    # a single parenthesized list is flattened, and a single array variable is unrolled into its elements (which needs
    # a compile-time length, since the pair list is built as straight-line stores and cannot grow at runtime).
    method lower_indexed_builtin( $ast, $line, $col ) {
        my @args = $ast->args->@*;
        my @elements;
        if ( @args == 1 && $self->_is_local_array( $args[0] ) ) {
            @elements = $self->_array_element_exprs( $args[0], $line, $col );
        }
        elsif ( @args == 1 && $args[0]->isa('Brocken::Katsuro::AST::Expr::List') ) {
            @elements = $args[0]->elements->@*;
        }
        else {
            @elements = @args;
        }
        my @flat;
        for my $i ( 0 .. $#elements ) {
            push @flat, Brocken::Katsuro::AST::Expr::Const->new( file => $ast->file, line => $line, col => $col, value => $i, type => 'Int' );
            push @flat, $elements[$i];
        }
        return $self->lower_list_expr( Brocken::Katsuro::AST::Expr::List->new( file => $ast->file, line => $line, col => $col, elements => \@flat ) );
    }

    # A `builtin::` reflection helper that inspects a runtime box reads its header tag. `box_tag` is a runtime
    # function because the header layout is the runtime's business, not the front end's.
    method _reflect_box_tag( $val, $line, $col ) {
        return $builder->build_call( $self->_reflect_runtime( 'box_tag', undef, $line, $col ), [$val], undef, $line, $col );
    }

    method _reflect_runtime( $name, $ast = undef, $line = 0, $col = 0 ) {
        my $fn = $functions->{ 'Brocken::Runtime::' . $name };
        Carp::croak("Runtime function $name not found at line $line, col $col") unless $fn;
        return $fn;
    }

    method _icmp_eq_i64( $lhs, $n, $line, $col ) {
        return $builder->build_icmp( 'eq', $lhs, Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $n ),
            undef, $line, $col );
    }

    # A plain i64 literal, for call arguments that are fixed counts/flags rather than lowered expressions.
    method _const_i64($n) {
        return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $n );
    }

    # The front end has no pointer-to-integer cast. Storing the pointer into a stack slot and reading it back as a
    # u64 is the same bits, which is all `refaddr` needs.
    method _reflect_ptr_to_u64( $val, $line, $col ) {
        my $slot = $builder->build_alloca( Brocken::Lindsay::IR::Type::u64(), undef, undef, $line, $col );
        $builder->build_store( $val, $slot, $line, $col );
        return $builder->build_load( Brocken::Lindsay::IR::Type::u64(), $slot, undef, $line, $col );
    }

    method _reflect_rodata($str) {
        my ( $label, $bytes ) = $self->_intern_rodata( $str . "\0" );
        return Brocken::Lindsay::IR::RodataRef->new( label => $label, bytes => $bytes, type => Brocken::Lindsay::IR::Type::ptr() );
    }

    # The static class of an argument, or undef. `_expr_class` croaks on an unresolved bareword class, which a
    # reflection helper must treat as "not a class" rather than as a compile error.
    method _reflect_static_class($arg) {
        return undef
            unless $arg->isa('Brocken::Katsuro::AST::Expr::Var') ||
            $arg->isa('Brocken::Katsuro::AST::Expr::Call') ||
            $arg->isa('Brocken::Katsuro::AST::Expr::MethodCall');
        my $class = eval { $self->_expr_class($arg) };
        return $class;
    }

    # Condition conversion
    # Reduce a value to a 1-bit truth value: Perl truthiness for a boxed value (`is_truthy`, so `"0"`, `""`, `0.0`, and
    # a null box are false), or a `!= 0`/`!= 0.0` comparison for a native int/float/bool. Shared by `&&`/`||` and, in
    # spirit, by `as_condition`.
    method _truthy_i1( $side, $line, $col ) {
        if ( $side->type->kind eq 'dynamic' ) {
            my $fn   = $functions->{'Brocken::Runtime::is_truthy'} or Carp::croak("Runtime function is_truthy not found at line $line, col $col");
            my $t    = $builder->build_call( $fn, [$side], undef, $line, $col );
            my $zero = Brocken::Lindsay::IR::Constant->new( type => $t->type, value => 0 );
            return $builder->build_icmp( 'ne', $t, $zero, undef, $line, $col );
        }
        my $zero = Brocken::Lindsay::IR::Constant->new( type => $side->type, value => $side->type->kind eq 'float' ? 0.0 : 0 );
        return $builder->build_icmp( 'ne', $side, $zero, undef, $line, $col );
    }

    method as_condition( $val, $line = 0, $col = 0 ) {

        # A value already of boolean type is used as-is, except a constant: the encoders resolve only registers and
        # memory for a branch or select operand, so a literal condition -- `if (true)`, `if (false)`, or a `defined` on
        # a native scalar, which folds to a constant true -- is materialized as a comparison of itself against zero
        # instead of reaching the encoder as an immediate.
        return $val if $val->type->bits == 1 && !( ref $val && $val->isa('Brocken::Lindsay::IR::Constant') );

        # A dynamic value is tested with the runtime's Perl-truthiness helper rather than a blind unbox: `0`, `0.0`, "",
        # "0", and a null box are false, while "00", "0.0", 0.5, and any reference are true. Unboxing first would also
        # fault on a null box (`if (undef)`), because the payload readers dereference the box pointer.
        return $self->_truthy_i1( $val, $line, $col );
    }

    # Type conversion helper
    # Convert the bit pattern of an i64 as an unsigned integer to f64. The backend only has a signed `sitofp`, so a set
    # top bit becomes negative; adding 2**64 when it is set recovers the unsigned magnitude.
    method _unsigned_i64_to_f64( $raw, $line = 0, $col = 0 ) {
        my $f64      = Brocken::Lindsay::IR::Type::f64();
        my $i64      = Brocken::Lindsay::IR::Type::i64();
        my $f        = $builder->build_sitofp( $raw, $f64, undef, $line, $col );
        my $neg      = $builder->build_icmp( 'slt', $raw, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 ), undef, $line, $col );
        my $bias     = Brocken::Lindsay::IR::Constant->new( type => $f64, value => 18446744073709551616.0 );
        my $adjusted = $builder->build_add( $f, $bias, undef, $line, $col );
        return $builder->build_select( $neg, $adjusted, $f, undef, $line, $col );
    }

    # Convert a signed 128-bit register pair to f64. The naive `hi * 2**64 + unsigned(lo)` loses every low bit when the
    # high word is -1: `-19` is stored as hi=-1, lo=2**64-19, and both terms round to +/-2**64, cancelling to 0.0.
    # Rewrite a negative value as `(hi + 1) * 2**64 + (lo - 2**64)`: both terms are now non-positive, so nothing cancels.
    # `lo - 2**64` is the signed interpretation of the low word when its top bit is set, and a plain subtraction of
    # 2**64 otherwise. Unsigned pairs keep the straightforward positive formula.
    method _i128_words_to_f64( $lo, $hi, $is_signed, $line = 0, $col = 0 ) {
        my $f64  = Brocken::Lindsay::IR::Type::f64();
        my $i64  = Brocken::Lindsay::IR::Type::i64();
        my $base = Brocken::Lindsay::IR::Constant->new( type => $f64, value => 18446744073709551616.0 );
        my $zero = Brocken::Lindsay::IR::Constant->new( type => $i64, value => 0 );
        my $lo_f = $self->_unsigned_i64_to_f64( $lo, $line, $col );
        if ( !$is_signed ) {
            my $hi_f = $self->_unsigned_i64_to_f64( $hi, $line, $col );
            return $builder->build_add( $builder->build_mul( $hi_f, $base, undef, $line, $col ), $lo_f, undef, $line, $col );
        }
        my $hi_f     = $builder->build_sitofp( $hi, $f64, undef, $line, $col );
        my $positive = $builder->build_add( $builder->build_mul( $hi_f, $base, undef, $line, $col ), $lo_f, undef, $line, $col );
        my $hi_adjusted
            = $builder->build_sitofp( $builder->build_add( $hi, Brocken::Lindsay::IR::Constant->new( type => $i64, value => 1 ), undef, $line, $col ),
            $f64, undef, $line, $col );
        my $lo_signed   = $builder->build_sitofp( $lo, $f64, undef, $line, $col );
        my $lo_adjusted = $builder->build_select(
            $builder->build_icmp( 'slt', $lo, $zero, undef, $line, $col ),
            $lo_signed, $builder->build_sub( $lo_signed, $base, undef, $line, $col ),
            undef, $line, $col
        );
        my $negative = $builder->build_add( $builder->build_mul( $hi_adjusted, $base, undef, $line, $col ), $lo_adjusted, undef, $line, $col );
        return $builder->build_select( $builder->build_icmp( 'slt', $hi, $zero, undef, $line, $col ), $negative, $positive, undef, $line, $col );
    }

    # Truncate an IEEE float constant to an exact integer. `int()` on the NV loses both the sign and every word above
    # 2**63, so a wide literal has to be taken apart into its exponent and significand instead.
    method _float_trunc_bigint( $value, $bits = 64 ) {
        require Math::BigInt;
        return Math::BigInt->new(0) if $value != $value;
        my $neg = $value < 0;
        my $abs = abs($value);
        my ( $exp, $mant, $bias, $fraction );
        if ( $bits == 64 ) {
            my $raw = unpack( 'Q>', pack( 'd>', $abs ) );
            $exp      = ( $raw >> 52 ) & 0x7ff;
            $mant     = $raw & ( ( 1 << 52 ) - 1 );
            $bias     = 1023;
            $fraction = 52;
        }
        else {
            my $raw = unpack( 'L>', pack( 'f>', $abs ) );
            $exp      = ( $raw >> 23 ) & 0xff;
            $mant     = $raw & 0x007fffff;
            $bias     = 127;
            $fraction = 23;
        }
        return Math::BigInt->new( $neg ? '-1' : '1' )->blsft(256) if $exp == ( $bits == 64 ? 0x7ff : 0xff );
        return Math::BigInt->new(0) if $exp == 0;
        my $n     = Math::BigInt->new( $mant | ( 1 << $fraction ) );
        my $shift = $exp - $bias - $fraction;
        if   ( $shift > 0 ) { $n->blsft($shift) }
        else                { $n->brsft( -$shift ) }
        $n->bneg if $neg;
        return $n;
    }

    # Build a genuine 128-bit float-to-integer conversion. The backends' direct i128 FPToSI only extends a 64-bit
    # truncation, which leaves the high word wrong for every value above 2**64. Split the float on a 2**64 boundary
    # instead: the high word is the truncated quotient and the low word is the fractional remainder scaled back up.
    # Word recombination uses the i64 operations the backends already have, with a 2**63 bias select for magnitudes
    # that do not fit a signed i64. Out-of-range values saturate to the destination's limits; NaN becomes zero.
    method _float_to_i128_ir( $val, $target_type, $line = 0, $col = 0 ) {
        require Math::BigInt;
        my $ft       = $val->type;
        my $i64      = Brocken::Lindsay::IR::Type::i64();
        my $cf       = sub { Brocken::Lindsay::IR::Constant->new( type => $ft,  value => $_[0] ) };
        my $ci       = sub { Brocken::Lindsay::IR::Constant->new( type => $i64, value => $_[0] ) };
        my $zero_f   = $cf->(0.0);
        my $two63_f  = $cf->(9223372036854775808.0);
        my $two64_f  = $cf->(18446744073709551616.0);
        my $zero_i   = $ci->(0);
        my $one_i    = $ci->(1);
        my $min_i    = $ci->( Math::BigInt->new('-9223372036854775808') );
        my $neg_i    = $ci->(-1);
        my $negf     = sub { $builder->build_sub( $zero_f, $_[0], undef, $line, $col ) };
        my $negi     = sub { $builder->build_sub( $zero_i, $_[0], undef, $line, $col ) };
        my $icmp     = sub { $builder->build_icmp( $_[0], $_[1], $_[2], undef, $line, $col ) };
        my $sel      = sub { $builder->build_select( $_[0], $_[1], $_[2], undef, $line, $col ) };
        my $f2i      = sub { $builder->build_fptosi( $_[0], $i64, undef, $line, $col ) };
        my $signed   = $target_type->is_signed;
        my $limit    = Math::BigInt->new(2)->bpow( $signed ? 127 : 128 );
        my $nan      = $icmp->( 'ne', $val, $val );
        my $hi_f     = $builder->build_mul( $val, $cf->( 2.0**-64 ), undef, $line, $col );
        my $hi_neg   = $icmp->( 'lt', $hi_f, $zero_f );
        my $abs_hi_f = $sel->( $hi_neg, $negf->($hi_f), $hi_f );
        my $hi_big   = $icmp->( 'ge', $abs_hi_f, $two63_f );
        my $hi_small = $sel->( $hi_big, $builder->build_sub( $abs_hi_f, $two63_f, undef, $line, $col ), $abs_hi_f );

        # Select operands are evaluated eagerly, so an out-of-range value would still trap a checking backend's fptosi
        # even though the saturation select discards it. At or above 2**64 in the scaled value (2**128 in the source),
        # and for NaN, feed zero to the conversion path instead; the final saturation selects the real answer.
        my $q_too_high = $icmp->( 'ge', $abs_hi_f, $two64_f );
        my $skip_hi    = $builder->build_or( $nan, $q_too_high, undef, $line, $col );
        $hi_small = $sel->( $skip_hi, $zero_f, $hi_small );
        my $hi_small_i = $f2i->($hi_small);
        my $frac       = $builder->build_sub( $hi_small, $builder->build_sitofp( $hi_small_i, $ft, undef, $line, $col ), undef, $line, $col );
        my $lo_mag_f   = $builder->build_mul( $frac, $two64_f, undef, $line, $col );
        my $lo_f       = $sel->( $hi_neg, $negf->($lo_mag_f),                                             $lo_mag_f );
        my $abs_hi_i   = $sel->( $hi_big, $builder->build_add( $hi_small_i, $min_i, undef, $line, $col ), $hi_small_i );
        my $hi_i       = $sel->( $hi_neg, $negi->($abs_hi_i),                                             $abs_hi_i );
        my $lo_neg     = $icmp->( 'lt', $lo_f, $zero_f );
        my $abs_lo_f   = $sel->( $lo_neg, $negf->($lo_f), $lo_f );
        my $lo_big     = $icmp->( 'ge', $abs_lo_f, $two63_f );
        my $lo_small   = $sel->( $lo_big, $builder->build_sub( $abs_lo_f, $two63_f, undef, $line, $col ), $abs_lo_f );
        my $lo_ge_max  = $icmp->( 'ge', $abs_lo_f, $two64_f );
        my $skip_lo    = $builder->build_or( $skip_hi, $lo_ge_max, undef, $line, $col );
        $lo_small = $sel->( $skip_lo, $zero_f, $lo_small );
        my $abs_lo_i = $f2i->($lo_small);
        $abs_lo_i = $sel->( $lo_big, $builder->build_add( $abs_lo_i, $min_i, undef, $line, $col ), $abs_lo_i );

        # A negative fractional part needs a borrow from the high word only when its truncated magnitude is nonzero:
        # -0.9 truncates to 0 and must leave the high word alone, while -5 borrows and stores the two's-complement bit
        # pattern in the low word.
        my $borrow      = $builder->build_and( $lo_neg, $icmp->( 'ne', $abs_lo_i, $zero_i ), undef, $line, $col );
        my $lo_i        = $sel->( $lo_neg, $negi->($abs_lo_i),                                       $abs_lo_i );
        my $hi_adjusted = $sel->( $borrow, $builder->build_sub( $hi_i, $one_i, undef, $line, $col ), $hi_i );
        my $too_high    = $icmp->( 'ge', $val, $cf->( $limit->numify ) );
        my $too_low     = $icmp->( 'lt', $val, $cf->( $signed ? -$limit->numify : 0.0 ) );
        my $max_hi      = $signed ? $ci->( Math::BigInt->new(2)->bpow(63)->bdec ) : $neg_i;
        my $min_hi      = $signed ? $min_i                                        : $zero_i;
        my $sat_hi      = $sel->( $nan, $zero_i, $sel->( $too_high, $max_hi, $min_hi ) );
        my $sat_lo      = $sel->( $nan, $zero_i, $sel->( $too_high, $neg_i,  $zero_i ) );
        my $out         = $builder->build_or( $builder->build_or( $nan, $too_high, undef, $line, $col ), $too_low, undef, $line, $col );
        my $result_hi   = $sel->( $out, $sat_hi, $hi_adjusted );
        my $result_lo   = $sel->( $out, $sat_lo, $lo_i );
        return $builder->build_i128( $result_lo, $result_hi, $target_type, undef, $line, $col );
    }

    method maybe_convert_type( $val, $target_type, $line = 0, $col = 0, $unbox_ptr = 0 ) {

        # `undef` is the null box -- the only dynamic constant the lowerer builds. Converting it to a native type is
        # that type's zero, and to a `ptr`/`String`/class slot it is null; reading the payload out of a null box would
        # dereference address 8. (A real box always arrives as an instruction, never as a dynamic constant.)
        if ( $val->isa('Brocken::Lindsay::IR::Constant') && $val->type->kind eq 'dynamic' && $val->value == 0 ) {
            my $zero = $target_type->kind eq 'float' ? 0.0 : 0;
            return Brocken::Lindsay::IR::Constant->new( type => $target_type, value => $zero );
        }
        return $val if $val->type->kind eq $target_type->kind && $val->type->bits == $target_type->bits;

        # Box: native -> dynamic
        if ( $target_type->kind eq 'dynamic' && $val->type->kind ne 'dynamic' ) {

            # A large literal reaches the boxer as an i64-typed Math::BigInt. Letting it through unchanged kept only the
            # low word, so `my $x = 18446744073709551617; say($x);` printed 1. Re-tag it to a native 128-bit type before
            # boxing; that makes the backend emit a 32-byte tag-6 box with both words and the wide stringify helper pick
            # the right decimal conversion.
            if ( $val->isa('Brocken::Lindsay::IR::Constant') && $val->type->kind eq 'int' && $val->type->bits == 64 ) {
                my $cv = $val->value;
                if ( ref($cv) && $cv->isa('Math::BigInt') ) {
                    require Math::BigInt;
                    my $i64_max  = Math::BigInt->new('9223372036854775807');
                    my $i64_min  = Math::BigInt->new('-9223372036854775808');
                    my $i128_max = ( Math::BigInt->new(1) << 127 ) - 1;
                    my $u128_max = ( Math::BigInt->new(1) << 128 ) - 1;
                    if ( $cv->bcmp($i64_max) > 0 || $cv->bcmp($i64_min) < 0 ) {
                        my $wide_type
                            = $cv->bcmp($i128_max) <= 0 ? Brocken::Lindsay::IR::Type::i128() :
                            $cv->bcmp($u128_max) <= 0   ? Brocken::Lindsay::IR::Type::u128() :
                            undef;
                        if ($wide_type) {
                            $val = Brocken::Lindsay::IR::Constant->new( type => $wide_type, value => $cv->copy );
                        }
                    }
                }
            }
            if ( $val->type->kind eq 'int' && $val->type->bits < 32 ) {
                my $wt = $val->type->is_signed ? Brocken::Lindsay::IR::Type::i32() : Brocken::Lindsay::IR::Type::u32();
                $val = $val->type->is_signed ? $builder->build_sext( $val, $wt, undef, $line, $col ) :
                    $builder->build_zext( $val, $wt, undef, $line, $col );
            }
            my $hb
                = $symbols->{'__heap_base'} ?
                $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col ) :
                undef;
            return $builder->build_box( $val, undef, $line, $col, $hb );
        }

        # Unbox: dynamic -> native
        if ( $val->type->kind eq 'dynamic' && $target_type->kind ne 'dynamic' ) {

            # Reinterpret: dynamic -> ptr is a no-op by default; a dynamic value IS the box pointer that the
            # `ptr`-taking runtime helpers (`box_tag`, `unbox_i64`, `unbox_f64`) read the header through, so unboxing
            # here would hand them the payload. Where the box's *payload* is wanted instead -- storing an `Any` into a
            # typed `String`/class/`ptr` slot, or returning one from a `String`/`ptr` function -- the caller passes
            # `$unbox_ptr`, which falls through to the blind `build_unbox` below and reads the eight bytes at offset 8.
            return $val if $target_type->kind eq 'ptr' && !$unbox_ptr;

            # A direct unbox is a blind payload load: it reads the eight bytes at offset 8 at whatever width the context
            # asked for, without looking at the tag. So a float payload read into an i64 came back as its bit pattern,
            # and an integer payload read into an f64 came back as a denormal built out of a small integer. The runtime
            # helpers read the tag first and convert, which is what makes the value mean what
            # the box actually holds: unbox_f64 widens an integer payload, unbox_i64 truncates a float payload toward
            # zero.
            #
            # f32 keeps the direct load: there is no fptrunc/fpext in the IR to narrow what unbox_f64 returns. A 128-bit
            # destination used to keep it too, which read only the low eight bytes; the two tag-aware word helpers below
            # keep the whole payload (and give non-wide boxes the right sign extension) for both i128 and u128.
            my $kind = $target_type->kind;
            my $bits = $target_type->bits;
            if ( $kind eq 'float' && $bits == 64 ) {
                my $fn = $functions->{'Brocken::Runtime::unbox_f64'} or Carp::croak("Runtime function unbox_f64 not found at line $line, col $col");
                return $builder->build_call( $fn, [$val], undef, $line, $col );
            }
            my $cur_file = $builder->current_file;
            my $file_val = ( !$target_is_wasm && defined $cur_file && length $cur_file ) ? $self->_reflect_rodata($cur_file) :
                Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
            my $line_val = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $line );
            my $col_val  = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $col );
            if ( $kind eq 'int' && $bits == 128 ) {
                my $lo_fn = $functions->{'Brocken::Runtime::unbox_i64'} or
                    Carp::croak("Runtime function unbox_i64 not found at line $line, col $col");
                my $hi_fn = $functions->{'Brocken::Runtime::unbox_i128_hi'} or
                    Carp::croak("Runtime function unbox_i128_hi not found at line $line, col $col");
                my $lo = $builder->build_call( $lo_fn, [ $val, $file_val, $line_val, $col_val ], undef, $line, $col );
                my $unsigned
                    = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $target_type->is_signed ? 0 : 1 );
                my $hi = $builder->build_call( $hi_fn, [ $val, $unsigned ], undef, $line, $col );
                return $builder->build_i128( $lo, $hi, $target_type, undef, $line, $col );
            }
            if ( $kind eq 'int' && $bits <= 64 ) {
                my $fn   = $functions->{'Brocken::Runtime::unbox_i64'} or Carp::croak("Runtime function unbox_i64 not found at line $line, col $col");
                my $wide = $builder->build_call( $fn, [ $val, $file_val, $line_val, $col_val ], undef, $line, $col );
                return $bits == 64 ? $wide : $self->maybe_convert_type( $wide, $target_type, $line, $col );
            }
            return $builder->build_unbox( $val, $target_type, undef, $line, $col );
        }

        # Integer widening: zero-extend for unsigned, sign-extend for signed
        # Integer narrowing: mask to target bit width (AND with mask)
        if ( $val->type->kind eq 'int' && $target_type->kind eq 'int' ) {
            if ( $val->type->bits < $target_type->bits ) {
                if ( $val->isa('Brocken::Lindsay::IR::Constant') ) {
                    return Brocken::Lindsay::IR::Constant->new( type => $target_type, value => $val->value );
                }
                if ( !( $val->type->is_signed && $val->type->bits > 1 ) ) {
                    return $builder->build_zext( $val, $target_type, undef, $line, $col );
                }

                # Sign-extending into an *unsigned* type is not expressible: the backends size an extension from its
                # source operand and sign-extend all the way out to 32 or 64 bits, with no way to stop at the
                # destination width, so the bits above it survive into whatever consumes them. The promotion picks sext
                # from the *source* signedness, so that is exactly what happened to `my i8 $a = -61; my u16 $b = 65509;
                # $a >= $b`: the narrower signed operand landed in an unsigned comparison still carrying its sign,
                # comparing 0xFFFFFFC3 against 65509 and answering 1.
                # Sign-extend to a signed type of the target width first, then zero-extend that width, which is the
                # value the unsigned type actually holds. A 64-bit destination is already as wide as the register the
                # extension lands in, so its sign is the whole value.
                if ( $target_type->is_signed || $target_type->bits >= 64 ) {
                    return $builder->build_sext( $val, $target_type, undef, $line, $col );
                }
                my $at_width = $builder->build_sext( $val, Brocken::Lindsay::IR::Type::signed_for( $target_type->bits ), undef, $line, $col );
                return $builder->build_zext( $at_width, $target_type, undef, $line, $col );
            }
            if ( $val->type->bits > $target_type->bits ) {
                my $bits = $target_type->bits;
                my $mask;
                if ( $bits >= 64 ) {
                    require Math::BigInt;
                    $mask = ( Math::BigInt->new(1) << $bits ) - 1;
                }
                else {
                    $mask = ( 1 << $bits ) - 1;
                }
                if ( $val->isa('Brocken::Lindsay::IR::Constant') ) {
                    my $cv = $val->value;
                    if ( ref($cv) && $cv->isa('Math::BigInt') || ref($mask) && $mask->isa('Math::BigInt') ) {
                        require Math::BigInt;
                        my $bn = ref($cv)   && $cv->isa('Math::BigInt')   ? $cv->copy   : Math::BigInt->new($cv);
                        my $bm = ref($mask) && $mask->isa('Math::BigInt') ? $mask->copy : Math::BigInt->new($mask);
                        return Brocken::Lindsay::IR::Constant->new( type => $target_type, value => $bn & $bm );
                    }
                    return Brocken::Lindsay::IR::Constant->new( type => $target_type, value => $cv & $mask );
                }
                my $mask_val = Brocken::Lindsay::IR::Constant->new( type => $val->type, value => $mask );

                # The instruction, not the mask, carries the target type: a narrowed value whose result stayed typed
                # at the source width is classified by that width everywhere downstream -- at a call the ABI saw a
                # u128 argument masked to 64 bits, put it on the stack, and the callee read an uninitialized
                # register instead. The mask keeps the source type so it lowers against the source operands; the
                # backends size the operation from the result.
                return $builder->build_and( $val, $mask_val, undef, $line, $col, $target_type );
            }
        }

        # Integer -> float (sitofp). A small unsigned source must be zero-extended before the signed convert, or
        # `my u32 $v = 4294967294; my f64 $f = $v;` produced -2.0. A 64-bit unsigned source has the same bit pattern as a
        # negative i64, so it additionally needs the biased correction: convert as signed, then add 2^64 when the sign bit
        # was set. Constants go through BigInt's numify directly so large u64 literals keep their unsigned magnitude.
        if ( $val->type->kind eq 'int' && $target_type->kind eq 'float' ) {
            if ( $val->isa('Brocken::Lindsay::IR::Constant') ) {
                require Math::BigInt;
                my $cv = $val->value;
                my $f  = ref($cv) && $cv->isa('Math::BigInt') ? 0.0 + sprintf( '%.0f', $cv->numify ) : 0.0 + $cv;
                return Brocken::Lindsay::IR::Constant->new( type => $target_type, value => $f );
            }
            my $i64 = Brocken::Lindsay::IR::Type::i64();
            if ( !$val->type->is_signed && $val->type->bits < 64 ) {
                $val = $builder->build_zext( $val, $i64, undef, $line, $col );
            }
            elsif ( $val->type->bits >= 128 ) {

                # A wide SSA value is a `%lo`/`%hi` pair. `sitofp` only sees one register, so converting it directly
                # silently used the low word: `my i128 $v = 2**64 + 5; my f64 $f = $v;` produced 5.0. Combine the two
                # words in floating point instead. The low word is always an unsigned magnitude; the high word is signed
                # for i128 and unsigned for u128.
                my $f64    = Brocken::Lindsay::IR::Type::f64();
                my $lo     = $builder->build_i128_word( $val, 0, undef, $line, $col );
                my $hi     = $builder->build_i128_word( $val, 1, undef, $line, $col );
                my $result = $self->_i128_words_to_f64( $lo, $hi, $val->type->is_signed, $line, $col );
                return $target_type->bits == 64 ? $result : $self->maybe_convert_type( $result, $target_type, $line, $col );
            }
            elsif ( !$val->type->is_signed && $val->type->bits == 64 ) {
                my $raw = $builder->build_zext( $val, $i64, undef, $line, $col );
                my $f   = $self->_unsigned_i64_to_f64( $raw, $line, $col );
                return $target_type->bits == 64 ? $f : $self->maybe_convert_type( $f, $target_type, $line, $col );
            }
            return $builder->build_sitofp( $val, $target_type, undef, $line, $col );
        }

        # Float -> integer (fptosi). Always convert to a full 64-bit integer first and narrow afterwards. Letting the
        # backend emit a destination-typed conversion made `my i32 $n = 5330121539357228000.0` use a 32-bit cvttsd2si,
        # which returns the hardware's out-of-range sentinel (INT_MIN) instead of the low 32 bits of the truncated value.
        # Narrowing separately gives every width the same modular result and keeps a single byte/bool destination to one
        # bit. The mask is typed as the 64-bit conversion and the AND's result carries the destination type, matching
        # the integer-narrowing path above.
        if ( $val->type->kind eq 'float' && $target_type->kind eq 'int' ) {
            my $bits = $target_type->bits;
            if ( $bits == 128 && $val->isa('Brocken::Lindsay::IR::Constant') ) {
                require Math::BigInt;
                my $n   = $self->_float_trunc_bigint( $val->value, $val->type->bits );
                my $max = $target_type->is_signed ? ( Math::BigInt->new(1) << 127 ) - 1 : ( Math::BigInt->new(1) << 128 ) - 1;
                my $min = $target_type->is_signed ? -( Math::BigInt->new(1) << 127 )    : Math::BigInt->new(0);
                $n = $min if $n < $min;
                $n = $max if $n > $max;
                return Brocken::Lindsay::IR::Constant->new( type => $target_type, value => $n );
            }
            if ( $bits == 128 ) {
                return $self->_float_to_i128_ir( $val, $target_type, $line, $col );
            }
            if ( $val->isa('Brocken::Lindsay::IR::Constant') ) {
                require Math::BigInt;
                my $cv = int( $val->value );
                if ( $bits < 64 ) {
                    my $mod = Math::BigInt->new(1) << $bits;
                    my $raw = ref($cv) && $cv->isa('Math::BigInt') ? $cv->copy : Math::BigInt->new($cv);
                    $raw %= $mod;
                    $raw += $mod if $raw < 0;
                    $raw -= $mod if $target_type->is_signed && $raw >= ( $mod >> 1 );
                    return Brocken::Lindsay::IR::Constant->new( type => $target_type, value => $raw );
                }
                return Brocken::Lindsay::IR::Constant->new( type => $target_type, value => $cv );
            }
            my $i64       = Brocken::Lindsay::IR::Type::i64();
            my $converted = $builder->build_fptosi( $val, $i64, undef, $line, $col );
            return $converted if $bits >= 64;
            require Math::BigInt;
            my $mask     = ( Math::BigInt->new(1) << $bits ) - 1;
            my $mask_val = Brocken::Lindsay::IR::Constant->new( type => $i64, value => $mask );
            return $builder->build_and( $converted, $mask_val, undef, $line, $col, $target_type );
        }

        # Float width, which is what a decimal literal runs into: it arrives as f64, and `my f32 $t = 1.5;` would
        # otherwise store eight bytes into a four-byte slot. A *literal* is again not a number that needs converting --
        # the constant holds a plain Perl number and each backend packs it at the width its type asks for -- so
        # re-tagging is the whole conversion, and it is also where the rounding to f32 happens.
        if ( $val->type->kind eq 'float' && $target_type->kind eq 'float' ) {
            return $val if $val->type->bits == $target_type->bits;
            if ( $val->isa('Brocken::Lindsay::IR::Constant') ) {
                return Brocken::Lindsay::IR::Constant->new( type => $target_type, value => $val->value );
            }
            Carp::croak( "No float-to-float conversion from " .
                    $val->type->bits .
                    " bits to " .
                    $target_type->bits .
                    "; the IR has no fptrunc or fpext, and a float of one width cannot be stored in a slot of the other" );
        }
        $val;
    }

    # Class field helpers
    method resolve_class_name($ast) {
        my $cls = $self->_expr_class( $ast->obj );
        return $cls if defined $cls;
        Carp::croak( "Cannot determine class for field or method access at " . $self->_loc($ast) ) unless $current_class;
        return $current_class;
    }

    # Statically determine the class a receiver expression evaluates to, or undef if it cannot be known.
    method _expr_class($obj) {
        if ( $obj->isa('Brocken::Katsuro::AST::Expr::Ident') ) {
            my $class = $self->_resolve_class_ident( $obj->name );
            Carp::croak( "Unknown class '" . $obj->name . "' at " . $self->_loc($obj) ) unless $classes->{$class};
            return $class;
        }
        if ( $obj->isa('Brocken::Katsuro::AST::Expr::Var') && exists $var_class->{ $obj->name } ) {
            return $var_class->{ $obj->name };
        }
        if ( $obj->isa('Brocken::Katsuro::AST::Expr::Call') && exists $function_return_class->{ $obj->func_name } ) {
            return $function_return_class->{ $obj->func_name };
        }
        if ( $obj->isa('Brocken::Katsuro::AST::Expr::FieldAccess') ) {

            # A class-typed field read yields an instance pointer, so a method call chained on it resolves against
            # the field's class. Any other field type carries no static class.
            my $recv = eval { $self->_expr_class( $obj->obj ) };
            if ( !defined $recv && $obj->obj->isa('Brocken::Katsuro::AST::Expr::Var') && $obj->obj->name eq 'self' ) {
                $recv = $current_class;
            }
            return undef unless defined $recv && $classes->{$recv};
            my ($field) = grep { $_->{name} eq $obj->field } $classes->{$recv}{fields}->@*;
            return ( $field && $field->{field_class} ) ? $field->{field_class} : undef;
        }
        if ( $obj->isa('Brocken::Katsuro::AST::Expr::MethodCall') ) {
            my $recv = $self->_expr_class( $obj->obj );
            if ( defined $recv ) {

                # Resolve through the ancestor chain: an inherited method is found on the class that declared it.
                my $full = $self->_resolve_method( $recv, $obj->method );
                if ($full) {
                    my $ret_class = $function_return_class->{$full};
                    return $ret_class if $ret_class;

                    # An auto-generated :writer / :accessor method returns its receiver, so a chained call such
                    # as $obj->set_x(1)->set_y(2) keeps the same class. The receiver's static class is kept (not the
                    # declaring class) so chaining an inherited writer with an own writer stays on the receiver.
                    return $recv if $writer_map->{$full};
                }
            }
        }
        return undef;
    }

    # Lower a receiver expression to the object pointer a class method call or field access dereferences. An untyped
    # receiver (`my $p = P->new();`) is a box whose payload is the object pointer, but the callee/field address treats
    # `$self` as the object itself, so the box is unboxed here; a pointer-shaped receiver (`my ptr $p`, `my P $p`,
    # `$self`, a class name) is passed as it stands.
    method _lower_object_ptr( $obj, $line, $col ) {
        my $val = $self->lower_expression($obj);
        if ( $val->type->kind eq 'dynamic' ) {
            $val = $self->maybe_convert_type( $val, Brocken::Lindsay::IR::Type::ptr(), $line, $col, 1 );
        }
        return $val;
    }

    method lower_field_addr($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $obj_ptr     = $self->_lower_object_ptr( $ast->obj, $line, $col );
        my $class_name  = $self->resolve_class_name($ast);
        my $cd          = $classes->{$class_name};
        my $struct_type = $cd->{struct_type};
        my $field_idx;

        # Fields are lexical to the class that declares them, so an outside field access (`$obj->f`) sees only this
        # class's own fields; an inherited field is reached through an inherited accessor.
        for my $fd ( $cd->{own_fields}->@* ) {
            if ( $fd->{name} eq $ast->field ) {
                $field_idx = $fd->{slot_idx};
                last;
            }
        }
        Carp::croak( "Unknown field '" . $ast->field . "' in class '" . $class_name . "' at " . $self->_loc($ast) ) unless defined $field_idx;
        return $builder->build_struct_gep( $struct_type, $obj_ptr, $field_idx, '%' . $ast->field . '.addr', $line, $col );
    }

    method lower_field_access($ast) {
        my $field_ptr  = $self->lower_field_addr($ast);
        my $class_name = $self->resolve_class_name($ast);
        my $cd         = $classes->{$class_name};
        my ($field)    = grep { $_->{name} eq $ast->field } $cd->{own_fields}->@*;

        # A bare array/hash field read yields the element/hash base pointer, as `@arr` does, rather than loading a
        # single scalar out of the storage.
        if ( $field->{kind} eq 'array' ) {
            return $field_ptr if $field->{inline};
            return $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $field_ptr, undef, $ast->line, $ast->col );
        }
        if ( $field->{kind} eq 'hash' ) {
            return $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $field_ptr, undef, $ast->line, $ast->col );
        }
        return $builder->build_load( $field->{ir_type}, $field_ptr, undef, $ast->line, $ast->col );
    }

    method lower_method_call($ast) {
        my $list_ctx     = $_list_ctx;
        my $obj_is_class = $ast->obj->isa('Brocken::Katsuro::AST::Expr::Ident');
        my $method       = $ast->method;
        my ( $line, $col ) = ( $ast->line, $ast->col );

        # `$self->SUPER::m(...)` binds to the nearest ancestor strictly above the current class that defines m, which
        # is how a method reaches an overridden parent implementation. Otherwise walk up from the receiver's static
        # class so an inherited method resolves.
        my ( $class_name, $full_name );
        my $super = $method =~ s/^SUPER::// ? 1 : 0;
        if ($super) {
            Carp::croak( 'SUPER:: can only be used inside a class at ' . $self->_loc($ast) ) unless $current_class;
            my $anchor = $classes->{$current_class} ? $classes->{$current_class}{parent} : undef;
            $full_name = $self->_resolve_method( $anchor, $method );
            Carp::croak( "No ancestor of '" . $current_class . "' defines '" . $method . "' at " . $self->_loc($ast) ) unless $full_name;
        }
        else {
            $class_name = $self->resolve_class_name($ast);

            # `Class->new` is materialised inline below rather than as a named function, so it has nothing to
            # resolve here.
            unless ( $obj_is_class && $method eq 'new' ) {
                $full_name = $self->_resolve_method( $class_name, $method );
                Carp::croak( "Undefined method '" . $method . "' in class '" . $class_name . "' at " . $self->_loc($ast) ) unless $full_name;
            }
        }
        my $hb = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'}, undef, $line, $col );
        my $want_val
            = defined $_want_override ? Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $_want_override ) :
            $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $symbols->{'__want'}, undef, $line, $col );
        if ( $obj_is_class && $method eq 'new' ) {
            my $cd            = $classes->{$class_name};
            my $total_size    = $cd->{total_size};
            my $bump_alloc_fn = $functions->{'Brocken::Runtime::bump_alloc'};
            Carp::croak( "Runtime function bump_alloc not found at " . $self->_loc($ast) ) unless $bump_alloc_fn;
            my $size_const = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $total_size );
            $self->_emit_fuel_check( $line, $col );
            my $self_ptr = $builder->build_call( $bump_alloc_fn, [ $hb, $size_const ], undef, $line, $col );

            # The header packs refcount 1, the GC flags, the class-instance tag (4), and the class id in the
            # auxiliary bits. A class with no owned reference field against its whole chain -- a dynamic (`Any`) box
            # or a class-typed instance pointer -- is marked Leaf (flag bit 2) so the runtime never buffers it as a
            # cycle suspect. The tag-4 + nonzero-id pair is also what tells `gc_scan_obj` that this is a class instance
            # rather than a boxed `ptr`, whose aux id is 0.
            my $class_id     = $cd->{id} // 0;
            my $has_dynamic  = scalar grep { $self->_field_is_owned_ref($_) } $cd->{fields}->@*;
            my $gc_flags     = $has_dynamic ? 0 : 4;
            my $header_val   = 1 | ( $gc_flags << 16 ) | ( 4 << 24 ) | ( $class_id << 32 );
            my $header_const = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $header_val );
            $builder->build_store( $header_const, $self_ptr, $line, $col );

            # bump_alloc does not zero its memory, so every pointer-shaped array/hash field, every dynamic (`Any`)
            # field, and every class-typed instance field is nulled up front. A :param or default below overwrites its
            # slot; one that is left out stays a null pointer rather than a dangling word the object header happened
            # to leave behind. Nulling the owned fields is also what makes the owned-store decref (F9) safe: the store
            # always loads the value it displaces, and a fresh slot must read back as null rather than as uninitialised
            # allocator garbage.
            my $null_ptr = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
            for my $f ( $cd->{fields}->@* ) {
                next
                    unless $f->{kind} eq 'hash'                ||
                    ( $f->{kind} eq 'array' && !$f->{inline} ) ||
                    $f->{ir_type}->kind eq 'dynamic'           ||
                    $f->{field_class};
                my $slot = $builder->build_struct_gep( $cd->{struct_type}, $self_ptr, $f->{slot_idx}, '%' . $f->{name} . '.null', $line, $col );
                $builder->build_store( $null_ptr, $slot, $line, $col );
            }

            # A field initializer can read the fields assigned before it (`field $y = $x + 1`), so each field's GEP
            # is bound to its name as it is assigned. The bindings are restored at the end so they never leak into
            # the caller's scope (C12). Class context (`$self`, `$current_class`) is established only around the
            # initializers below, so the caller's own expressions are lowered in the caller's class context.
            my @ctor_bindings;
            my %ctor_bound;

            # Constructors take positional values for :param fields in declaration order, followed by an optional
            # Hash of named field overrides: new(1, 2, y => 3).
            my @positional = $ast->args->@*;
            my $hash;
            if ( @positional && $positional[-1]->isa('Brocken::Katsuro::AST::Expr::Hash') ) {
                $hash = pop @positional;
            }
            my %field_idx;
            for my $i ( 0 .. $cd->{fields}->@* - 1 ) {
                $field_idx{ $cd->{fields}[$i]{name} } = $i;
            }
            my @param_fields = grep { $_->{param} } $cd->{fields}->@*;
            Carp::croak( "Too many positional constructor arguments for class '$class_name' at " . $self->_loc($ast) ) if @positional > @param_fields;
            my %seen;
            for my $i ( 0 .. $#positional ) {
                my $fd = $param_fields[$i];

                # Constructor arguments are an argument list, so each is evaluated in list context exactly as a call's
                # arguments are (a bare array there is its base pointer, not its element count).
                my $val = $self->_lower_in_list_context( $positional[$i] );
                my $field_ptr
                    = $builder->build_struct_gep( $cd->{struct_type}, $self_ptr, $fd->{slot_idx}, '%' . $fd->{name} . '.init', $line, $col );
                $self->_emit_field_value_store( $val, $field_ptr, $fd, $line, $col, $positional[$i] );
                $seen{ $fd->{name} } = 1;
                if ( !$ctor_bound{ $fd->{name} } ) {
                    push @ctor_bindings, [ $fd->{name}, $symbols->{ $fd->{name} } ];
                    $symbols->{ $fd->{name} } = $field_ptr;
                    $ctor_bound{ $fd->{name} } = 1;
                }
            }
            for my $pair ( $hash ? $hash->pairs->@* : () ) {
                my $key_expr = $pair->{key};
                next unless $key_expr->isa('Brocken::Katsuro::AST::Expr::Const') && $key_expr->type eq 'String';
                my $key = $key_expr->value;
                my $fi  = $field_idx{$key};

                # A :param field with a custom (or underscore-stripped) name is addressed by that name:
                # `field $_total :param(total);` is set by `new(total => 42)`.
                if ( !defined $fi ) {
                    for my $f ( $cd->{fields}->@* ) {
                        if ( defined $f->{param_name} && $f->{param_name} eq $key ) { $fi = $f->{chain_idx}; last; }
                    }
                }
                Carp::croak( "Unknown field '$key' in class '$class_name' at " . $self->_loc($ast) ) unless defined $fi;
                my $fd = $cd->{fields}[$fi];

                # A named field value is part of the same argument list, so it too is evaluated in list context.
                my $val = $self->_lower_in_list_context( $pair->{value} );
                my $field_ptr
                    = $builder->build_struct_gep( $cd->{struct_type}, $self_ptr, $fd->{slot_idx}, '%' . $fd->{name} . '.init', $line, $col );
                $self->_emit_field_value_store( $val, $field_ptr, $fd, $line, $col, $pair->{value} );
                $seen{ $fd->{name} } = 1;
                if ( !$ctor_bound{ $fd->{name} } ) {
                    push @ctor_bindings, [ $fd->{name}, $symbols->{ $fd->{name} } ];
                    $symbols->{ $fd->{name} } = $field_ptr;
                    $ctor_bound{ $fd->{name} } = 1;
                }
            }

            # The field initializers are the only class-context expressions, so establish it now: bind `$self`
            # and set `$current_class` so `__CLASS__` and `$self->method` resolve. All earlier fields are bound.
            my $saved_class = $current_class;
            $current_class = $class_name;
            push @ctor_bindings, [ 'self', $symbols->{self} ];
            my $self_alloca = $builder->build_alloca( Brocken::Lindsay::IR::Type::ptr(), '%self.addr' );
            $builder->build_store( $self_ptr, $self_alloca, $line, $col );
            $symbols->{self} = $self_alloca;
            $ctor_bound{self} = 1;

            for my $f ( $cd->{fields}->@* ) {
                next unless defined $f->{default};
                my $op     = $f->{default_op} // '=';
                my $is_set = $seen{ $f->{name} };

                # `=` and `//=` apply only to a field the caller left unset; `||=` also rewrites a
                # supplied-but-false value.
                next if $is_set && $op ne '||=';
                my $field_ptr
                    = $builder->build_struct_gep( $cd->{struct_type}, $self_ptr, $f->{slot_idx}, '%' . $f->{name} . '.default', $line, $col );
                if ( $op eq '||=' && $is_set ) {

                    # `||=` applies when the value supplied for the field is false, not merely
                    # absent: keep the caller's value only when it is truthy. A dynamic field is
                    # RC-tracked, so replacing it is a conditional owned store (F2); a native field
                    # has no references to move and keeps the branchless select.
                    my $default_val = $self->lower_expression( $f->{default} );
                    if ( $f->{ir_type}->kind eq 'dynamic' && !$f->{weak} ) {
                        $default_val = $self->maybe_convert_type( $default_val, $f->{ir_type} );
                        $self->_emit_conditional_owned_store( $default_val, $field_ptr, $f->{ir_type}, $line, $col );
                    }
                    elsif ( $f->{field_class} && !$f->{weak} ) {
                        $default_val = $self->maybe_convert_type( $default_val, $f->{ir_type}, $line, $col, 1 );
                        my $existing = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $field_ptr, undef, $line, $col );
                        my $null     = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 );
                        my $is_false = $builder->build_icmp( 'eq', $existing, $null, undef, $line, $col );
                        my $func     = $current_func;
                        my $store_b  = $func->append_block( $self->unique_block_name('rc_field_orassign') );
                        my $merge_b  = $func->append_block( $self->unique_block_name('rc_field_orassign_end') );
                        $builder->position_at_end($current_block);
                        $builder->build_cond_br( $is_false, $store_b, $merge_b, $line, $col );
                        $builder->position_at_end($store_b);
                        $current_block = $store_b;
                        $self->_emit_class_owned_store( $default_val, $field_ptr, $f->{field_class}, $line, $col, undef,
                            $self->_rhs_is_owned_instance( $f->{default} ) );
                        $builder->build_br( $merge_b, $line, $col );
                        $builder->position_at_end($merge_b);
                        $current_block = $merge_b;
                    }
                    else {
                        $default_val = $self->maybe_convert_type( $default_val, $f->{ir_type} );
                        my $existing = $builder->build_load( $f->{ir_type}, $field_ptr, undef, $line, $col );
                        my $zero     = Brocken::Lindsay::IR::Constant->new( type => $f->{ir_type}, value => 0 );
                        my $is_false = $builder->build_icmp( 'eq', $existing, $zero, undef, $line, $col );
                        my $new_val  = $builder->build_select( $is_false, $default_val, $existing, undef, $line, $col );
                        $builder->build_store( $new_val, $field_ptr, $line, $col );
                    }
                    next;
                }
                my $default_val = $self->lower_expression( $f->{default} );
                $self->_emit_field_value_store( $default_val, $field_ptr, $f, $line, $col, $f->{default} );
                if ( !$ctor_bound{ $f->{name} } ) {
                    push @ctor_bindings, [ $f->{name}, $symbols->{ $f->{name} } ];
                    $symbols->{ $f->{name} } = $field_ptr;
                    $ctor_bound{ $f->{name} } = 1;
                }
            }

            # Run ADJUST root-first so a parent's validation runs before the child's, matching the order the object
            # was initialized in.
            for my $ancestor ( $self->_ancestors($class_name) ) {
                my $adjust_fn = $functions->{ $ancestor . '::ADJUST' };
                next unless $adjust_fn;
                $builder->build_call( $adjust_fn, [ $hb, $want_val, $self_ptr ], undef, $line, $col );
            }
            $current_class = $saved_class;
            $symbols->{ $_->[0] } = $_->[1] for @ctor_bindings;
            return $self_ptr;
        }
        my $callee = $functions->{$full_name};
        Carp::croak( "Undefined method '" . $method . "' in class '" . $class_name . "' at " . $self->_loc($ast) ) unless $callee;
        my $obj_ptr = $obj_is_class ? Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::ptr(), value => 0 ) :
            $self->_lower_object_ptr( $ast->obj, $line, $col );
        my @args        = ( $hb, $want_val, $obj_ptr );
        my $param_idx   = 3;
        my $defaults    = $param_defaults->{$full_name};
        my $tuple_types = $function_tuple_returns->{$full_name};
        my $ret_count   = $tuple_types ? scalar @$tuple_types : 0;
        my $user_limit  = $callee->params->@* - $ret_count;

        # Arity, as for plain calls: a method's hidden `%__heap_base`, `%__want`, and `$self` are not user arguments, so
        # the user parameters are everything past the first three. Tuple result slots are appended after every user
        # parameter and are not user arguments either. A variadic method (`method f { ... }`) accepts any number of
        # arguments, so the fixed-arity checks are skipped for it.
        my $method_user_params = $callee->params->@* - 3 - $ret_count;
        my $is_variadic        = $variadic_functions->{$full_name} ? 1 : 0;
        my $named_map          = $named_params->{$full_name};
        my $shapes             = $param_ref_shapes->{$full_name};

        # A named-parameter method receives its trailing hash literal as named arguments, so the positional arity
        # check would count it wrong; `_lower_named_args` validates it instead.
        if ( !$is_variadic && !$named_map && $ast->args->@* > $method_user_params ) {
            Carp::croak( "Too many arguments to '$method': $method_user_params expected, got " . $ast->args->@* . " at " . $self->_loc($ast) );
        }

        # Same omitted-argument handling as plain calls: defaults fill the trailing parameters in order, and a default
        # may reference an earlier one because each landed value is bound to its parameter name until the call is done.
        # A variadic method instead takes its arguments as one hidden array it binds to `@_`.
        my @saved;
        if ($is_variadic) {
            push @args, $self->_build_args_array( $ast->args, $line, $col );
        }
        elsif ($named_map) {
            push @args, $self->_lower_named_args( $callee, $ast, $full_name, 3, 1, $method_user_params )->@*;
        }
        else {
            for my $arg ( $ast->args->@* ) {
                my $val = $self->_lower_in_list_context($arg);
                my $di  = $param_idx - 3;
                $self->_shared_require_unmanaged( $arg, $val )
                    if $self->_is_shared_source_type( ( $function_param_types->{$full_name} // [] )->[$di] // '' );
                $self->_check_ref_arg_slot( $shapes, $di, $arg, $callee->params->[$param_idx], $full_name, $self->_loc($ast) );
                if ( $param_idx < $callee->params->@* ) {

                    # As at a plain call: a `ptr`-shaped user parameter (`String`/class/`ptr`) takes the box's payload.
                    $val = $self->maybe_convert_type( $val, $callee->params->[$param_idx]->type, $line, $col, 1 );
                }
                push @args, $val;
                if ($defaults) {
                    my $rec = $param_idx - 3 < $defaults->@* ? $defaults->[ $param_idx - 3 ] : undef;
                    if ($rec) {
                        push @saved, [ $rec->{name}, $symbols->{ $rec->{name} } ];
                        $symbols->{ $rec->{name} } = $val;
                    }
                }
                $param_idx++;
            }
            if ($defaults) {
                while ( $param_idx < $user_limit ) {
                    my $rec = $param_idx - 3 < $defaults->@* ? $defaults->[ $param_idx - 3 ] : undef;
                    last unless $rec && defined $rec->{default};
                    my $val = $self->lower_expression( $rec->{default} );
                    $val = $self->maybe_convert_type( $val, $callee->params->[$param_idx]->type, $line, $col, 1 );
                    push @args,  $val;
                    push @saved, [ $rec->{name}, $symbols->{ $rec->{name} } ];
                    $symbols->{ $rec->{name} } = $val;
                    $param_idx++;
                }
            }
            if ( $param_idx < $user_limit ) {
                my $missing = $param_idx - 3 + 1;    # 1-based index of the first unfilled user parameter
                Carp::croak( "Missing required argument $missing of '$method' (its parameter has no default) at " . $self->_loc($ast) );
            }
        }
        my $tuple_slots = $tuple_types ? $self->_build_tuple_return_slots( $tuple_types, $line, $col ) : undef;
        push @args, @$tuple_slots if $tuple_slots;
        $symbols->{ $_->[0] } = $_->[1] for @saved;
        $self->_emit_fuel_check( $line, $col );
        my $call = $builder->build_call( $callee, \@args, undef, $line, $col );
        if ($tuple_types) {
            Carp::croak( "A call to '$method' returns a tuple and must be used in list context at " . $self->_loc($ast) ) unless $list_ctx;
            return $self->_tuple_slots_to_list_ptr( $tuple_types, $tuple_slots, $line, $col );
        }
        return $call;
    }

    # A ternary yields whichever arm is selected, so its result slot must hold either value. Converting one arm to the
    # other's type narrowed `95 > 1 ? $i8_37 : $bool_true` to i1 and printed 1 instead of 37. Use the same widening as
    # `_static_expr_type` and short-circuit operators: the widest integer type (at least i64), f64 for mixed float/int,
    # ptr for two references, and a box otherwise. Two same-width float arms keep their width: the IR has no fpext or
    # fptrunc, so widening an f32/f32 select to f64 makes the lowering croak.
    method _ternary_result_type( $a, $b ) {
        my ( $ak, $bk ) = ( $a->kind, $b->kind );
        return Brocken::Lindsay::IR::Type::dynamic() if $ak eq 'dynamic' || $bk eq 'dynamic';
        return $a                                    if $ak eq 'float'           && $bk eq 'float'           && $a->bits == $b->bits;
        return Brocken::Lindsay::IR::Type::f64()     if $ak =~ /^(?:int|float)$/ && $bk =~ /^(?:int|float)$/ && ( $ak eq 'float' || $bk eq 'float' );
        return Brocken::Lindsay::IR::Type::ptr()     if $ak eq 'ptr'             && $bk eq 'ptr';
        if ( $ak eq 'int' && $bk eq 'int' ) {
            my $bits     = $a->bits > $b->bits ? $a->bits : $b->bits;
            my $unsigned = !$a->signed || !$b->signed;
            $bits = 64 if $bits < 64;
            return Brocken::Lindsay::IR::Type->new( kind => 'int', bits => $bits, signed => $unsigned ? 0 : 1 );
        }
        return Brocken::Lindsay::IR::Type::dynamic();
    }

    method lower_ternary($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $cond     = $self->as_condition( $self->lower_expression( $ast->cond ), $line, $col );
        my $then     = $self->lower_expression( $ast->then );
        my $else     = $self->lower_expression( $ast->else );
        my $res_type = $self->_ternary_result_type( $then->type, $else->type );
        for my $val ( \$then, \$else ) {
            my $t = $$val->type;
            next if $t->kind eq $res_type->kind && $t->bits == $res_type->bits && $t->signed == $res_type->signed;
            $$val = $self->maybe_convert_type( $$val, $res_type, $line, $col );
        }
        return $builder->build_select( $cond, $then, $else, undef, $line, $col );
    }

    method lower_want($ast) {
        my $context = $ast->context;
        my ( $line, $col ) = ( $ast->line, $ast->col );
        if ( $context eq 'scalar' || $context eq 'list' || $context eq 'void' ) {
            my $rt_fn_name = 'Brocken::Runtime::want_is_' . $context;
            my $rt_fn      = $functions->{$rt_fn_name};
            Carp::croak( "Runtime function '$rt_fn_name' not found at " . $self->_loc($ast) ) unless $rt_fn;
            my $want_val = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $symbols->{'__want'}, undef, $line, $col );
            return $builder->build_call( $rt_fn, [$want_val], undef, $line, $col );
        }
        if ( my $tuple_names = $function_tuple_type_names->{ $current_func->name } ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 )
                if grep { $_ eq $context } @$tuple_names;
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
        }
        my $return_type_name = $current_func->return_type->kind ne 'void' ? $current_func->return_type->as_string() : 'void';
        if ( $context eq $return_type_name ) {
            return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 1 );
        }
        return Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
    }

    method lower_list_expr($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $i64_type     = Brocken::Lindsay::IR::Type::i64();
        my $ptr_type     = Brocken::Lindsay::IR::Type::ptr();
        my $dynamic_type = Brocken::Lindsay::IR::Type::dynamic();

        # A list slot is one untagged eight-byte cell, and the reader (`lower_list_var_decl`) has no way to know what it
        # was written as. So a
        # slot cannot hold a float: the bits of 1.5 read back as an integer are 4607182418800017408, not 1.5. Every
        # element is boxed on the way in, which puts the tag next to the payload and lets the reader convert the box
        # into whatever the target declared.
        #
        # This is also the representation the rest of the runtime already assumes. `gc_scan_list` reads each slot and
        # treats it as a pointer when it looks like one, and the reader already increfs an `Any` target on the
        # assumption that the slot holds a box.
        #
        # An element that is already untyped is stored as it stands rather than boxed again, so `my ($a, $b) = ($x, $x)`
        # puts the one box each slot can hold rather than a box around a pointer to a box. That stops the second box,
        # not the second problem: the slot does not take a reference of its own, so a box built in the function that
        # builds the list is released when that function returns. That is separate from the slot representation and is
        # listed under Known Bugs in TODO.md.
        my @elements;
        for my $elem ( $ast->elements->@* ) {

            # Every element of a list constructor is in list context: a nested slice there yields its list.
            my $saved_ctx = $_list_ctx;
            $_list_ctx = 1;
            my $val = $self->lower_expression($elem);
            $_list_ctx = $saved_ctx;
            if ( $val->type->kind eq 'dynamic' ) {
                $self->_build_incref( $val, $line, $col );
                push @elements, $val;
            }
            else {
                my $boxed = $self->maybe_convert_type( $val, $dynamic_type, $line, $col );
                push @elements, $boxed;
            }
        }
        return $self->_build_list_ptr_from_values( \@elements, $line, $col );
    }

    # Build the tag-7 list a list consumer expects from an array of already-boxed values. Tuple calls use this to turn
    # their hidden result slots into the same shape a `return (a, b);` list literal produces.
    method _build_list_ptr_from_values( $values, $line, $col ) {
        my $i64_type      = Brocken::Lindsay::IR::Type::i64();
        my $ptr_type      = Brocken::Lindsay::IR::Type::ptr();
        my $dynamic_type  = Brocken::Lindsay::IR::Type::dynamic();
        my $count         = scalar @$values;
        my $hb            = $builder->build_load( $ptr_type, $symbols->{'__heap_base'}, undef, $line, $col );
        my $total_size    = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 16 + $count * 8 );
        my $bump_alloc_fn = $functions->{'Brocken::Runtime::bump_alloc'};
        Carp::croak("Runtime function bump_alloc not found at line $line, col $col") unless $bump_alloc_fn;
        my $list_ptr   = $builder->build_call( $bump_alloc_fn, [ $hb, $total_size ], undef, $line, $col );
        my $header_val = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 7 << 24 );
        $builder->build_store( $header_val, $list_ptr, $line, $col );
        my $count_val  = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => $count );
        my $count_addr = $builder->build_add( $list_ptr, Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 8 ), undef, $line, $col );
        $builder->build_store( $count_val, $count_addr, $line, $col );

        for my $i ( 0 .. $#$values ) {
            my $slot_val = $values->[$i];
            $slot_val = $self->maybe_convert_type( $slot_val, $dynamic_type, $line, $col ) if $slot_val->type->kind ne 'dynamic';
            my $offset    = Brocken::Lindsay::IR::Constant->new( type => $i64_type, value => 16 + $i * 8 );
            my $elem_addr = $builder->build_add( $list_ptr, $offset, undef, $line, $col );
            $builder->build_store( $slot_val, $elem_addr, $line, $col );
        }
        return $list_ptr;
    }

    method lower_hash_expr($ast) {
        my ( $line, $col ) = ( $ast->line, $ast->col );
        my $hb       = $self->_hash_heap_base( $line, $col );
        my $hash_new = $self->_reflect_runtime( 'hash_new', $ast, $line, $col );
        my $hash_set = $self->_reflect_runtime( 'hash_set', $ast, $line, $col );
        my $hash_ptr = $builder->build_call( $hash_new, [$hb], undef, $line, $col );
        my $dyn_type = Brocken::Lindsay::IR::Type::dynamic();
        for my $pair ( $ast->pairs->@* ) {
            my $key = $self->_lower_hash_key( $pair->{key}, $line, $col );
            my $raw = $self->lower_expression( $pair->{value} );
            my $val = $self->maybe_convert_type( $raw, $dyn_type, $line, $col );

            # The table takes ownership of one reference to each value. A borrowed box needs a fresh reference; an
            # owned call result already carries one and is consumed. A freshly boxed native has refcount 0, so it
            # needs the reference too.
            $self->_build_incref( $val, $line, $col ) unless $self->_owned_call_result($raw);
            $hash_ptr = $builder->build_call( $hash_set, [ $hb, $hash_ptr, $key, $val ], undef, $line, $col );
        }
        return $hash_ptr;
    }

    # `__CLASS__` evaluates to the current class's name as a string. It used to lower to a `ptr` *constant* whose value
    # was the class name, but a constant's value is numified by the encoder, so the string `Point` became the address 0
    # -- a null pointer rather than a usable class name. Lower it exactly like a string literal instead: a
    # NUL-terminated rodata blob holding the qualified class name, which is the value `perlclass` gives and what
    # `say(__CLASS__)` prints.
    method lower_class_const($ast) {
        Carp::croak( '__CLASS__ used outside of a class at ' . $self->_loc($ast) ) unless $current_class;
        my ( $label, $bytes ) = $self->_intern_rodata( $current_class . "\0" );
        return Brocken::Lindsay::IR::RodataRef->new( label => $label, bytes => $bytes, type => Brocken::Lindsay::IR::Type::ptr() );
    }

    # Method body lowering with field GEP pre-population
    method lower_method( $class_name, $method_ast ) {
        my $full_name = $class_name . '::' . $method_ast->name;
        $current_func = $functions->{$full_name};
        return unless $current_func;
        $builder->set_current_file( $method_ast->file // '' );
        $symbols          = {};
        $needs_rc         = {};
        $rc_owner         = {};
        $borrowed_params  = {};
        $class_owned      = {};
        $class_escaped    = {};
        $weak_var         = {};
        $array_owned_elem = {};
        $hash_var         = {};
        $hash_value_type  = {};
        $ref_info         = {};
        $self->_seed_param_ref_info( $full_name, $method_ast->params );
        $captured_cell = { %{ $closure_cells->{$full_name} || {} } };
        $current_func->set_blocks( [] );
        my $entry = $current_func->append_block('entry');
        $builder->position_at_end($entry);
        $current_block = $entry;

        # %__heap_base is the first param (ptr) at index 0
        {
            my $heap_base_param  = $current_func->params->[0];
            my $heap_base_alloca = $builder->build_alloca( Brocken::Lindsay::IR::Type::ptr(), '%__heap_base.addr' );
            $builder->build_store( $heap_base_param, $heap_base_alloca );
            $symbols->{'__heap_base'} = $heap_base_alloca;
        }

        # %__want is the second param (i64) at index 1
        {
            my $want_param  = $current_func->params->[1];
            my $want_alloca = $builder->build_alloca( Brocken::Lindsay::IR::Type::i64(), '%__want.addr' );
            $builder->build_store( $want_param, $want_alloca );
            $symbols->{'__want'} = $want_alloca;
        }

        # $self is the third param (ptr) at index 2. A method whose nested closure closes over `$self` moves it into a
        # heap cell so the closure can reach it after the method returns; field GEPs below still read the raw param.
        my $self_val = $current_func->params->[2];
        if ( $captured_cell->{self} ) {
            my $cell = $self->_emit_cell_alloc( Brocken::Lindsay::IR::Type::ptr(), 0, 0 );
            $builder->build_store( $self_val, $cell, 0, 0 );
            $symbols->{self} = $cell;
        }
        else {
            $symbols->{self} = $self_val;
        }

        # Pre-populate symbol table with field GEPs for direct field name access
        $self->populate_field_geps( $class_name, $self_val );

        # The promotion scan has to run before explicit parameters are allocated: a parameter widened by a later
        # assignment needs a boxed slot from entry, exactly like a promoted local or a free-sub parameter. The caller
        # still passes the declared type; boxing it here keeps the widening assignment from truncating it to one bit.
        $promote_any = $self->_scan_promotions( $method_ast->body,
            { map { $_->{name} => ( $_->{ref} ? 'ptr' : ( $_->{type} // 'Any' ) ) } $method_ast->params->@* } );

        # Lower explicit method params (params start at index 3)
        for my $i ( 0 .. $method_ast->params->@* - 1 ) {
            my $p         = $current_func->params->[ $i + 3 ];
            my $pname     = $method_ast->params->[$i]{name};
            my $ptype     = $self->_param_ir_type_name( $method_ast->params->[$i] ) // 'Any';
            my $promoted  = $promote_any->{$pname} && $p->type->kind ne 'dynamic' ? 1                                     : 0;
            my $slot_type = $promoted                                             ? Brocken::Lindsay::IR::Type::dynamic() : $p->type;
            my $alloca    = $builder->build_alloca( $slot_type, '%' . $pname . '.addr', undef, 0, 0, $pname, $ptype );
            my $initial   = $promoted ? $self->maybe_convert_type( $p, $slot_type, 0, 0 ) : $p;
            $builder->build_store( $initial, $alloca );
            $symbols->{$pname} = $alloca;
            $self->_note_rc($pname) if $promoted;

            if ( $ptype eq 'Any' ) {

                # Caller-Borrows: an Any argument is not incref'd by the caller, so the callee must not decref it on
                # exit. Track it as borrowed, not owned; a store into the slot (or an escape) takes its own reference.
                $borrowed_params->{$pname} = 1;
            }
        }

        # A variadic method (`method f { ... }`) carries its arguments as a hidden `%__args` array pointer after
        # `$self`; bind it to `@_` exactly like a free variadic sub.
        if ( $method_ast->variadic ) {
            $self->_bind_variadic_args( $current_func->params->[3] );
        }
        $self->_scan_escapes( $method_ast->body );
        $self->_lower_function_body( $method_ast->body );
        unless ( $current_block && $current_block->terminator ) {
            my $decref_hb = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
            for my $name ( sort keys %$needs_rc ) {
                $self->_emit_rc_release( $name, $decref_hb );
            }
            if ( $current_func->return_type->kind eq 'void' ) {
                $builder->build_ret();
            }
            else {
                my $zero = Brocken::Lindsay::IR::Constant->new( type => $current_func->return_type, value => 0 );
                $builder->build_ret($zero);
            }
        }
    }

    method lower_adjust( $class_name, $adjust_asts ) {
        my $full_name = $class_name . '::ADJUST';
        $current_func = $functions->{$full_name};
        return unless $current_func;
        $builder->set_current_file( $adjust_asts->[0] ? ( $adjust_asts->[0]->file // '' ) : '' );
        $symbols          = {};
        $needs_rc         = {};
        $rc_owner         = {};
        $borrowed_params  = {};
        $class_owned      = {};
        $class_escaped    = {};
        $weak_var         = {};
        $array_owned_elem = {};
        $hash_var         = {};
        $hash_value_type  = {};
        $ref_info         = {};
        $captured_cell    = {};
        $current_func->set_blocks( [] );
        my $entry = $current_func->append_block('entry');
        $builder->position_at_end($entry);
        $current_block = $entry;

        # %__heap_base is the first param (ptr) at index 0
        {
            my $heap_base_param  = $current_func->params->[0];
            my $heap_base_alloca = $builder->build_alloca( Brocken::Lindsay::IR::Type::ptr(), '%__heap_base.addr' );
            $builder->build_store( $heap_base_param, $heap_base_alloca );
            $symbols->{'__heap_base'} = $heap_base_alloca;
        }

        # %__want is the second param (i64) at index 1
        {
            my $want_param  = $current_func->params->[1];
            my $want_alloca = $builder->build_alloca( Brocken::Lindsay::IR::Type::i64(), '%__want.addr' );
            $builder->build_store( $want_param, $want_alloca );
            $symbols->{'__want'} = $want_alloca;
        }

        # $self is the third param (ptr) at index 2
        my $self_val = $current_func->params->[2];
        $symbols->{self} = $self_val;
        $self->populate_field_geps( $class_name, $self_val );
        $promote_any = {};
        for my $adjust_ast ( $adjust_asts->@* ) {
            $builder->set_current_file( $adjust_ast->file // '' );
            $promote_any->{$_} = 1 for keys %{ $self->_scan_promotions( $adjust_ast->body, {} ) };
            $self->_scan_escapes( $adjust_ast->body );
            $self->lower_block_body( $adjust_ast->body );
        }
        unless ( $current_block && $current_block->terminator ) {
            my $decref_hb = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
            for my $name ( sort keys %$needs_rc ) {
                $self->_emit_rc_release( $name, $decref_hb );
            }
            $builder->build_ret();
        }
    }

    # Generate Class::DESTROY. The body runs this class's own user DESTROY blocks in declaration order, then chains
    # to the nearest ancestor that defines DESTROY, so teardown runs derived-to-root. A parent runtime is generated
    # before its child, so an ancestor's Class::DESTROY is already registered when this runs. Managed-field teardown
    # joins here once class-typed fields take ownership (TODO F9); until then a field does not own its referent and
    # releasing it here would double-free.
    method lower_destroy( $class_name, $destroy_asts ) {
        my $full_name = $class_name . '::DESTROY';
        $current_func = $functions->{$full_name};
        return unless $current_func;
        $builder->set_current_file( $destroy_asts->[0] ? ( $destroy_asts->[0]->file // '' ) : '' );
        $symbols          = {};
        $needs_rc         = {};
        $rc_owner         = {};
        $borrowed_params  = {};
        $class_owned      = {};
        $class_escaped    = {};
        $weak_var         = {};
        $array_owned_elem = {};
        $hash_var         = {};
        $hash_value_type  = {};
        $ref_info         = {};
        $captured_cell    = {};
        $current_func->set_blocks( [] );
        my $entry = $current_func->append_block('entry');
        $builder->position_at_end($entry);
        $current_block = $entry;

        # %__heap_base is the first param (ptr) at index 0
        {
            my $heap_base_param  = $current_func->params->[0];
            my $heap_base_alloca = $builder->build_alloca( Brocken::Lindsay::IR::Type::ptr(), '%__heap_base.addr' );
            $builder->build_store( $heap_base_param, $heap_base_alloca );
            $symbols->{'__heap_base'} = $heap_base_alloca;
        }

        # %__want is the second param (i64) at index 1
        {
            my $want_param  = $current_func->params->[1];
            my $want_alloca = $builder->build_alloca( Brocken::Lindsay::IR::Type::i64(), '%__want.addr' );
            $builder->build_store( $want_param, $want_alloca );
            $symbols->{'__want'} = $want_alloca;
        }

        # $self is the third param (ptr) at index 2
        my $self_val = $current_func->params->[2];
        $symbols->{self} = $self_val;
        $self->populate_field_geps( $class_name, $self_val );
        $promote_any = {};
        for my $destroy_ast ( $destroy_asts->@* ) {
            $builder->set_current_file( $destroy_ast->file // '' );
            $promote_any->{$_} = 1 for keys %{ $self->_scan_promotions( $destroy_ast->body, {} ) };
            $self->_scan_escapes( $destroy_ast->body );
            $self->lower_block_body( $destroy_ast->body );
        }

        # Chain to the nearest ancestor DESTROY, strictly above this class.
        unless ( $current_block && $current_block->terminator ) {
            my $cd       = $classes->{$class_name};
            my $ancestor = $cd ? $self->_resolve_method( $cd->{parent}, 'DESTROY' ) : undef;
            if ( $ancestor && $functions->{$ancestor} ) {
                my $hb   = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
                my $want = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $symbols->{'__want'} );
                $builder->build_call( $functions->{$ancestor}, [ $hb, $want, $self_val ], undef );
            }
        }
        unless ( $current_block && $current_block->terminator ) {
            my $decref_hb = $symbols->{'__heap_base'} ? $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} ) : undef;
            for my $name ( sort keys %$needs_rc ) {
                $self->_emit_rc_release( $name, $decref_hb );
            }
            $builder->build_ret();
        }
    }

    # The reclaim thunk (`Class::__destroy`): run the chained DESTROY, release the managed fields this class owns, and
    # free the instance. A compiled release site calls it exactly when the header refcount reaches zero, so the
    # refcount -- not method dispatch -- is what guarantees it runs once. It is split from DESTROY because DESTROY is
    # an ordinary method a user may call repeatedly, while the reclaim must run exactly once.
    method lower_class_destroy($class_name) {
        my $full_name = $class_name . '::__destroy';
        $current_func = $functions->{$full_name};
        return unless $current_func;
        $builder->set_current_file('');
        $symbols          = {};
        $needs_rc         = {};
        $rc_owner         = {};
        $borrowed_params  = {};
        $class_owned      = {};
        $class_escaped    = {};
        $weak_var         = {};
        $array_owned_elem = {};
        $hash_var         = {};
        $hash_value_type  = {};
        $captured_cell    = {};
        $current_func->set_blocks( [] );
        my $entry = $current_func->append_block('entry');
        $builder->position_at_end($entry);
        $current_block = $entry;

        # %__heap_base is the first param (ptr) at index 0
        {
            my $heap_base_param  = $current_func->params->[0];
            my $heap_base_alloca = $builder->build_alloca( Brocken::Lindsay::IR::Type::ptr(), '%__heap_base.addr' );
            $builder->build_store( $heap_base_param, $heap_base_alloca );
            $symbols->{'__heap_base'} = $heap_base_alloca;
        }

        # %__want is the second param (i64) at index 1
        {
            my $want_param  = $current_func->params->[1];
            my $want_alloca = $builder->build_alloca( Brocken::Lindsay::IR::Type::i64(), '%__want.addr' );
            $builder->build_store( $want_param, $want_alloca );
            $symbols->{'__want'} = $want_alloca;
        }

        # $self is the third param (ptr) at index 2
        my $self_val = $current_func->params->[2];
        $symbols->{self} = $self_val;
        my $hb   = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $symbols->{'__heap_base'} );
        my $want = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $symbols->{'__want'} );

        # User DESTROY first, before any managed field is released (spec 8.1).
        my $destroy = $self->_resolve_method( $class_name, 'DESTROY' );
        if ( $destroy && $functions->{$destroy} ) {
            $builder->build_call( $functions->{$destroy}, [ $hb, $want, $self_val ], undef );
        }

        # Cascade: each owned dynamic field loses the reference it holds, and each class-typed instance field is
        # released through the referenced class's own destructor so the child reclaim runs too (spec 8.1). A
        # pointer-typed field (String, array, hash, or a raw ptr) is not RC-tracked, so it has nothing to release.
        my $cd = $classes->{$class_name};
        if ($cd) {
            my $struct_type = $cd->{struct_type};
            for my $fd ( $cd->{fields}->@* ) {
                next unless $self->_field_is_owned_ref($fd);
                my $fptr = $builder->build_struct_gep( $struct_type, $self_val, $fd->{slot_idx}, '%' . $fd->{name} . '.daddr' );
                my $fval = $builder->build_load( $fd->{ir_type}, $fptr );
                if ( $fd->{field_class} ) {
                    $self->_emit_obj_release( $fval, $fd->{field_class}, $hb );
                }
                else {
                    $builder->build_decref( $fval, 0, 0, $hb );
                }
            }
        }

        # Reclaim the instance itself now that its fields are gone.
        my $free = $functions->{'Brocken::Runtime::free_obj'};
        if ($free) {
            $builder->build_call( $free, [ $self_val, $hb ], undef );
        }
        $builder->build_ret();
    }

    # Register a runtime-shaped function: explicit parameters and no hidden __heap_base/__want, so the runtime and
    # the generated id dispatch can call it positionally like any other Brocken::Runtime function.
    method _register_plain_function( $name, $return_type_name, $param_names ) {
        my @params = map { Brocken::Lindsay::IR::Value->new( type => Brocken::Lindsay::IR::Type::ptr(), name => '%' . $_ ) } @$param_names;
        my $fn = Brocken::Lindsay::IR::Function->new( name => $name, return_type => $self->type_from_name($return_type_name), params => \@params );
        $module->add_function($fn);
        $functions->{$name} = $fn;
        return $fn;
    }

    # The byte offsets of a class's owned-reference fields over its whole ancestor chain, in chain order. This is the
    # layout the generic runtime walker reads; a class with none is Leaf and contributes no table.
    method _gc_offset_table($class_name) {
        my $cd = $classes->{$class_name} or return;
        my @offsets;
        for my $fd ( $cd->{fields}->@* ) {
            next unless $self->_field_is_owned_ref($fd);
            push @offsets, $fd->{offset};
        }
        return @offsets;
    }

    # Emit `Brocken::Runtime::gc_scan_class` and `gc_restore_class`: a direct-call switch over the class id in the
    # header that hands the instance and its owned-field offset table to the generic runtime walker. The layout table
    # is a rodata blob of little-endian i64 field offsets (see `_gc_offset_table`), so the compiler emits data plus
    # this small dispatch instead of a bespoke `Class::__scan`/`Class::__restore` body per class. Emitted even for a
    # class-less program so the runtime's `gc_scan_obj`/`gc_restore_refs` always resolve.
    method generate_gc_dispatch() {
        $self->_lower_gc_dispatch( 'Brocken::Runtime::gc_scan_class',    'scan' );
        $self->_lower_gc_dispatch( 'Brocken::Runtime::gc_restore_class', 'restore' );
        $self->_lower_gc_destroy_dispatch;
    }

    method _lower_gc_dispatch( $name, $kind ) {
        my $restore = $kind eq 'restore';
        my $fn      = $self->_register_plain_function( $name, 'void', $restore ? ['obj']               : [ 'obj', 'hb' ] );
        my $walker  = $self->_reflect_runtime( $restore                        ? 'gc_restore_instance' : 'gc_scan_instance' );
        $current_func  = $fn;
        $symbols       = {};
        $current_block = undef;
        $fn->set_blocks( [] );
        my $entry = $fn->append_block('entry');
        $builder->position_at_end($entry);
        $current_block = $entry;
        my $ret_block = $fn->append_block('ret');

        # Only a class with at least one owned field needs a branch: a Leaf class is never buffered by the collector.
        my @classes;
        for my $class_name ( sort { $classes->{$a}{id} <=> $classes->{$b}{id} } grep { $classes->{$_}{id} } keys %$classes ) {
            my @offsets = $self->_gc_offset_table($class_name);
            push @classes, [ $class_name, \@offsets ] if @offsets;
        }
        if (@classes) {
            my $obj    = $fn->params->[0];
            my $hb     = $restore ? undef : $fn->params->[1];
            my $header = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $obj );
            my $id = $builder->build_lshr( $header, Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 32 ) );
            my $test_block = $entry;
            for my $pair (@classes) {
                my ( $class_name, $offsets ) = @$pair;
                my $cid = $classes->{$class_name}{id};

                # Content-derived label (see `_intern_rodata`): two programs may lay out same-named classes differently,
                # and the runtime's cached core blobs share this rodata map, so a fixed per-class label could alias
                # different bytes across compiles.
                my ( $label, $bytes ) = $self->_intern_rodata( pack( 'Q<*', @$offsets ) );
                my $table = Brocken::Lindsay::IR::RodataRef->new( label => $label, bytes => $bytes, type => Brocken::Lindsay::IR::Type::ptr() );
                my $match = $fn->append_block( $kind . '_match_' . $cid );
                my $next  = $fn->append_block( $kind . '_next_' . $cid );
                $builder->position_at_end($test_block);
                my $cond = $builder->build_icmp( 'eq', $id,
                    Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $cid ) );
                $builder->build_cond_br( $cond, $match, $next );
                $builder->position_at_end($match);
                my @args = $restore ? ( $obj, $table, $self->_const_i64( scalar @$offsets ) ) :
                    ( $obj, $hb, $table, $self->_const_i64( scalar @$offsets ) );
                $builder->build_call( $walker, \@args, undef );
                $builder->build_br($ret_block);
                $test_block = $next;
            }
            $builder->position_at_end($test_block);
            $builder->build_br($ret_block);
        }
        $builder->position_at_end($ret_block);
        $builder->build_ret();
        return;
    }

    # Emit `Brocken::Runtime::gc_destroy_class`: a direct-call switch over the class id that runs the instance's
    # resolved DESTROY (hidden args `hb`, `want`, `self`). The collector cannot know an instance's static class, so
    # this is how a reclaimed cycle runs destructors. A class with no DESTROY anywhere on its chain contributes no
    # call; the stub is still emitted (even with no classes) so the runtime always resolves it.
    method _lower_gc_destroy_dispatch() {
        my $fn = $self->_register_plain_function( 'Brocken::Runtime::gc_destroy_class', 'void', [ 'obj', 'hb' ] );
        $current_func  = $fn;
        $symbols       = {};
        $current_block = undef;
        $fn->set_blocks( [] );
        my $entry = $fn->append_block('entry');
        $builder->position_at_end($entry);
        $current_block = $entry;
        my $ret_block = $fn->append_block('ret');
        my @classes   = sort { $classes->{$a}{id} <=> $classes->{$b}{id} } grep { $classes->{$_}{id} } keys %$classes;

        if (@classes) {
            my $obj    = $fn->params->[0];
            my $hb     = $fn->params->[1];
            my $header = $builder->build_load( Brocken::Lindsay::IR::Type::i64(), $obj );
            my $id = $builder->build_lshr( $header, Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 32 ) );
            my $test_block = $entry;
            for my $class_name (@classes) {
                my $cid          = $classes->{$class_name}{id};
                my $destroy_name = $self->_resolve_method( $class_name, 'DESTROY' );
                my $target       = $destroy_name ? $functions->{$destroy_name} : undef;
                my $match        = $fn->append_block( 'destroy_match_' . $cid );
                my $next         = $fn->append_block( 'destroy_next_' . $cid );
                $builder->position_at_end($test_block);
                my $cond = $builder->build_icmp( 'eq', $id,
                    Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => $cid ) );
                $builder->build_cond_br( $cond, $match, $next );
                $builder->position_at_end($match);

                if ($target) {
                    my $zero = Brocken::Lindsay::IR::Constant->new( type => Brocken::Lindsay::IR::Type::i64(), value => 0 );
                    $builder->build_call( $target, [ $hb, $zero, $obj ], undef );
                }
                $builder->build_br($ret_block);
                $test_block = $next;
            }
            $builder->position_at_end($test_block);
            $builder->build_br($ret_block);
        }
        $builder->position_at_end($ret_block);
        $builder->build_ret();
        return;
    }

    # Bind a symbol for each field this class *declares*, so a method body can name it bare. An inherited field is
    # not bound: fields are lexical to the class that declares them (an inherited method sees its own class's fields
    # because it was lowered against that class, whose slot offsets are a prefix of ours).
    method populate_field_geps( $class_name, $self_val ) {
        my $cd = $classes->{$class_name};
        return unless $cd;
        my $struct_type = $cd->{struct_type};
        for my $fd ( $cd->{own_fields}->@* ) {
            my $field_ptr = $builder->build_struct_gep( $struct_type, $self_val, $fd->{slot_idx}, '%' . $fd->{name} . '.addr' );

            # An array field is addressed by its element base. Inline storage already sits at that GEP, while a
            # pointer array's GEP points at the slot holding the base, so `@name` must dereference it. A hash field
            # is an opaque pointer slot and answers to `%name`.
            if ( $fd->{kind} eq 'array' ) {
                $symbols->{ '@' . $fd->{name} } = $field_ptr;
            }
            elsif ( $fd->{kind} eq 'hash' ) {
                $symbols->{ '%' . $fd->{name} } = $field_ptr;
            }
            else {
                $symbols->{ $fd->{name} } = $field_ptr;
            }
        }
    }

    # If `$name` names an array field of `$class_name`, return its record; otherwise undef. The symbol for a field
    # array is always a struct GEP, which is how a field array is told apart from a local `@name` (an alloca).
    method field_array_record( $class_name, $name ) {
        my $cd = $class_name ? $classes->{$class_name} : undef;
        return undef unless $cd;
        my ($fd) = grep { $_->{name} eq $name && $_->{kind} eq 'array' } $cd->{own_fields}->@*;
        return $fd;
    }

    # Auto-generated accessor and constructor lowering
    method generate_reader( $class_name, $field_ast, $mname ) {
        my $full_name = $class_name . '::' . $mname;
        $current_func = $functions->{$full_name};
        return unless $current_func;
        $builder->set_current_file( $field_ast->file // '' );
        $current_func->set_blocks( [] );
        my $entry = $current_func->append_block('entry');
        $builder->position_at_end($entry);
        $current_block = $entry;
        my $self_val    = $current_func->params->[2];
        my $cd          = $classes->{$class_name};
        my $struct_type = $cd->{struct_type};
        my ($fd)        = grep { $_->{name} eq $field_ast->name } $cd->{own_fields}->@*;
        my $field_ptr   = $builder->build_struct_gep( $struct_type, $self_val, $fd->{slot_idx}, '%' . $fd->{name} . '.addr' );

        # A scalar field loads its value. An array/hash reader hands back a pointer: the element base for an inline
        # array (the GEP itself), or the pointer held in the slot for a pointer array or a hash.
        my $loaded;
        if ( $fd->{kind} eq 'array' ) {
            $loaded = $fd->{inline} ? $field_ptr : $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $field_ptr );
        }
        elsif ( $fd->{kind} eq 'hash' ) {
            $loaded = $builder->build_load( Brocken::Lindsay::IR::Type::ptr(), $field_ptr );
        }
        else {
            $loaded = $builder->build_load( $fd->{ir_type}, $field_ptr );
        }
        $builder->build_ret($loaded);
    }

    method generate_writer( $class_name, $field_ast, $mname ) {
        my $full_name = $class_name . '::' . $mname;
        $current_func = $functions->{$full_name};
        return unless $current_func;
        $builder->set_current_file( $field_ast->file // '' );

        # Isolate the symbol table: the reclaim cascade below may consult `__want`, and a stale entry from the
        # previously lowered function would name an alloca belonging to a different function.
        $symbols = {};
        $current_func->set_blocks( [] );
        my $entry = $current_func->append_block('entry');
        $builder->position_at_end($entry);
        $current_block = $entry;
        my $self_val    = $current_func->params->[2];
        my $value_val   = $current_func->params->[3];
        my $cd          = $classes->{$class_name};
        my $struct_type = $cd->{struct_type};
        my ($fd)        = grep { $_->{name} eq $field_ast->name } $cd->{own_fields}->@*;
        my $field_ptr   = $builder->build_struct_gep( $struct_type, $self_val, $fd->{slot_idx}, '%' . $fd->{name} . '.addr' );

        if ( $fd->{ir_type}->kind eq 'dynamic' && !$fd->{weak} ) {

            # The writer takes the caller's value (borrowed) and must own a reference of its own in the field. The
            # accessor has no `__heap_base` symbol, so hand it its own hidden parameter for the decref. A `:weak`
            # field stores the pointer without taking ownership, so it uses the plain store below.
            $self->_emit_owned_store( $value_val, $field_ptr, $fd->{ir_type}, 0, 0, $current_func->params->[0] );
        }
        elsif ( $fd->{field_class} && !$fd->{weak} ) {

            # A class-typed field: the writer owns a reference to the borrowed argument and releases whatever the
            # field held before through the child's destructor.
            $self->_emit_class_owned_store( $value_val, $field_ptr, $fd->{field_class}, 0, 0, $current_func->params->[0] );
        }
        else {
            $builder->build_store( $value_val, $field_ptr );
        }
        $builder->build_ret($self_val);
    }
};
#
1;
