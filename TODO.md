# Brocken Compiler Implementation Roadmap & Task List

This document is the authoritative engineering tracker for bringing the Brocken compiler from its baseline (`v0.0.1`) to complete conformance with `spec.md` (`v0.1.0+`).

---

## 1. Critical Backend Correctness & Linking (Release Blockers)

- [x] **Shift Reload Omission:** Corrected `%reads_dst` in `RegAlloc.pm` to track `lshr`/`ashr`.
- [x] **`umulh` Liveness Gap:** Added `umulh` to `%reads_dst` and `%rmw` in `RegAlloc.pm`.
- [x] **x86-64 Mixed Arg Sum:** Fixed register allocator spill pressure on mixed integer/float calling sequences.
- [x] **F17 - Unbounded Stack Growth:** Heap-promoted dynamic arrays and static arrays $> 4\text{ KiB}$ via `alloc_array`, recycling slabs at loop back-edges.
- [x] **i128 Unsigned Div/Rem:** Corrected ARM64 high-half remainder accumulation and RISC-V 12-bit displacement spills.
- [x] **Fresh-Fiber Stack Guard:** Routed fiber handoff values through FCB slots on ARM64 and RISC-V, preserving `arg0` for `%__heap_base`.
- [x] **RISC-V Large-Frame Callee Saves:** Materialized displacements $> 2047$ bytes through `t0` via `LUI`/`ADDI`/`ADD`.
- [x] **RISC-V Caller-Save Scratch Clobber:** Reserved argument registers `a0-a7` during caller-save/restore emission to force scratch into `t0-t6`.
- [x] **Nondeterministic Codegen:** Deterministic sorting applied across `RegAlloc.pm`, codegen maps, and ELF64 `.hash` chains. Pinned PE timestamps via `SOURCE_DATE_EPOCH`.
- [x] **Linker Rodata Seeding:** `Brocken::compile()` seeds `$linker->set_rodata()` to resolve string constants across all compilation flows.
- [x] **Store Width Preservation:** Enforced narrow store widths in `Builder.pm` and across all four backend lowerers (`X86_64`, `ARM64`, `RISCV64`, `Wasm`).
- [ ] **RISC-V i128 Signed Div/Rem (Open):**
  - [ ] Signed 128-bit `div`/`rem` returns incorrect constants under `qemu-riscv64` and native hardware (`t/30000_jenny/32000_codegen/32650_i128_arithmetic_native.t`).
  - [ ] Implement 64-bit fast-path in `RISCV64.pm` when high words are zero (`hi_lhs == 0 && hi_rhs == 0`).
  - [ ] Replace the 128-iteration fully-unrolled shift-subtract sequence (~5,190 instructions) with a compact looped algorithm or library helper to relieve extreme register pressure.
- [x] **Wasm Rodata & Data-Segment Support:**
  - [x] `Lowerer::Wasm` now handles `RodataRef` (`_wasm_push` branch), so boxed string literals get a real address instead of garbage.
  - [x] `lea_rodata` encoding in `Codegen::Wasm` (a `i64.const` placeholder fixed up with `rodata_addr`) and a Data section (id 11) plus `_rodata_base`/`_rodata_layout`/`_initial_pages` in `Linker::Wasm`, ported from the native backends.
  - [x] Wasm execution is validated in CI: `wasmtime` is provisioned and smoke-tested in `.github/workflows/ci.yml`, and the Wasm tests run through `wasmtime` (or `node`) when available.

---

## 2. Memory Model & Garbage Collection (`core.brocken` & Immix)

Goal: Complete fidelity with the Blackburn & McKinley (PLDI 2008) Immix paper and Bacon & Rajan (ECOOP 2001) trial deletion paper.

- [x] **Immix Block Owner Derivation:** Corrected block base masking using arena-relative offsets (`block_of`) instead of naive `ptr & ~0x7FFF`.
- [x] **Bacon & Rajan Synchronous Trial Deletion:**
  - [x] Wired automatic threshold sweep (`maybe_gc_drain`) triggered when `suspect_count >= 256`.
  - [x] Implemented re-entrancy sentinel (`suspect_count = -1`) to protect Phase 3 `DESTROY` sweeps from mutating the suspect ring.
  - [x] Implemented MarkGray, ScanBlack, and multi-stage collection across Lists, Hashes, and Class instances via compiler-generated `__scan`/`__restore` hooks.
  - [x] Integrated `gc_destroy_class` to run user `DESTROY` blocks on confirmed cyclic garbage before memory reclamation.
- [x] **Shared Class Scan Offset Table:** Class instances are scanned through one offset table in `core.brocken` (`a2024db`) instead of the per-class textual `__scan`/`__restore` expansion.
- [x] **Object Resurrection Protection:** `Class::__destroy` inspects `$self` refcount following user `DESTROY`; if `RC > 0`, reclamation and field cascades abort, keeping the instance alive.
- [x] **LIFO Field Teardown:** Cascading field teardown in `Class::__destroy` decrefs managed fields in reverse declaration order.
- [x] **Segregated Free Lists (`free16_head` & `free_big_head`):**
  - [x] `free16_head` handles hot-path 16-byte Fat Scalar reclamation.
  - [x] `free_big_head` recycles variable-length Tag 8 (Hash) and Tag 9 (Array) memory slabs via size-matched reuse.
- [x] **Native-Width Header Optimization:** Replaced 64-bit load-mask-shift operations with direct `u16`/`u8` accessors for refcounts, GC flags, and type tags.
- [x] **ICB Accessor Inlining:** Inlined compile-time constant offsets in `bump_alloc`, `decref`, and `free_obj`.
- [x] **Memory Limit Check Hoisting:** Hoisted memory budget checks out of the hot `free16_head` path into fresh line/block allocations.
- [x] **Immix Line Compaction & Evacuation (Whitepaper Parity):**
  - [x] Add opportunistic line evacuation: detect fragmented blocks during sweep and evacuate live objects into contiguous lines.
  - [x] Track two-bit line states (*Free*, *Live*, *Pinned*) to handle multi-line spans across collection cycles.
- [x] **Out-of-Line Large Object Space (LOS):**
  - [x] Isolate allocations $\ge 4\text{ KiB}$ from the 32 KiB tiled Immix grid into distinct OS virtual memory allocations (`mmap`/`VirtualAlloc`).
  - [x] Update `block_of($hb, $addr)` to distinguish contiguous Immix blocks from LOS descriptors.

---

## 3. Caller-Borrows Contract & Lifetime Tracking

- [x] **F3 - Borrowed `Any` UAF:** Callee treats dynamic `Any` parameters as borrowed (`$borrowed_params`), omitting scope-exit decrefs.
- [x] **F5 - Scoped Loop Cleanup:** `_emit_loop_cleanup` decrefs only variables introduced within the current loop iteration scope.
- [x] **F9 - Class Field Ownership:** Dynamic field stores take ownership (`incref`) and decref displaced values across constructors, accessors, and field assignments.
- [x] **F12 - Branch-Body Scope Cleanup:** `if`/`elsif`/`else` bodies execute block-scoped cleanup, eliminating per-iteration leaks.
- [x] **F13 - Return Ownership Normalization:** Pre-pass classifies function return ownership; callers consume owned references (`+1`) without duplicate increfs.
- [x] **Instance Ownership:** Non-escaping fresh instances (`Class->new`) are reclaimed at scope exit via `Class::__destroy`.
- [x] **Field-Return Promotion:** Returning an instance field promotes the field to an owned reference (`incref`), ensuring values outlive temporary receiver parents.
- [x] **Managed Array Element Ownership:** Local `Any` arrays (`Tag 9`) track element ownership via `array_zero` and `array_release`.
- [x] **Weak Reference Semantics (`:weak`):**
  - [x] `:weak` fields and variables store pointers without taking refcount ownership.
  - [x] `builtin::weaken`, `builtin::unweaken`, and `builtin::is_weak` toggle ownership tracking on locals.
- [ ] **Automated Perceus Borrow Inference (PLDI 2021):**
  - [ ] Implement middle-end analysis to infer borrow annotations automatically.
  - [ ] Implement RC elision to cancel redundant adjacent `incref`/`decref` instructions.
  - [ ] Lower terminal lexical uses into affine `Move` transfers.

---

## 4. Language Syntax & Frontend (`Katsuro`)

- [x] **Subroutine Return Syntax:** Replaced `-> Type` with `:returns(Type)` across all grammar productions, runtime files, and tests.
  - [x] Returning from outside of a sub/method is a runtime warning just like Perl.
  - [x] **Implicit last-expression returns** — a sub or method whose body falls off its end returns its final expression (and infers the return type from it); a `void` body discards it.
  - [x] **Returning a string literal** — a `String`-returning sub or method may return a string literal. The literal reaches the lowerer as a rodata reference (a label, not a register), and the return path materialises it into the return register on every native backend (x86_64, ARM64, RISC-V) instead of passing the label through as an uninitialised virtual register.
- [x] **Defined-Or & Conditional Assignment:** Implemented `//`, `//=`, and `||=` across variables and class fields.
- [x] **Package Scoping:** Implemented `package NAME;` and `package NAME { ... }` with version parsing and automatic symbol qualification.
- [x] **Compile-Time Pseudo-Constants:** Implemented `__PACKAGE__`, `__CLASS__`, `__FILE__`, and `__LINE__`.
- [x] **Subroutine Forward Prototypes:** Implemented `sub f();` prototype declarations without code bodies.
- [x] **Postfix Conditionals:** Implemented statement modifiers `stmt if cond;` and `stmt unless cond;`.
- [x] **Range Induction Loops:** `for my $i (0 .. 1000)` lowers to register induction loops without array allocation.
- [x] **Compound Assignments:** Implemented `+=`, `-=`, `*=`, `/=`, `%=`, `&=`, `|=`, `^=`, `<<=`, `>>=`, `.=`.
- [x] **`for` / `foreach` Iteration:** Implemented typed iteration over array elements and flat lists with `my` loop variables.
- [x] **`want` Intrinsic:** Implemented `want('scalar')`, `want('list')`, `want('void')`, and type queries via hidden `%__want` injection.
  - [x] **List context in argument lists** — every argument of a call or method call is evaluated in list context (like Perl), so a call directly in argument position is told `want('list')`. The context is dropped as soon as the argument descends into an operator that imposes its own scalar context.
- [x] **Arity Validation (F14):** Enforced compile-time parameter count checks for function and method calls.
- [x] **Untyped Receiver Method Calls:** Method calls on `Any` boxes unbox the object payload pointer automatically.
- [x] **Empty Function Bodies (F16):** Subroutines with empty bodies `sub f() {}` emit valid epilogues and default returns.
- [x] **Short-Circuiting Logic (`&&`, `||`, `//`):**
  - [x] Replaced eager SSA evaluation in `lower_binop` with CFG-level branching blocks to short-circuit RHS side effects.
  - [x] `||`/`&&` now use Perl *value* semantics (the deciding operand is yielded, not a boolean) with unified result typing.
- [x] **Advisory Native Types:**
  - [x] A native local assigned a value its kind cannot hold is promoted to `Any` for the whole function with a compile-time warning (all native types, `bool` included).
  - [x] Dynamic/unknown sources keep the native slot and emit a runtime store guard warning instead.
- [ ] **Single Evaluation in Compound Assignments:**
  - [ ] Lower compound assignments so complex target indices (e.g. `%map{compute()} += 1`) evaluate keys exactly once.
- [ ] **Full Postfix Dereferencing (`postderef`):**
  - [ ] Add lexer and parser support for `->$*`, `->@*`, `->%*`, and array/hash slice syntax `->@[...]`, `->@{...}`.
- [ ] **Perl Special Variables:**
  - [x] A registry (`Brocken::Katsuro::Special`) is the one place that decides what a reserved spelling means. A punctuation `$`-variable (`$$`, `$!`, `$@`, `$?`, `$0`, ...) lexes as a single token, and every reserved name routes through the registry: a *lexical* special lowers through the ordinary variable machinery, a *global* one reads runtime state, and an *unsupported* one is a clear compile error rather than a silent `undef`.
  - [x] `$_` (the implicit `for`/`foreach` loop variable), `$a`/`$b` (the `sort` comparison variables), and `$@`/`$EVAL_ERROR` (the last failing `try`'s payload, cleared by a later successful `try`).
  - [x] `@_` (the running sub's arguments) and the implicit `shift`/`pop`: a sub or method written *without* a parameter list (`sub f { ... }`, `method f { ... }`) is variadic, accepting any number of arguments that are boxed into one growable `Any` array bound to `@_`. `shift`/`pop` with no operand act on `@_`, and `push`/`unshift` grow it; the hidden argument array travels as a `%__args` parameter and is released at the callee's scope exit. A declared parameter list (`sub f() {}`, `sub f($x) {}`) keeps its fixed arity and does not expose `@_`, and reading `@_` outside a variadic sub is a clear compile error.
  - [ ] `@ARGV`, `%ENV`, `$$`, `$!` are reserved but still a compile error until their runtime backing exists.
- [ ] **Named Parameters in Subroutines:**
  - [ ] Support colon-prefixed named parameters in signatures: `sub configure(String $host, :i64 $port = 8080)`.
  - [ ] Lower call-site fat-comma pairs (`port => 9000`) into matching parameter slots.
- [ ] **Multi-Value Tuple Returns:**
  - [ ] Extend `:returns(Type, ...)` to return $> 2$ values by allocating hidden return slots on the caller stack frame.
- [x] **Anonymous Subs & Closures:**
  - [x] Support anonymous subroutine expressions (`sub (...) { ... }`).
  - [x] Emit bare function pointers for non-capturing subs and Immix Environment Records for capturing closures. Captures are by reference through heap cells, a call goes through `Instruction::CallIndirect`, and the Wasm backend rejects closures at lowering rather than miscompiling them.
- [ ] **Persistent Lexicals (`state`):**
  - [ ] Implement `state` variable declarations once writable program-global storage is available.
- [x] **Optional trailing semi-colons** on final/only statements in blocks. The `;` is optional on the last statement of a block (Perl's rule): a statement whose next token is `}` or EOF may drop its terminator, while a statement in the middle of a block may not. Every simple-statement form shares one `_semicolon` helper, so a final `return`, `my`, assignment, `say`, `last`/`next`, postfix modifier, or class field may all end a block without one. A bare `return` may also now be followed directly by a postfix `if`/`unless` (`return if $x`).
- [x] **Optional parentheses on subs.** A call to a known sub may omit its parentheses: the name is followed by a comma-separated argument list that runs to the end of the statement (or the enclosing delimiter). `render2 'Alex'` is `render2('Alex')`; a comma immediately after the name makes it a zero-argument call, so `say render, render2 'Alex'` is `say(render(), render2('Alex'))`. The set of known subs is collected from the whole token stream, so a call may name a sub declared later in the file. This is syntactic, not signature-driven: `render 'Test'` on a zero-parameter sub parses and is then an ordinary arity error. A known sub name stays a bareword before `(`, `->`, `{`/`}`, `[`/`]`, and `=>`. `say`/`print` may likewise drop their parentheses and take a bare list.

---

## 5. Built-in Functions & Containers

- [x] **O(1) Open-Addressing Hash Table:** Implemented power-of-two hash tables with linear probing, tombstones, and automatic doubling.
- [x] **Insertion-Ordered Hash Iteration:** Implemented doubly-linked bucket threading (`prev`/`next` indices) for $O(N)$ insertion-ordered `keys` and `values`.
- [x] **Hash Builtins:** Implemented `keys %h`, `values %h`, `exists %h{k}`, and `delete %h{k}`.
- [x] **Hash Slices, Merge & `each`:** `@h{@keys}` slices (`32e15d4`), whole-table merge/copy on assignment (`cb4cf72`), and insertion-ordered `each %h` (`eaa9646`) are managed `core.brocken` routines.
- [ ] **Hash Aggregation:** Aggregating over a hash's values (e.g. summing them) is still open.
- [x] **Array Mutators:** Implemented `push @a, $v`, `pop @a`, `shift @a`, and `unshift @a, $v` for growable Tag 9 arrays, for both `i64` and managed (`Any`) element arrays (the latter takes/drops a reference per inserted/removed box).
- [x] **`splice` & Geometric Growth:** `splice @a, $offset, $length, @list` is a managed `core.brocken` routine (`9fc9ed9`), and Tag 9 arrays grow geometrically (doubling), so a run of appends is amortized O(1) (`b2940b7`).
- [x] **Array Slices:** `@a[LIST]` reads (a Tag 7 list in list context, the slice's last element in scalar context) and `@a[LIST] = @values` stores are implemented end to end; the lowering still lives in the frontend lowerer, so relocating it to `core.brocken` is open (see §9).
- [x] **Array `map` / `grep`:** `map { BODY } @a` and `grep { BODY } @a` lower to `Brocken::Runtime::array_map` / `array_grep` over a growable i64 array. The block binds `$_` and is an ordinary anonymous sub, so captures work through the closure machinery. Native targets only; the Wasm backend rejects closures.
- [x] **`sort`:** `sort { BODY } @a` lowers to `Brocken::Runtime::array_sort`, a stable insertion sort over a copy of the growable i64 array. The block binds `$a`/`$b` and returns the `<=>` ordering (negative/zero/positive), and `<=>` itself is now an operator. Like `map`/`grep`, the block is an ordinary anonymous sub, so captures work; native targets only.
- [ ] **Array Length in Scalar Context:** `@a` used as a scalar should yield the element count (Perl's rule) or be a clear compile error. Today it lowers through `lower_var_ref` to the array base pointer, so `my i64 $n = @a;` silently yields a truncated address and `my i64 $n = @_;` faults. Fix the scalar-context lowering (load the tag-9 count) and cover `@a`, `@_` and a `for (@a)` iterable, or reject the form with a diagnostic.
- [x] **Auto-Increment & Decrement (`++` / `--`):**
  - [x] Implemented pre/post increment/decrement for numbers, string pointers, and dynamic `Any` slots.
  - [x] Implemented Perl ASCII carry rules for strings matching `/^[a-zA-Z]*[0-9]*\z/`.
- [x] **`undef` and `defined` Semantics:**
  - [x] `undef` literal lowers to null box (Tag 0, Payload 0).
  - [x] Mutator `undef($var)`, `undef(@arr)`, and `undef(%hash)` empties containers in place.
  - [x] `defined $var` tests for non-null tags on managed types and folds to true for native types.
- [x] **`say` / `print` Stringification & Variadic Concatenation:** Each argument is stringified (an integer, float, or boxed `Any` through its header tag; a `String` is passed through unchanged) and the pieces concatenated through the managed `str_concat` into the single pointer `puts` takes, so `say('a', 'b')` prints `ab` rather than only the first argument. `say()` with no argument prints one empty line.
- [x] **Process & Diagnostic Builtins:**
  - [x] Implemented `exit($code)` with proper unboxing, string coercion, and default `0` termination. Parentheses are optional, so `exit 0` is `exit(0)`. An `exit` in `_BROCKEN_ENTRY` (the top level) lowers to the entry's return, so `exit N` matches a top-level `return N` on every target (the PE/ARM64 stubs truncate the status to 8 bits, MachO hands it to `exit`); an `exit` inside a nested function calls libc `exit`.
  - [x] Implemented zero-allocation runtime warning infrastructure (`rt_warn`, `rt_print_u64`, `rt_warn_non_numeric`, `str_to_i64_checked`) streaming directly to `stderr` (FD 2).
  - [x] Implemented `warn(@msgs)` formatting messages to `stderr`.
  - [x] Implemented `die(@msgs)` raising SJLJ exceptions or terminating process with status 255.
  - [x] Dropped the stray `rt_warn("str_is_numeric")` / `rt_warn("str_to_i64_checked")` trace calls that polluted `stderr`.
- [x] **Core Utility Builtins (`builtin::`):**
  - [x] Implemented `true`, `false`, `is_tainted`, `is_bool`, `created_as_string`, `created_as_number`, `stringify`, `numify`, `refaddr`, `reftype`, `blessed`.
  - [x] Implemented `ceil`, `floor`, `inf`, `nan`, `trim`, `indexed`.
- [ ] **String Builtins in `core.brocken`:** `str_cmp` moved off libc `strcmp` (`489675f`). Still open: `substr`, `index`, `rindex`, `lc`, `uc`, `lcfirst`, and `ucfirst` — implement them as pure Brocken helpers (`Brocken::load_i8`/`store_i8`, `ptr_add`) instead of lowerer codegen.
- [ ] **Variadic Float Formatting:**
  - [ ] Lower `sprintf("%f")` float stringification according to architecture variadic ABIs (setting `%al` on x86_64, integer register duplication on RISC-V).

---

## 6. Object-Oriented Features (`perlclass`)

- [x] **Encapsulated Class Declarations:** Block form `class Name { ... }` and statement form `class Name;`.
- [x] **Field Declarations & Attributes:** Implemented `field` with `:param`, `:reader`, `:writer`, `:accessor`, and `:weak`.
- [x] **Automated Accessor Synthesis:** Strips exactly one leading underscore for accessors (`$_x` $\to$ `x()`, `set_x()`).
- [x] **Chained Mutators:** Synthesized `:writer` accessors return `$self`.
- [x] **Initializers & `ADJUST`:** Field defaults (`=`, `//=`, `||=`) and multiple `ADJUST` blocks execute in declaration order.
- [x] **Single Inheritance (`:isa`):** Static ancestor resolution and field layout extension.
- [x] **`SUPER::` Dispatch:** Method calls using `SUPER::method(...)` resolve to ancestor implementations.
- [x] **Destructor Chaining (`DESTROY`):** Executes derived-to-root upon refcount zero.
- [ ] **Component Pascal Role Flattening:**
  - [ ] Parse `role Name { ... }` with method requirements (`requires`).
  - [ ] Implement `adjoin RoleName;` to inline role fields and methods at compile time with zero vtable overhead.

---

## 7. Exception Handling & SJLJ

- [x] **SJLJ Landing Dispatcher:** `try/catch/finally` lowers to `setjmp`/`longjmp` state machines on `ICB::EXCEPTION_HANDLER_STACK`.
- [x] **Runtime SJLJ Helpers:** Handler push/pop and throw live in `core.brocken` (`rt_push_handler`/`rt_pop_handler`/`rt_throw`, `c478cf1`) rather than inline in the lowerer's CFG generation.
- [x] **F4 - Handler Stack Cleanup:** `return`, `last`, and `next` pop active exception handlers before jumping.
- [x] **F18 - Catch-Variable Scope Safety:** Catch variables are bound by bare name with unique allocas, preventing nested catch clobbering.
- [x] **String Exception Payloads in `catch`:**
  - [x] Widen `ICB::THROWN_VALUE` handling so `catch ($err)` binds managed string objects from `die`. Thrown values are carried as boxed `Any`, so `catch` binds strings as well as native values (`d3b4340`).
- [ ] **Zero-Cost DWARF Unwinding (v0.0.2):**
  - [ ] Transition from `setjmp`/`longjmp` to table-driven DWARF `.eh_frame` unwinding.
  - [ ] Generate Windows SEH `.pdata`/`.xdata` tables on PE32+ targets.

---

## 8. Concurrency, Isolates & Channels

- [x] **Share-Nothing Isolates:** Independent Immix heaps with ICB pinned to hardware registers (`r14`, `x28`, `s11`).
- [x] **Cooperative Fibers:** M:N coroutines with 64 KiB stacks switched via assembly `ctx_swap` using derived FCB layouts.
- [ ] **Bounded CSP Channel Implementation:**
  - [ ] Implement Channel Control Block (CCB) ring buffer in shared `.data` protected by inlined mutex and condition variable sequences.
  - [ ] Implement channel intrinsics: `chan_create($cap)`, `chan_send($c, $v)`, `chan_recv($c)`, `chan_close($c)`.
  - [ ] Implement deep-copy serialization for aggregates sent across channels with cycle-detection traversal.
- [ ] **Isolate Heap Reclamation:**
  - [ ] Ensure `isolate_join($iso)` unmaps and reclaims the terminating Isolate's entire Immix arena and ICB memory.

---

## 9. Compilation Pipeline, Memory & Freestanding Support

- [x] **Parser AST Caching:** Cached parsed `core.brocken` AST structure via `state %core_ast_cache`.
- [x] **Path Lookup Caching:** Cached `DEFAULT_RUNTIME` resolution across compiler instances.
- [x] **Stable Rodata Labels:** String constants intern to content-derived labels (`__str_<md5>`), so the back ends' cached core-runtime blobs keep resolving to the right literals across compilations (and emitted images are deterministic).
- [x] **Cache Regression Test:** `t/40000_runtime/40160_runtime_core_cache.t` asserts a shared rodata label never names different bytes in another compile, that a literal always interns to the same label, that repeated compilation is deterministic, and that a second program in one process still prints its own literals.
- [ ] **Acyclic IR by Construction:**
  - [ ] Weaken container back-references (`Function` $\to$ `Block`, `Block` $\to$ `Instruction`, `Phi` incoming blocks) to allow automatic Perl garbage collection without manual `$module->release()`.
- [ ] **Lowered Core Module Snapshotting:**
  - [ ] Snapshot lowerer symbol and class state after compiling `core.brocken` to avoid re-lowering runtime IR on every user compile.
- [ ] **Runtime Relocation to `core.brocken`:** Move data-structure heavy lifting into the self-hosted runtime, while lexical scoping, CFG/SSA construction, and register allocation/machine-code emission stay in the compiler (`Katsuro`/`Lindsay`/`Jenny`).
  - [x] Low-level zero-allocation stderr writing (`rt_write_stderr`, `rt_warn`, `rt_print_u64`).
  - [x] Numeric string validation and coercion (`str_is_numeric`, `str_to_i64_checked`).
  - [ ] String helpers (`substr`, `index`, `rindex`, `lc`, `uc`, `lcfirst`, `ucfirst`); `str_cmp` is already off libc `strcmp` (`489675f`).
  - [ ] **Advanced Container Helpers:** Relocate complex array slicing, mapping/filtering, and hash aggregation logic from frontend lowerers into pure Brocken runtime routines.
    - [x] Mapping/filtering (`array_map`/`array_grep`, `46b4d55`), hash merge/slices/`each` (`cb4cf72`, `32e15d4`, `eaa9646`), and `array_splice` (`9fc9ed9`).
    - [ ] Array slicing (`@a[1..3]`, implemented in the frontend lowerer) and hash aggregation.
  - [x] **Exception Handling Frames:** Encapsulate SJLJ handler registration/unwinding helpers into `core.brocken` (`c478cf1`).
  - [x] **Class Scan Hooks:** Scan class instances through a shared offset table in `core.brocken` instead of per-class `__scan`/`__restore` (`a2024db`).
- [ ] **Staged Freestanding (No-libc) Builds:**
  - [ ] Add `libc => 0|1` configuration flag to `Brocken->new()`.
  - [ ] Implement freestanding I/O: raw `write(2)` syscall for `say`/`print`, inline string comparison, and inline `itoa`/`ftoa`.
  - [ ] Lower `exit` to raw platform syscall instead of libc dynamic import.
  - [ ] Implement Linux/BSD `clone`-based isolates without `libpthread`.

---

## 10. Tooling & Test Infrastructure

- [x] **5-Digit Test Band Renumbering:** Standardized test directory bands (`00000_basic`, `10000_katsuro`, `20000_lindsay`, `30000_jenny`, `40000_runtime`, `50000_fuzz`).
- [x] **Fuzz Replay Mechanism:** Reversible compact hex `case_id` encoding implemented in `Brocken::Fuzz`.
- [ ] **Fuzzer Corpus Expansion (F0–F9):**
  - [ ] F0: Add `bool`, `i128`, `f64`, boxed `Int`, and `String` generators.
  - [ ] F3: Add array and class property mutation fuzzing.
  - [ ] F4/F5: Implement automated delta-debugging test case minimizer (`_minimize`).
- [ ] **Unified `bkn` CLI Tool:**
  - [ ] Build standalone `bkn` driver binary supporting `build`, `run`, `test`, `clean`, and `new`.
- [ ] **AST-Based Formatter (`bkn fmt`):**
  - [ ] Implement canonical AST pretty-printer (4-space indent, K&R braces, normalized spacing).
- [ ] **Language Server Protocol (`bkn lsp`):**
  - [ ] Implement stdio JSON-RPC daemon providing hover information, completions, and compiler diagnostics.
