# Brocken Compiler Implementation Roadmap & Task List

This document is the authoritative engineering tracker for bringing the Brocken compiler from its baseline (`v0.0.1`) to complete conformance with `spec.md` (`v0.1.0+`).

> **Current high priority:** after the outstanding platform regressions are closed, land the object/linker system and persistent compilation cache tracked in §9 before continuing broad platform work. The full test suite pays the core-runtime lowering cost in every fresh process, which makes cross-platform iteration unnecessarily slow.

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
- [x] **RISC-V i128 Signed Div/Rem:** Fixed the sign handling and low-word corner cases under `qemu-riscv64` and native hardware (`25048ad`).
  - [x] Signed cases now agree with the reference results in `t/30000_jenny/32000_codegen/32650_i128_arithmetic_native.t`.
  - [x] `RISCV64.pm` takes the 64-bit fast path when both high words are zero, avoiding the wide loop for ordinary values.
  - [x] The old 128-iteration fully-unrolled shift-subtract sequence is replaced by a compact loop, relieving the register pressure that caused the incorrect constants.
- [x] **Intermittent Mixed-Width Ordering Failure:** Root-caused as a host-side first-launch anomaly, not mixed-width coercion or PE codegen. Saved failing images are byte-identical to known-good images apart from the PE timestamp, their full disassembly is identical, and immediate reruns always return the expected code. Patching the program's return value and even the PE entry stub to return a distinctive code still produced exit `0` on affected launches, proving the generated code was never reached. The test now uses the standard `answers`/`run_exec` helper; `run_exec` retries the exact same image once on a nonzero-expected/zero-observed, signal-free first launch and emits a diagnostic, then fails if the second launch also disagrees.
- [x] **Raw-Image Launch Retry:** Added `run_status($file, expected_exit => $n)` to `Test2::Tools::Brocken` and routed every test that launches a linked Brocken image through it, so the one-shot first-launch exit-0 retry also covers tests that inspect `$? >> 8` themselves. Passing `expected_exit => 0` disables the retry when zero is the expected result.
- [x] **Internal-Label Liveness Gap:** Fuzz case `02293501a20000001405` was a deterministic access violation, not a Windows spawn flake. A block split by a branch back to an internal label kept only post-label names that were also defined before the label in its USE set, so a heap-base pointer read only after the label had a live interval ending before the read. A short-circuit `if`, ternary, and implicit return then let a later temporary reuse that register and the epilogue dereferenced the temporary. The block USE set now includes all post-label uses; regressions cover the interval and the reduced program in `t/30000_jenny/30100_mir/30200_regalloc.t` and `t/50000_fuzz/50100_fuzz_regressions.t`.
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
- [x] **`elsif`/`else` Arm Drop:** An `if`/`elsif` chain with a trailing `else` now lowers that else arm; the last test's false edge used to jump straight to the join, silently dropping the arm (the runtime's `sprintf` conversion dispatch relied on one). Regression: `t/10000_katsuro/11095_conditional_chain.t`.
- [x] **F13 - Return Ownership Normalization:** Pre-pass classifies function return ownership; callers consume owned references (`+1`) without duplicate increfs.
- [x] **Instance Ownership:** Non-escaping fresh instances (`Class->new`) are reclaimed at scope exit via `Class::__destroy`.
- [x] **Field-Return Promotion:** Returning an instance field promotes the field to an owned reference (`incref`), ensuring values outlive temporary receiver parents.
- [x] **Managed Array Element Ownership:** Local `Any` arrays (`Tag 9`) track element ownership via `array_zero` and `array_release`.
- [x] **Weak Reference Semantics (`:weak`):**
  - [x] `:weak` fields and variables store pointers without taking refcount ownership.
  - [x] `builtin::weaken`, `builtin::unweaken`, and `builtin::is_weak` toggle ownership tracking on locals.
- [x] **Automated Perceus Borrow Inference (PLDI 2021):**
  - [x] Implement middle-end analysis to infer borrow annotations automatically.
  - [x] Implement RC elision to cancel redundant adjacent `incref`/`decref` instructions.
  - [x] Record terminal lexical uses as affine move annotations after eliding their RC pairs.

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
- [x] **Single Evaluation in Compound Assignments:**
  - [x] Compound assignments already evaluate a complex target key/index/receiver exactly once: `lower_assign` lowers the address once and reuses it, and `_lower_hash_store` lowers the hash base and key once before the get and the set. Pinned by a regression subtest in `t/10000_katsuro/11100_compound_assign.t` covering a side-effecting hash key (`+=`, `//=`, `||=`, `.=`), array index, and field receiver.
- [x] **Full Postfix Dereferencing (`postderef`):**
  - [x] `\$x`, `\@a`, and `\%h` create raw pointers to a variable's storage. The pointee's shape is recorded on the reference node and copied with the pointer, so postderef can interpret it without a runtime tag.
  - [x] Lexer, parser, and lowerer support `->$*` (scalar read/write), `->@*` (length in scalar context, all elements in list context), `->%*` (hash table), and the slice forms `->@[...]` and `->@{...}`; the arrow forms `$r->[i]` and `$r->{key}` use the same paths. `->@*` in list context expands a growable heap array via `array_to_list`. `\"text"` and `\(a => 1)` materialize anonymous scalar/hash storage. Pinned by `t/10000_katsuro/11320_postderef.t`.
  - [x] References pass through `ptr`/`Any` sub and method parameters with trailing `:ref_scalar(T)`, `:ref_array(T[,N])`, or `:ref_hash` annotations. The ABI still passes a bare pointer; the callee seeds its postderef metadata from the annotation, each call site validates the argument's shape, and the shape follows local copies of the parameter. Pinned by `t/10000_katsuro/11320_postderef.t`.
  - [x] `\(1,2,3)` materializes a growable `Any` array reference, and `\(sub {...})` stores the closure in a scalar cell that `->$*` recovers and `$r->()` calls. Both keep the raw-pointer ABI and the same shape metadata as references to declared variables. Pinned by `t/10000_katsuro/11320_postderef.t`.
  - [x] `map`/`grep`/`sort` over `$r->@*` now take the tag-7 list path: `_list_op_list_operand` recognizes array/hash postderef slices, so the deref is lowered in list context instead of handing the helper an element count as a list base. Pinned by `t/10000_katsuro/11320_postderef.t`.
- [x] **Perl Special Variables:**
  - [x] A registry (`Brocken::Katsuro::Special`) is the one place that decides what a reserved spelling means. A punctuation `$`-variable (`$$`, `$!`, `$@`, `$?`, `$0`, ...) lexes as a single token, and every reserved name routes through the registry: a *lexical* special lowers through the ordinary variable machinery, a *global* one reads runtime state, and an *unsupported* one is a clear compile error rather than a silent `undef`.
  - [x] `$_` (the implicit `for`/`foreach` loop variable), `$a`/`$b` (the `sort` comparison variables), and `$@`/`$EVAL_ERROR` (the last failing `try`'s payload, cleared by a later successful `try`).
  - [x] `@_` (the running sub's arguments) and the implicit `shift`/`pop`: a sub or method written *without* a parameter list (`sub f { ... }`, `method f { ... }`) is variadic, accepting any number of arguments that are boxed into one growable `Any` array bound to `@_`. `shift`/`pop` with no operand act on `@_`, and `push`/`unshift` grow it; the hidden argument array travels as a `%__args` parameter and is released at the callee's scope exit. A declared parameter list (`sub f() {}`, `sub f($x) {}`) keeps its fixed arity and does not expose `@_`, and reading `@_` outside a variadic sub is a clear compile error.
  - [x] `@ARGV`, `%ENV`, `$$`, and `$!` read real process state from the ICB on native targets and from WASI imports on Wasm. Pinned by `t/10000_katsuro/11220_special_vars.t`.
- [x] **Named Parameters in Subroutines:**
  - [x] Support colon-prefixed named parameters in signatures: `sub configure(String $host, :i64 $port = 8080)`.
  - [x] Lower call-site fat-comma pairs (`port => 9000`) into matching parameter slots.
- [x] **Multi-Value Tuple Returns:**
  - [x] `:returns(A, B, ...)` is supported on named subs and methods. The callee writes one value per hidden caller-stack result slot and returns `void`; a tuple call in list context builds a tag-7 list for existing destructuring. Pinned by `t/10000_katsuro/11330_tuple_return.t`.
- [x] **Anonymous Subs & Closures:**
  - [x] Support anonymous subroutine expressions (`sub (...) { ... }`).
  - [x] Emit bare function pointers for non-capturing subs and Immix Environment Records for capturing closures. Captures are by reference through heap cells, a call goes through `Instruction::CallIndirect`, and the Wasm backend rejects closures at lowering rather than miscompiling them.
- [x] **Closure Call as a Subscript Key Crashes:** `my $k = sub () :returns(i64) { return 1; }; %m{$k()} = 5;` compiled but faulted at runtime (access violation, host target). The root cause was `_lower_hash_key`: a dynamic (`Any`) key was reinterpreted as a `ptr` and its payload read at offset 8, which is the string pointer only when the box holds a String -- an integer or float box carries its value there, so the table dereferenced a small integer. A closure call always yields a box, so the key `1` faulted; a String box worked by luck. A dynamic key now stringifies through `str_sprintf("%s")` into a bump-allocated buffer. A named sub or method call in the same position still works, as does the bare indirect call `$k()`.
- [x] **Persistent Lexicals (`state`):**
  - [x] `state TYPE $x [= EXPR]` parses to a stamped declaration with its initializer operator and a stable per-program slot. Scalar declarations only; arrays, hashes, and list destructuring are clear compile errors.
  - [x] Each isolate lazily allocates a 16-byte guard/value cell per slot in a compiler-owned table anchored at `ICB::STATE_TABLE`. A plain `=` initializer runs once per isolate; `//=` and `||=` recheck the persistent value on every execution. Owned `Any` values keep their reference for the isolate's lifetime, closures share the persistent cell, and scope exits never release it. Pinned by parser, IR-shape, recursion, loop, cross-call, closure, and RC tests in `t/10000_katsuro/11340_state.t`.
- [x] **Optional trailing semi-colons** on final/only statements in blocks. The `;` is optional on the last statement of a block (Perl's rule): a statement whose next token is `}` or EOF may drop its terminator, while a statement in the middle of a block may not. Every simple-statement form shares one `_semicolon` helper, so a final `return`, `my`, assignment, `say`, `last`/`next`, postfix modifier, or class field may all end a block without one. A bare `return` may also now be followed directly by a postfix `if`/`unless` (`return if $x`).
- [x] **Optional parentheses on subs.** A call to a known sub may omit its parentheses: the name is followed by a comma-separated argument list that runs to the end of the statement (or the enclosing delimiter). `render2 'Alex'` is `render2('Alex')`; a comma immediately after the name makes it a zero-argument call, so `say render, render2 'Alex'` is `say(render(), render2('Alex'))`. The set of known subs is collected from the whole token stream, so a call may name a sub declared later in the file. This is syntactic, not signature-driven: `render 'Test'` on a zero-parameter sub parses and is then an ordinary arity error. A known sub name stays a bareword before `(`, `->`, `{`/`}`, and `=>`. `say`/`print` may likewise drop their parentheses and take a bare list.
- [x] **Perl-style bracketed sub calls.** A known sub followed by `[...]` is a call with one anonymous arrayref argument: `Mutex[i64]` is `Mutex([i64()])`, and `RwLock[Array[i64]]` nests the same way. Type keywords may be declared as ordinary subs (`sub i64() { ... }`), so capitalized Affix-style constructors need no type-specific parser rule. An unannotated `Any` scalar parameter gets a reference shape from its own postderef use or from call sites that all pass an anonymous list ref, so a helper body compiles whether or not that particular source happens to call it. Pinned by `t/10000_katsuro/10940_bracket_calls.t`.

---

## 5. Built-in Functions & Containers

- [x] **O(1) Open-Addressing Hash Table:** Implemented power-of-two hash tables with linear probing, tombstones, and automatic doubling.
- [x] **Insertion-Ordered Hash Iteration:** Implemented doubly-linked bucket threading (`prev`/`next` indices) for $O(N)$ insertion-ordered `keys` and `values`.
- [x] **Hash Builtins:** Implemented `keys %h`, `values %h`, `exists $h{k}`, and `delete $h{k}`.
- [x] **Hash Slices, Merge & `each`:** `@h{@keys}` slices (`32e15d4`), whole-table merge/copy on assignment (`cb4cf72`), and insertion-ordered `each %h` (`eaa9646`) are managed `core.brocken` routines.
- [x] **Hash Aggregation:** `map`/`grep`/`sort` accept a Tag 7 list -- `keys %h`, `values %h`, an array slice, or a list literal -- and lower to `Brocken::Runtime::list_map` / `list_grep` / `list_sort`, which walk the element boxes through the same boxed closure ABI as the i64-array operators. A bare list operator is allowed as a statement.
- [x] **Array Mutators:** Implemented `push @a, $v`, `pop @a`, `shift @a`, and `unshift @a, $v` for growable Tag 9 arrays, for both `i64` and managed (`Any`) element arrays (the latter takes/drops a reference per inserted/removed box).
- [x] **`splice` & Geometric Growth:** `splice @a, $offset, $length, @list` is a managed `core.brocken` routine (`9fc9ed9`), and Tag 9 arrays grow geometrically (doubling), so a run of appends is amortized O(1) (`b2940b7`).
- [x] **Array Slices:** `@a[LIST]` reads (a Tag 7 list in list context, the slice's last element in scalar context) and `@a[LIST] = @values` stores are implemented end to end. The common element kinds (`i64`, `f64`, `Any`) now lower to `Brocken::Runtime::array_slice` / `array_slice_set`; the frontend only marshals the subscript list and the value list, and any other element kind falls back to an unrolled element access.
- [x] **Array `map` / `grep`:** `map { BODY } @a` and `grep { BODY } @a` lower to `Brocken::Runtime::array_map` / `array_grep` over a growable i64 array. The block binds `$_` and is an ordinary anonymous sub, so captures work through the closure machinery. Native targets only; the Wasm backend rejects closures.
- [x] **`sort`:** `sort { BODY } @a` lowers to `Brocken::Runtime::array_sort`, a stable insertion sort over a copy of the growable i64 array. The block binds `$a`/`$b` and returns the `<=>` ordering (negative/zero/positive), and `<=>` itself is now an operator. Like `map`/`grep`, the block is an ordinary anonymous sub, so captures work; native targets only.
- [x] **Array Length in Scalar Context:** A bare `@a`/`@_` in scalar context now yields the element count (`my i64 $n = @a;`), matching Perl. A constant-sized stack array folds to a constant count; a growable/heap array loads the tag-9 count through `Brocken::Runtime::array_len`. In list context a bare array still spreads (a `for` iterable over a constant array, an argument list). A `for` over a *growable* array remains open (the iterable must fold at compile time).
- [x] **Auto-Increment & Decrement (`++` / `--`):**
  - [x] Implemented pre/post increment/decrement for numbers, string pointers, and dynamic `Any` slots.
  - [x] Implemented Perl ASCII carry rules for strings matching `/^[a-zA-Z]*[0-9]*\z/`.
- [x] **Auto-Increment & Decrement on Hash Elements:** `$h{k}++` / `++$h{k}` (and `--`) lower to `Brocken::Runtime::hash_incdec` / `hash_incdec_discard`, which read the boxed value through `hash_get`, step it (numeric, string carry, or boxed `Any`), and write it back through `hash_set`. The key is evaluated exactly once and the possibly-relocated table pointer is stored back into the `%h` slot; a missing key reads as undef, so `++` yields 1 and `--` yields -1. Array elements (`$a[i]++`, `@a[i]++`) already work. This surfaced a latent bug: `make_box_str` stamped a byte-length cache in a tag-4 box's auxiliary bits, which the runtime reads as a class id, so a second magical string increment (and any GC scan of a String box) misread it as a class instance; the cache is gone.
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
- [x] **String Builtins in `core.brocken`:** `str_cmp` moved off libc `strcmp` (`489675f`), and `substr`, `index`, `rindex`, `lc`, `uc`, `lcfirst`, and `ucfirst` are now pure Brocken helpers (`str_substr`/`str_substr_rest`, `str_index`/`str_rindex`/`str_rindex_end`, `str_lc`/`str_uc`/`str_lcfirst`/`str_ucfirst`) using `Brocken::load_u8`/`store_u8` and `ptr_add`. The front end only marshals arguments and manages ownership.
- [x] **Variadic Float Formatting:** `sprintf("%f")` now follows each architecture's variadic ABI: x86_64 sets `%al` to the vector-register count (including Microsoft's duplicate integer slots), ARM64 passes floats in the expected registers, and RISC-V duplicates float arguments through integer registers where required (`ecf3aae`).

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
- [x] **Component Pascal Role Flattening:** Compile-time role parsing, `requires` checking, and field/method flattening are implemented with no role symbol, class id, or vtable (`8929cdf`). Regression: `t/10000_katsuro/10986_role_flattening.t`.
  - [x] Parse `role Name { ... }` with method requirements (`requires`).
  - [x] Implement `adjoin RoleName;` to inline role fields and methods at compile time with zero vtable overhead.

---

## 7. Exception Handling

- [x] **SJLJ Landing Dispatcher:** `try/catch/finally` lowers to `setjmp`/`longjmp` state machines on `ICB::EXCEPTION_HANDLER_STACK`.
- [x] **Runtime SJLJ Helpers:** Handler push/pop and throw live in `core.brocken` (`rt_push_handler`/`rt_pop_handler`/`rt_throw`, `c478cf1`) rather than inline in the lowerer's CFG generation.
- [x] **F4 - Handler Stack Cleanup:** `return`, `last`, and `next` pop active exception handlers before jumping.
- [x] **F18 - Catch-Variable Scope Safety:** Catch variables are bound by bare name with unique allocas, preventing nested catch clobbering.
- [x] **String Exception Payloads in `catch`:**
  - [x] Widen `ICB::THROWN_VALUE` handling so `catch ($err)` binds managed string objects from `die`. Thrown values are carried as boxed `Any`, so `catch` binds strings as well as native values (`d3b4340`).
- [x] **Zero-Cost Native Unwinding (v0.0.2):**
  - [x] x86-64 ELF transitions from `setjmp`/`longjmp` to table-driven DWARF `.eh_frame` unwinding through the libgcc personality (`b6a6386`).
  - [x] x86-64 PE generates Windows SEH `.pdata`/`.xdata` tables with Brocken BKSH/BKTR handler data (`907a126`). Other native targets keep the SJLJ dispatcher.

---

## 8. Concurrency, Isolates & Channels

- [x] **Share-Nothing Isolates:** Independent Immix heaps with ICB pinned to hardware registers (`r14`, `x28`, `s11`).
- [x] **Cooperative Fibers:** M:N coroutines with 64 KiB stacks switched via assembly `ctx_swap` using derived FCB layouts.
- [x] **Bounded CSP Channel Implementation:** Added bounded channels with a shared CCB ring buffer and mutex/condition-variable synchronisation (`3ff50db`).
  - [x] The CCB owns a fixed-capacity ring protected by inlined mutex and condition-variable sequences on the native targets.
  - [x] `Brocken::chan_create`, `chan_send`, `chan_recv`, and `chan_close` lower to the runtime channel helpers and work through the common `Jenny::Channel` path on every backend. Source declarations use the typed `chan` handle alias, which lowers to a 64-bit pointer slot.
  - [x] Values crossing a heap boundary are deep-copied with cycle detection; zero-copy handoff is deliberately not used because the heaps are share-nothing.
  - [x] Native CCBs are always process-owned: `chan_create` fails rather than falling back to a private arena, while `chan_create_shared` marks a cross-isolate channel and refuses pointer-shaped payloads instead of retaining a sender heap. CCBs stay process-lifetime until matching mutex/condition destroy intrinsics exist.
- [x] **Isolate Heap Reclamation:** Native isolates receive private mapped arenas and `isolate_join` unmaps the whole ICB-plus-arena region after reaping the thread (`5529f96`). Pinned by `t/30000_jenny/35000_isolate/35090_isolate_heap.t`.
- [x] **Isolate Heap Seeding:** Arena, LOS, line, and limit addresses are emitted as legal two-operand `mov`/`add` pairs. The previous three-operand `add` form was silently truncated by native encoders, seeding the allocator with the ICB base so worker string allocations overwrote `SHARED_HEAP` and crashed in `mutex_lock`. The MIR shape and a printing isolate are pinned in `t/30000_jenny/35000_isolate/35090_isolate_heap.t`, and `eg/isolates.bkn` now exercises string I/O inside a worker.

---

## 9. Compilation Pipeline, Memory & Freestanding Support

- [x] **Parser AST Caching:** Cached parsed `core.brocken` AST structure via `state %core_ast_cache`.
- [x] **Path Lookup Caching:** Cached `DEFAULT_RUNTIME` resolution across compiler instances.
- [x] **Stable Rodata Labels:** String constants intern to content-derived labels (`__str_<md5>`), so the back ends' cached core-runtime blobs keep resolving to the right literals across compilations (and emitted images are deterministic).
- [x] **Cache Regression Test:** `t/40000_runtime/40160_runtime_core_cache.t` asserts a shared rodata label never names different bytes in another compile, that a literal always interns to the same label, that repeated compilation is deterministic, and that a second program in one process still prints its own literals.
- [x] **Acyclic IR by Construction:** The Lindsay IR is now a strong ownership tree with weak cross-edges: modules own functions, functions own blocks, and blocks own instructions, while parent links, branch targets, SSA uses (including phi incoming values), and calls to module-owned functions are weak. Calls to unowned extern declarations stay strong because the call is their only owner. Dropping a module reclaims its whole graph through ordinary refcounting, so `release()` and its destructor are gone; the retained-prefix marker remains only as a pass boundary for shared runtime IR (`t/30000_jenny/32000_codegen/32915_ir_release_cycles.t`, `t/40000_runtime/40170_lowered_core_snapshot.t`).
- [x] **Lowered Core Module Snapshotting:** The lowerer snapshots its symbols, classes, and retained IR after compiling `core.brocken` and restores it for each user compile, so the runtime IR is lowered once per process (`a947743`).
- [ ] **HIGH PRIORITY - Object/Linker System & Persistent Incremental Compilation Cache:** Add a real object-file and linker pipeline plus a content-addressed build cache for parsed, lowered, and emitted compilation units, keyed by source digest, platform triple, ABI marker, output options, and a digest of compiler/runtime sources. Reuse unchanged units across processes and relink only changed units. Start with the shared core runtime: today's AST/IR/machine-blob caches are process-local, so `prove` rebuilds the lowered runtime in every test process (measured at ~2.65 s per fresh process on x86-64, versus ~3 ms for every subsequent compile in that process). Then extend to user packages once cross-unit `require` and stable module interfaces exist. This is incremental compilation plus separate compilation and incremental linking, distinct from `dce`/`abi_dce` smart linking (dead-code elimination at link time).
  - [ ] Define a stable object format for emitted functions, rodata, import/export tables, relocations, unwind metadata, and debug/backtrace sections. It must round-trip on ELF, PE, and Mach-O targets and eventually replace the current "array of code blobs" linker interface.
  - [ ] Implement separate compilation: parse, lower, and emit one module to an object, cache it by content hash, and import symbols from other objects without reparsing their source.
  - [ ] Implement incremental linking: reuse unchanged sections and relocations and only rebuild the final image when the object set or a layout-affecting option changes.
  - [ ] Persist the lowered core-runtime snapshot (including machine code and rodata) keyed by runtime mtime/digest, platform/ABI, and compiler digest, so every new test process starts warm.
  - [ ] Add cache validation, versioning, stale-entry eviction, and an opt-out switch; never cache diagnostics or test results.
  - [ ] Benchmark cold/warm `prove`, single-file compilation, and full-image linking, and gate regressions in CI.
- [x] **Runtime Relocation to `core.brocken`:** Move data-structure heavy lifting into the self-hosted runtime, while lexical scoping, CFG/SSA construction, and register allocation/machine-code emission stay in the compiler (`Katsuro`/`Lindsay`/`Jenny`).
  - [x] Low-level zero-allocation stderr writing (`rt_write_stderr`, `rt_warn`, `rt_print_u64`).
  - [x] Numeric string validation and coercion (`str_is_numeric`, `str_to_i64_checked`).
  - [x] String helpers (`substr`, `index`, `rindex`, `lc`, `uc`, `lcfirst`, `ucfirst`); `str_cmp` is already off libc `strcmp` (`489675f`).
  - [x] **Advanced Container Helpers:** Relocate complex array slicing, mapping/filtering, and hash aggregation logic from frontend lowerers into pure Brocken runtime routines.
    - [x] Mapping/filtering (`array_map`/`array_grep`, `46b4d55`), hash merge/slices/`each` (`cb4cf72`, `32e15d4`, `eaa9646`), and `array_splice` (`9fc9ed9`).
    - [x] Array slicing (`@a[1..3]`) via `Brocken::Runtime::array_slice` / `array_slice_set`, and `map`/`grep`/`sort` over a Tag 7 list (`keys %h`/`values %h`/slices) via `Brocken::Runtime::list_map` / `list_grep` / `list_sort`.
  - [x] **Exception Handling Frames:** Encapsulate SJLJ handler registration/unwinding helpers into `core.brocken` (`c478cf1`).
  - [x] **Class Scan Hooks:** Scan class instances through a shared offset table in `core.brocken` instead of per-class `__scan`/`__restore` (`a2024db`).
- [x] **Output Customization API:** `Brocken->new(output => { strip_runtime_lines => ..., dce => ..., abi_dce => ... })` groups image-shaping options, with runtime source locations omitted from `.brk_line` by default and runtime function names retained in `.brk_sym`; `bkn build/run/check` mirrors them as `--strip-runtime-lines` / `--no-strip-runtime-lines`, `--dce` / `--no-dce`, and `--abi-dce` / `--runtime-library`. The first low-risk shrink was runtime line stripping; conservative opt-in blob-level DCE now drops unreferenced runtime helpers while retaining user functions, synthesized trampolines, exports, GC dispatch, backtrace anchors and native EH handlers. A shared-runtime ABI imports a fixed allowlist of state-explicit helpers from an ELF/PE library built with `bkn build-runtime`; since the project is unpublished, that full set is the single published `v1` ABI. Heap/ICB, EH, GC and image-local helpers remain client-owned. A versioned marker symbol is exported by the library and imported by every client so a stale runtime fails at load time.
  - [ ] **Shared-runtime ABI boundary:** v1 batches the remaining state-explicit, fixed-layout helpers (`shift_i128_words`, `str_index`/`str_rindex`/`str_rindex_end`, the i64 array accessors, and the read-only hash accessors) into one marker. Helpers that allocate or reclaim through a heap/ICB, touch GC/EH state, resolve image-relative rodata/class/backtrace tables, or call user closures stay client-owned. The current `thread_*` and `atomic_*` primitives are client-owned too and do not change v1; revisit only for a genuinely new shared-heap ABI, which must be a new versioned ABI, not incremental churn.
- [ ] **Staged Freestanding (No-libc) Builds:** Some pure-Brocken string/number helpers already exist, but there is no `libc` configuration flag and emitted native images still depend on dynamic imports, pthreads, and (for x86-64 ELF EH) libgcc.
  - [ ] Add `libc => 0|1` configuration flag to `Brocken->new()`.
  - [ ] Implement freestanding I/O: raw `write(2)` syscall for `say`/`print`, inline string comparison, and inline `itoa`/`ftoa`.
  - [ ] Lower `exit` to raw platform syscall instead of libc dynamic import.
  - [ ] Implement Linux/BSD `clone`-based isolates without `libpthread`.

---

## 10. Tooling & Test Infrastructure

- [x] **5-Digit Test Band Renumbering:** Standardized test directory bands (`00000_basic`, `10000_katsuro`, `20000_lindsay`, `30000_jenny`, `40000_runtime`, `50000_fuzz`).
- [x] **Fuzz Replay Mechanism:** Reversible compact hex `case_id` encoding implemented in `Brocken::Fuzz`.
- [ ] **Fuzzer Corpus Expansion (F0–F9):**
  - [x] F0: Cover `bool`/`i1`, `i128`/`u128`, `f64`, string literals, and dedicated boxed `Int`/`String` values. Fix statement selection so `say`, array reads, and class field access are reachable in ordinary programs, and accumulate 16-byte random values in `Math::BigInt`.
  - [x] F3: Add array and class property mutation fuzzing.
  - [x] F4/F5: Automated delta-debugging minimizer (`Brocken::Fuzz::minimize` / `minimize_case_id`, `bin/fuzz_runner.pl --minimize`). Failure signatures pin status, observed result fields, and observable statements; reduction passes delete chunks and simplify assignments/literals. Documented in `docs/fuzzing.md`.
  - [x] Fuzz runner `--count` now runs the full batch and reports a pass/fail summary; only `--time-limit` uses bail-on-first-failure.
  - [x] Added a replay-safe `wide` profile (`--profile wide`) that generates full-width typed `i128`/`u128` locals and untyped tag-6 boxes with exact `Math::BigInt` decimal oracles. It leaves the general profile's random stream unchanged.
- [x] **Fuzzer-Discovered Spec/Compiler Gaps:** Reproducers found by the seeded 100-case survey; decide whether the language or the oracle is wrong for each.
  - [x] `my u8 $a = 71; my i16 $b = -$a; say($b);` now prints `-71`: unary neg converts the operand to the destination width first, keeps tag-6 unsigned/signed type, and Wasm writes both 128-bit words.
  - [x] Mixed 128-bit ordering (`u128 5 < i128 -82`) is true because both operands take the left operand's signedness; the compiler and fuzzer oracle agree, and `docs/spec.md` now documents the left-operand-driven promotion rule (A4.6).
  - [x] `my f64 $f = 4276294188515211903.0; my i64 $x = $f; exit $x;` now follows the hardware `fptosi` out-of-range result: the oracle models `cvttsd2si`'s i64 indefinite value instead of wrapping modulo 2^64.
  - [x] `my bool $b = false; say($b . "hello");` prints `hello` instead of `0hello` (false booleans and `i1` values stringify as the empty string); the fuzz oracle now mirrors that while promoted bools keep their full numeric text.
  - [x] The fuzz oracle now mirrors `_scan_promotions`: a declared `bool` is promoted only by an RHS with a statically known non-boolean type. Array/field/call reads stay native and truncate to the low bit; arithmetic, comparisons, ternary, and negated operands promote. Failure signatures pin expected as well as observed values and `exit`/`return` expressions so the minimizer cannot hide a mismatch.
  - [x] Ternary result slots now widen to the widest arm (at least i64) instead of converting one arm to the other's type, so `95 > 1 ? $i8_37 : $bool_true` yields 37 and a u64 arm survives an f64 assignment. Same-width float arms keep their width, avoiding an unsupported f32-to-f64 conversion. Native false `bool`/`i1` values stringify as the empty string, matching Perl and the fuzz oracle.
  - [x] Float-to-int assignments convert through full i64 first in all backends, including zext-to-128 paths, and the oracle uses hardware `fptosi` truncation toward zero, clamping, and out-of-range behavior. Unsigned int-to-float sources are zero-extended, with a `2**64` correction for u64 sources; negative wide-to-float pairs no longer cancel to `0.0`.
  - [x] The fuzz oracle keeps boxed arithmetic in f64 except beside a native 128-bit operand, where `_emit_binop_ir` unboxes the box to the wide integer. Without that exception the oracle numified a huge i128, hit fptosi's i64 indefinite value, and predicted a zero low word that the compiler never produced (case `02293501010000001405`).
- [x] **128-bit Runtime Stringification & Wide Boxes:** Full-width `u128_to_str`/`i128_to_str` cover min/max, shifts, multiplication, and ordering. Tag-6 boxes are 32 bytes (low word at `+8`, high word at `+16`, size key at `+24`, signedness in header bit 32), recycle through `free_big`, and are read by `i128_box_to_str`. A freed tag-6 box zeroes `+16` so array/hash recyclers skip it without a branch in their hot loops. Untyped `Any` locals assigned an out-of-`i64` literal now promote to tag 6 instead of keeping only the low word.
  - [x] Fixed x86-64 `sext` for 64-bit sources, `_split_i128` materialization of wide immediate halves, and large negative literal folding before `sext`.
  - [x] Fixed the `bump_alloc` free-list scan that boxed boolean subexpressions when `&&` received raw `ptr_cmp_*` results; the recursive `bump_alloc` call it emitted caused a stack overflow on `say 1`.
  - [x] Fixed the eager wide stringify helper dereferencing null `Any` boxes, and the Wasm `i128` parameter/local valtype mismatch in the new decimal helpers.
  - [x] Added surface-level regressions for typed/untyped wide values, concatenation, multiplication, shifts, high/low words, and comparisons in `t/50000_fuzz/50100_fuzz_regressions.t`.
- [x] **Remaining 128-bit Audit Gaps:** The stringification/boxing work above is complete, and the read-only audit's other 128-bit paths now have dedicated fixes and tests:
  - [x] Dynamic-to-`i128`/`u128` unbox now reads both words with `unbox_i128_hi` and rebuilds the wide value with `BuildI128`, preserving the destination signedness for non-wide boxes.
  - [x] Wasm wide `neg` and variable shifts are correct; all native backends use one runtime `shift_i128_words` helper with both words, a signed `i64` count, and caller-owned result slots. Narrow shifts use a guard/select so backend count masking cannot change the documented out-of-range behavior.
  - [x] Mixed `i128`/`u128` div/rem now documents and follows one rule: the wider operand decides signedness and the left operand wins a tie, with the narrower operand extended before the operation. Surface-level `/` and `%` regressions cover both orderings, and `docs/spec.md` records the rule. Shifts no longer bypass width unification.
  - [x] 128-to-float conversions now use both wide words for native SSA values and tag-6 boxes (with a `2**64` unsigned correction per word). Negative signed pairs use the cancellation-free `(hi + 1) * 2**64 + (lo - 2**64)` form, so `u64 19` negated to `i128 -19` converts to `-19.0` instead of `0.0`. Narrow float-to-int conversions go through full i64 first, and unsigned int-to-float sources use the same correction for u64. Float-to-128 conversions now split the float at the `2**64` boundary and rebuild both words with `BuildI128`; out-of-range values saturate and NaN becomes zero. The fuzz oracle mirrors the exact IEEE truncation and saturation.
  - [x] Tag-6 `inc_dyn`/`dec_dyn` and `chan_deep_copy` now preserve the 32-byte box; unary neg keeps the unsigned bit and stores both wide words.
  - [x] Wide fiber/yield payloads now survive the public `fiber_create`/`fiber_call`/`fiber_yield`/`fiber_await` API, including `i128::MIN` and `u128::MAX`, via tag-6 boxes and typed unboxing.
  - [x] `README.md` now reflects native/tag-6 128-bit support, full-width float conversion, mixed div/rem signedness, and wide fiber payloads.
- [x] **Fuzz Minimizer Output Handling:** `expected_stdout`/`expected_stderr` keys with undefined values are treated as empty expectations; minimisation of a stdout mismatch keeps a non-empty source with its observable `say`.
- [x] **Unified `bkn` CLI Tool:** `bin/bkn` dispatches `build`, `run`, `check`, `test`, `clean`, `init|new`, `fmt`, `lint`, `doc`, `lsp`, and `repl` from a portable shebang.
  - [x] Package `bkn` with a shebang/install rule and pin its command surface with tests.
- [x] **Parser-Backed Formatter (`bkn fmt`):** `Brocken::Katsuro::Formatter` parses the source as a gate, then reprints the lexical stream with canonical 4-space indentation, K&R braces, and normalized spacing. Strings, comments, POD, and data regions are copied verbatim, so no token spelling changes.
  - [x] Implement canonical pretty-printer with `--check`, `--diff`, and idempotence tests.
- [x] **Language Server Protocol (`bkn lsp`):** An explicit `lsp` command starts a stdio JSON-RPC daemon built on the pure `Brocken::Tooling` API.
  - [x] Provide hover information and compiler diagnostics; completions remain unimplemented.

---

## 11. Out-of-Spec: Perl v5.4x Source Compatibility

These tasks are deliberate compatibility extensions for compiling historical Perl source. They are not part of the `v0.1.0` spec contract, and each one must keep existing Brocken programs unchanged.

- [x] **Compatibility Pragmas:** `use VERSION`, `use strict`, `use warnings`, `no strict`, and `no warnings` are accepted and recorded as no-op feature flags, so v5.4x headers no longer fail at the `use` statement. Unsupported `use`/`no` forms still produce an explicit diagnostic.
- [x] **Prefix `unless` / `until` Blocks:** `unless (COND) { BODY }` and `until (COND) { BODY }` parse through the existing `if`/`while` node constructors with the condition wrapped in an explicit `!` expression, preserving `elsif`/`else` clauses on `unless`.
- [x] **Postfix Modifiers on Declarations:** `my`/`state`/list/array/hash declarations now route through `_end_statement()`. The modifier is stored on the declaration AST so the name stays bound in the enclosing scope, and the lowerer allocates/zeroes storage unconditionally while branching around only the initializer.
- [x] **Complete Special-Variable Registry:** Every punctuation special the lexer emits now resolves in `Brocken::Katsuro::Special`: common Perl names have descriptive entries, multi-digit captures and unlisted caret/punctuation spellings get generic reserved entries, and the parser reports "reserved but not implemented" instead of "unknown".
- [x] **Historical Numeric Literals:** The lexer now recognizes `0b...`, `0x...`, leading-zero octal and underscore separators ahead of the decimal rule, converts each to its value, and rejects invalid octal digits with a targeted diagnostic.
- [x] **Quote-Like Operators:** Recognize `q`, `qq`, and `qw` before the identifier rule; map `q`/`qq` to `STRING` and `qw` to a list of string constants.
- [x] **`__END__` / `__DATA__` / POD Skipping:** Stop tokenizing at a line-start data marker and skip line-start POD blocks through `=cut`.
- [x] **`our` Package Globals:** Parse `our` declarations and lower them to an explicit package slot instead of rejecting the keyword.
- [x] **`local` Dynamic Scope:** Parse `local $global [= EXPR]`, save and replace the declared `our` cell for the current dynamic extent, and restore it in reverse order on normal block exit, loop exit/back edge, `return`, `last`/`next`, and same-frame `try`/`catch`/`finally` exit. Arrays, special variables, lexical targets, postfix modifiers, and compound initializers are explicit compile errors. Pinned by `t/10000_katsuro/11358_local_scoping.t`.
- [x] **Exception-Safe `local` Restore:** Saves are tracked with per-declaration active flags and a hidden cleanup landing. Native x86-64 registers a cleanup-only unwind region that restores live saves in LIFO order and resumes the exception; user `try` scopes push a dispatch marker so a bare throw with no active handler still falls through instead of entering that cleanup. SJLJ targets push a cleanup-kind handler that `rt_throw` skips when no catch-capable handler exists, then restores and rethrows through the remaining handler chain. Same-frame exits clear the flags so cleanup blocks cannot double-restore. Pinned by cross-frame `throw`/`die`, nested-callee, boxed-global, and unexecuted-save cases in `t/10000_katsuro/11358_local_scoping.t`.
- [x] **`const` Compile-Time Constants:** Parse `const TYPE $NAME = EXPR;` and reject non-constant initializers before lowering.
- [x] **String Interpolation:** Stamp quote style on `STRING` tokens and expand simple `$name`/`${name}` in double-quoted strings through existing concatenation lowering.
- [ ] **Regular Expressions:** Grow Perl-compatible matching from literal patterns outward; every slice must keep unsupported syntax a compile error rather than silently changing its meaning.
  - [x] **Literal Match Operators:** `m//` (with balanced or repeated delimiters) is a compile-time literal pattern used by `=~` and `!~`. The left operand is stringified through the existing string path; plain literal patterns are searched with runtime `str_index`. Escaped metacharacters mean their literal byte. Interpolation and `qr//` remain explicit diagnostics; `s///` is covered by its own item. Pinned by `t/10000_katsuro/11364_literal_regex.t`.
  - [x] **String Anchors:** A leading `^` and/or trailing `$` in `m//` is structural: `^P` searches from offset zero with `str_index`, `P$` checks a rightmost match with `str_rindex_end` against `str_len`, and `^P$` uses `str_cmp` for whole-string equality. Escaped anchors stay literal bytes; interior or repeated anchors are explicit diagnostics. Anchored patterns keep the string-helper fast path. Pinned by `t/10000_katsuro/11364_literal_regex.t`.
  - [x] **Quantifiers and Character Classes:** `*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}`, `.`, `[...]` ranges and negation, and the ASCII shorthands `\d`, `\D`, `\w`, `\W`, `\s`, `\S` are compiled into a printable byte program interpreted by one new runtime helper. Matching is greedy with backtracking; dot excludes newline and NUL. Edge anchors are carried into the helper for these patterns. The main function-count fixture moves from `307` to `308`; the regex no-user-sub count moves from `306` to `307`. Pinned by `t/10000_katsuro/11364_literal_regex.t`.
  - [x] **Alternation and Grouping:** `|` and non-capturing `(?:...)` groups compile into explicit `S` split records with success (`E`) and failure (`F`) terminators, so greedy backtracking works through alternatives and repeated groups without a second runtime helper or a runtime backtrack stack. Quantifying a zero-width group is an explicit diagnostic. Group modifiers such as `(?=...)` remain diagnostics. Pinned by `t/10000_katsuro/11364_literal_regex.t`.
  - [x] **Pattern Modifiers:** `m//` accepts `i`, `m`, `s`, and `x` in any order; letters are deduplicated and carried canonically as `imsx`. `/x` strips unescaped whitespace and `#` comments outside character classes at compile time, while escaped whitespace becomes a literal byte. `/i`, `/m`, and `/s` travel to the one `regex_match` helper as a constant bitmask: ASCII case folding applies to literals and class bitmaps, multiline anchors match after/before embedded newlines, and dot matches newline. Edge anchors remain the only anchors in this subset. Unsupported modifiers keep an explicit diagnostic and no second runtime helper is added. Pinned by `t/10000_katsuro/11364_literal_regex.t`.
  - [x] **Match Variables and Captures:** `(...)` groups compile to `G` open/close records and `$1`..`$9`, `$&`, ``$` ``, `$'`, and `$+` read a hidden per-isolate match record through one new `match_var` helper. Working offsets are restored on backtracking while committed offsets are only written after an overall success, so a failed match leaves the previous variables intact. Quantified groups emit `C` clear records with a nine-bit capture mask so each iteration forgets captures skipped by that iteration, while a failed extra iteration restores the previous values. Match variables read as empty strings before the first match; `$+` names the highest-numbered group that participated. At most nine captures are accepted and group modifiers remain explicit diagnostics. The main function-count fixture moves from `308` to `309`. Pinned by `t/10000_katsuro/11364_literal_regex.t` and `t/10000_katsuro/11220_special_vars.t`.
  - [x] **Literal Substitution:** `s/PATTERN/REPLACEMENT/` accepts a compile-time literal pattern and a literal replacement on a scalar `String` or untyped target. It is non-global, bound with `=~`, and rejects `!~`, arrays/hashes/fields, interpolation, NUL bytes, `/g`, `/e`, and numeric typed targets with named diagnostics; escaped `$` and `@` stand for those literal bytes. The pattern reuses the `regex_match` byte program and hidden match record, so captures and `$&`, ``$` ``, `$'`, and `$+` describe the original subject; the target is rewritten only after a successful match. Program, replacement, anchors, entry, and modifier bits share one rodata payload so the new `regex_substitute` helper stays at four pointer arguments. The main function-count fixture moves from `309` to `310`. Pinned by `t/10000_katsuro/11364_literal_regex.t`, `t/10000_katsuro/10400_lowerer.t`, and `t/10000_katsuro/11220_special_vars.t`.
  - [x] **Compiled Patterns:** `qr/PATTERN/[imsx]` compiles the same literal byte program as `m//` into an immutable rodata descriptor with a magic prefix, entry, edge anchors, and modifier bits. It may be used directly on the right of `=~`/`!~` or stored in a native `ptr` scalar and reused. `regex_match_compiled` unpacks the descriptor and delegates to the one `regex_match` engine, so captures and match variables work at every use; a plain scalar RHS and an untyped `Any` descriptor remain explicit compile errors in this slice. The lowerer snapshot fixture moves from `310` to `311`, and the regex fixture gains the matcher while staying at `310`. Pinned by `t/10000_katsuro/11364_literal_regex.t` and `t/10000_katsuro/10400_lowerer.t`.
  - [x] **Compiled Substitution:** `s/$RE/REPLACEMENT/` accepts a simple stored `$name` on the pattern side when the variable holds a native `ptr` descriptor from `qr//`. The lexer keeps that name separate from a literal byte program, the AST carries a scalar `Var` in place of `Expr::Regex`, and `regex_substitute_compiled` reuses `regex_match_compiled` plus the literal splice rules. Capture and match variables describe the original subject, a failure leaves the target and prior match untouched, and the replacement stays a NUL-terminated rodata literal. Modifiers on a variable pattern, string-pattern interpolation, descriptors held in untyped `Any` scalars, and non-`ptr` pattern variables remained explicit compile errors in that slice; `/g` and `/e` stay deferred. The lowerer snapshot fixture moves from `311` to `312`, and the regex fixture counts move from `310` to `311`. Pinned by `t/10000_katsuro/11364_literal_regex.t` and `t/10000_katsuro/10400_lowerer.t`.
  - [x] **Any-Held Descriptors:** A `qr//` descriptor boxed in an untyped `Any` scalar is now accepted on the right of `=~` / `!~` and on the pattern side of `s///`, including copies and later assignments that preserve its provenance. The lowerer tracks descriptor-capable slots by identity, recovers the descriptor address with the existing `unbox_ptr` helper, and rejects an ordinary string or unknown dynamic value at compile time; `regex_match_compiled` keeps validating the descriptor magic as a runtime backstop. Native `ptr` scalars keep the direct path, and no new runtime helper or function-count change is needed. String-pattern interpolation still needs a runtime regex compiler and stays an explicit diagnostic. Pinned by `t/10000_katsuro/11364_literal_regex.t`.
  - [ ] **Eval-Backed Regex Code:** Perl's `(?{...})` assertions and `(??{...})` dynamic subpatterns are deferred, not permanently rejected. They need Brocken's string-eval, block/closure-eval, and regex-eval pipeline together with `re 'eval'` semantics, plus capture and backtracking interaction at runtime. The current lexer diagnostics stay until that shared pipeline exists. This is part of the long-term goal of passing Perl's own test suite.
  - **Compatibility tracker (Brocken vs Perl 5.40+):** legend: ✅ supported, ◐ partial/subset, ❌ unsupported or explicit diagnostic. Perl 5.40/5.42 deltas are mostly regex fixes and API changes, so this tracks the full modern Perl regex language rather than only version-new syntax.

    | Area | Brocken | Perl 5.40+ | Gap / next slice |
    |---|---|---|---|
    | Match operators | ✅ `m//` and `qr//` with `=~` / `!~` | ✅ `m//`, `qr//`, `m?pat?` | `m?pat?` later |
    | Substitution | ◐ non-global `s///` with literal or stored `ptr`/`Any` `qr//` patterns, `=~` only | ✅ `s///` with `/g`, `/e`, `/r` | String-pattern interpolation, then replacement interpolation and `/g` / `/c` / `pos` |
    | Pattern source | ◐ compile-time literal bytes; reusable `qr//` descriptors in `ptr` or `Any` scalars for `=~` and `s///` | ✅ literals, interpolated strings, `Regexp` objects | String-pattern interpolation still needs a runtime regex compiler |
    | Delimiters | ✅ paired/repeated; escaped delimiters | ✅ full quote-like rules | Mostly aligned for literal spelling |
    | Plain literal search | ✅ `str_index` plus edge-anchor helpers | ✅ optimized engine with literal fast paths | Fine for the current subset |
    | Anchors | ◐ leading `^`, trailing `$` only | ✅ `\A`, `\z`, `\Z`, `\G`, `\b`, `\B`, interior anchors | Add absolute and boundary anchors after `qr//` |
    | Dot | ◐ excludes newline and NUL; `/s` adds newline | ✅ excludes newline; NUL is ordinary | Divergence to keep differential-testing |
    | Classes | ✅ ranges, negation, ASCII `\d \D \w \W \s \S` | ✅ POSIX classes, `\p{...}`, `\P{...}`, `\X` | Unicode/property slice |
    | Quantifiers | ✅ greedy `* + ? {n} {n,} {n,m}` | ✅ greedy, lazy, possessive, atomic | Add lazy/possessive separately |
    | Alternation/grouping | ✅ `\|`, `(?:...)`, byte-program backtracking | ✅ named groups, lookaround, branch reset `(?\|...)`, conditionals, recursion | Lookaround and named captures next |
    | Captures | ✅ `(...)` up to 9; `$1`..`$9`, `$+` | ✅ large limits, `%+`/`%-`, `@-`/`@+` | Raise limit; add named captures |
    | Match variables | ✅ `$&`, ``$` ``, `$'`, `$+`; failed match preserves prior values | ✅ plus `${^MATCH}`, `${^PREMATCH}`, `${^POSTMATCH}`, `${^CAPTURE}` | Mostly aligned |
    | Backreferences | ❌ none | ✅ `\1`, `\g{1}`, `\g{-1}`, `\k<name>` | Needs capture-value access in the matcher |
    | Modifiers | ✅ `i m s x`; `/x` strips pattern only | ✅ `g c e r o p n xx a u d l`, inline `(?flags)` | `g/c` need cursor state; charset modes need a model |
    | Case folding | ◐ ASCII only | ✅ Unicode-aware folding, locale/ASCII modes | Follows the Unicode slice |
    | Replacement | ✅ literal bytes; `\$`, `\@` unescape | ✅ interpolation, `$1`, `$&`, `/e`, `/ee`, `/r` | Add interpolation, then `/e` |
    | Target lvalue | ◐ scalar `String` or untyped scalar only | ✅ any scalar lvalue, array/hash elements, derefs | Other lvalues stay named diagnostics |
    | Global state | ❌ no `pos()`, `/g`, `/c`, `\G` | ✅ per-scalar global-match cursor | Needs a cursor side table |
    | Embedded code | ◐ deferred; explicit diagnostics today | ✅ `(?{...})`, `(??{...})` with `re 'eval'` | Needs string/block/regex eval; then wire code assertions and dynamic subpatterns into the matcher |
    | Runtime representation | ✅ printable byte program, hidden match record, small shared helper set | ✅ optimized full engine, many internal ops | Keep the portable byte-program engine |
    | Verification | ✅ 616-case `m//` differential and native `s///` matrix | ✅ core Perl regex corpus | Keep differential-first for every slice |

  - **Next slices:** add string-pattern interpolation and replacement interpolation; add string `eval`, block/closure eval, regex eval, and module loading; then grow regex breadth with `\b` / `\A` / `\z`, lazy and possessive quantifiers, backreferences, named captures, Unicode properties, and—once eval is real—embedded `(?{...})` / `(??{...})` code. The end goal is compatibility with Perl's own test suite, not a permanently reduced regex subset.
- [ ] **Brocken I/O (Internal Filehandle Layer):** Build a small fd-backed I/O abstraction instead of importing PerlIO wholesale. It owns handle selection, buffering discipline, and backend dispatch (libc today, raw platform syscalls and WASI later); value formatting stays in the lowerer. PerlIO-style user layers are not exposed by the first slices.
  - [x] **Standard Output/Error Handles:** `say`/`print` accept `STDOUT` and `STDERR` bareword handles. `STDOUT` keeps the existing `puts` path; `STDERR` writes through the handle descriptor's fd with a trailing newline, preserving Brocken's current `print` semantics. `STDIN` as an output handle is a compile error. Pinned by `t/10000_katsuro/11359_filehandle_io.t`.
  - [x] **Opaque Handle Values (Internal):** Standard handles lower to lazily allocated 32-byte leaf objects holding fd, mode flags, and a latched error word. The singletons live in per-isolate state-table slots appended after user state slots, so repeated uses share one object without changing parser-stamped slot numbers. The source surface stays bareword-only in this slice; no new type, keyword, or runtime helper is added, so the function count remains `307`. Pinned by the IR-shape and stream cases in `t/10000_katsuro/11359_filehandle_io.t`.
  - [ ] **Expose Handle Values:** Native `ptr` locals can hold descriptors returned by `open`; a dedicated source-level `Handle` type and parameters are still deferred.
  - [x] **Filehandle Output Builtins:** `open`, `close`, `print $fh`, and `say $fh` share the fd-backed descriptor path with the standard streams. The mode is a compile-time literal; failures latch into the descriptor's error word. Pinned by `t/10000_katsuro/11362_filehandle_builtins.t`.
  - [x] **Filehandle Input Builtins:** `<$fh>`, `readline`, and `eof` share the fd-backed descriptor path with output. Read-capable handles own a fixed 4 KiB raw read-ahead record outside the managed heap; its pointer is packed above the descriptor's error byte, so descriptors stay 32 bytes and no runtime helper (or function-count bump) is needed. A line is returned as a String box or the null box at EOF; `eof` reports false until the buffer drains and a refill returns no data. `<STDIN>`/`<>` and the named builtins default to STDIN, and a user sub with the same name wins for named calls. Pinned by `t/10000_katsuro/11363_filehandle_input.t`.
  - [ ] **Configurable Buffering and Text Mode:** Selectable buffer sizes, flush at exit/`die`, `binmode`, `:raw`/`:crlf`, and `seek`/`tell`. The fixed read-ahead record above is internal and not configurable yet.
  - [ ] **Backend Adapters:** Switch from libc to platform syscalls for the no-libc track and to WASI `fd_read`/`fd_write` for Wasm without changing lowering.
  - [ ] **In-Memory and Encoding Layers:** Scalar handles and `:encoding(UTF-8)` only after the fd layer is stable.
  - [ ] **Perl Semantics Reconciliation:** Decide whether Brocken's newline-adding `print` should become Perl's newline-free `print`, with a deliberate migration and test update.
  - [ ] **Runtime Helper Accounting:** Each new Brocken I/O runtime helper must update the function-count expectation in `t/10000_katsuro/10400_lowerer.t` in the same commit.

---

## 12. Opt-In Pod6 Documentation & Metadata

Pod stays a Perl-compatible comment by default. Everything below is gated behind an explicit source, API, or CLI opt-in so ordinary v5.4x source and existing Brocken programs are unchanged. Unknown directives remain opaque text; no POD config may execute code, read files, or affect lowering unless its meta gate is enabled.

- [x] **Pod6 Opt-In Surfaces:** Accept `use brocken::pod6;`, `use feature 'pod6';`, `Brocken->new(pod6 => 1)`, and `bkn build/run/check --pod6` as equivalent gates. `bkn doc` enables Pod6 implicitly. The default lexer keeps skipping line-start `=...` through `=cut` and stopping at `__END__`/`__DATA__`.
- [x] **Structured Pod6 Lexer Path:** Add a second lexer mode that emits `POD`/`DATA` tokens carrying directive name, raw body, config text, and source span. Recognize `=begin`/`=end`, `=for`, `=headN`, `=item`, `=comment`, `=table`, `=data`, and `=meta`; unrecognized directives remain opaque blocks rather than errors.
- [x] **Pod Document AST:** Add `Brocken::Katsuro::Pod::{Document,Block,Config}` with blocks, config maps, source spans, and read-only queries (`blocks`, `for_symbol`, `data`, `render_markdown`). Keep it parallel to the executable AST so lowering never sees documentation unless a future builtin asks for it.
- [x] **Pod6 Config Parser:** Parse Raku-style `:key<value>`, `:key('value')`, `:key`, and `:!key` spelling into an inert ordered config map. Support `:kind<Method>`, `:numbered`, `:lang<brocken>`, `:name<defaults>`, and `:caption<...>` without evaluating expressions.
- [x] **Declarator Attachment (`.WHY`/`.WHEREFORE`):** Attach the nearest pending `=for method`, `=for sub`, `=for class`, or `=for field` block to the following declaration node. Expose `why` on declarations and `Program->pod_for('Class::method')` for tooling; default programs have no attached docs.
- [x] **Data Blocks:** Fold opaque `=begin data :name<...>` bodies into `Expr::Const(String)` values through the existing content-derived rodata labels, and expose read-only `pod_data('name')` access. Bodies stay inert text: no expression evaluation, executable code, or filesystem reads.
- [x] **Meta Blocks:** Parse `=begin meta` blocks as inert document annotations. Under a separate `use brocken::pod6 :meta;` gate, whitelist target/ABI annotations, link/import hints, doc categories, code-language tags, and renderer hints, and expose them through read-only `Document->meta`/`meta_values` queries. No `=include`, arbitrary paths, or arbitrary config expressions.
- [x] **Static Runtime Tables:** When a program actually reads `$=pod` or calls `pod_blocks()`, `pod_for()`, dynamic `pod_data()`/`WHY()`, `pod_block_field()`, or `pod_block_text()`, intern one canonical read-only blob in the existing rodata map. `Brocken::Katsuro::PodTable` serializes source-ordered block records, config entries, child ranges, and an inline string pool with blob-relative offsets; portable helpers in `core.brocken` read them with unaligned little-endian loads. There are no typed globals, mutable containers over rodata, data-to-data relocations, or per-label alignment. Emission is lazy, so unused Pod still adds nothing to the image.
- [x] **Compile-Time Folding:** Fold known-symbol `WHY(&greet)` and known-name `pod_data('defaults')` into ordinary string constants; no runtime tables or IR extensions are emitted when the builtins are unused.
- [x] **Renderers:** Render one document tree to Markdown/HTML/text with `bkn doc --format`.
- [x] **Pod Formatting Guard:** Preserve POD and data regions as opaque blocks in `bkn fmt`.
- [x] **Tooling Consumers:** Feed LSP hover from attached `.WHY` blocks and let diagnostics include attached summaries. Tracked in section 13.
- [x] **CLI Packaging:** Add `--pod6` to `bkn build/run/check`, install/package `bkn` with a shebang, and pin its command surface with tests.
- [x] **Regression Guardrails:** Keep `t/10000_katsuro/11354_data_pod.t` unchanged, add parser/lexer/document tests under `t/10000_katsuro/11360_*`, and verify no runtime behavior or emitted image changes for sources that do not opt in.
- [x] **Runtime Table Tests:** `t/10000_katsuro/11361_pod6_runtime_table.t` pins canonical source-ordered bytes, hash-seed determinism, lazy emission, gated `$=pod`, the unchanged plain-`$=` and empty-`WHY()` diagnostics, and native/Wasm lookups through `pod_blocks()`, `pod_data()`, `WHY()`, `pod_for()`, `pod_block_field()`, and `pod_block_text()`.

### Suggested implementation phases

1. [x] **Structured lexer + document API:** opt-in tokens and `->pod`; no codegen.
2. [x] **Declarator attachment:** `.WHY`/`.WHEREFORE` on AST nodes and tooling consumers.
3. [x] **Static runtime tables:** `$=pod`, `pod_blocks`, dynamic `pod_for`/`pod_data`/`WHY`, and raw block accessors; compile-time literal `WHY`/`pod_data` reads still need no runtime table.
4. [x] **Data blocks:** opaque literal text folded to rodata and read through `pod_data`.
5. [x] **Meta directives:** explicitly whitelisted build metadata.
6. [x] **Renderers:** Markdown/HTML/text from one document tree.
7. [x] **Compile-time reflection:** known-symbol `WHY(&name)` folds into existing constants.

### Compatibility guardrails

1. No POD meaning without opt-in.
2. Unknown directives stay text, not errors.
3. `=cut` still ends a Perl-compatible POD block.
4. `__END__`/`__DATA__` still stop code tokenization.
5. No new executable keywords are introduced by Pod6 itself.
6. POD config cannot execute code or read files.
7. Meta directives only affect compilation under an explicit `:meta` gate.
8. All emitted POD data reuses deterministic rodata labels.
9. Existing tests, especially `11354_data_pod.t`, remain unchanged.

---

## 13. Pod6 Tooling Consumers

Track the read-only tooling layer that consumes attached Pod6 documentation. This work must not change compilation, emitted images, or the default POD comment behavior.

- [x] **Pure Tooling API:** Add `Brocken::Tooling` with source-level `hover` and `diagnostics` functions that return protocol-free data structures. Tooling enables Pod6 parsing by default, honours an explicit `pod6 => 0` opt-out, and never enables the `:meta` gate unless asked.
  - [x] `hover($source, $filename, $line, $character, %opts)` resolves an LSP-style zero-based position to the nearest attached `.WHY` block and returns Markdown contents plus the symbol span and block metadata.
  - [x] `diagnostics($source, $filename, %opts)` catches the first compiler diagnostic, preserves its original message, extracts the source range, and attaches a Pod summary when an attached block is available.
- [x] **Hover Coverage:** Resolve plain and `&`-prefixed names, qualified `Class::method` names, class-qualified method declarations, missing symbols, and sources without a Pod document.
- [x] **Diagnostic Summaries:** Cover Pod read errors and ordinary compile errors, attach summaries without changing compiler croak text, and leave `bkn check` output untouched.
- [x] **LSP Protocol Layer:** Add `Brocken::LSP` using core `JSON::PP` and stdio `Content-Length` framing after the pure API is pinned by tests.
- [x] **`bkn lsp` Command:** Wire an explicit `lsp` command into `bin/bkn`, including help text and a narrow method set (`initialize`, `didOpen`, `didChange`, `didClose`, `hover`, `publishDiagnostics`, `shutdown`, `exit`).
- [x] **Protocol Tests:** Pin framing, initialize/shutdown, hover responses, published diagnostics, and malformed-message handling without writing files or executing programs.
- [x] **Tooling Guardrails:** Keep compiler error strings unchanged, leave `11354_data_pod.t` untouched, do not update the stale `MANIFEST`, do not activate meta annotations implicitly, and add no runtime tables or IR extensions to the tooling layer itself. The separate opt-in runtime-table track in section 12 does not change tooling output or default compilation.

---

## 14. Shared-Memory OS Threads (Post-v0.1.0)

Goal: add explicit, race-free OS threads without importing Perl ithreads' implicit interpreter cloning, shared-scalar locking, or signal-based cancellation. Keep the share-nothing `Isolate` model from §8 as the default; add a distinct `Thread` model where sharing is always explicit.

- [x] **Design contract & terminology**
  - [x] Document `Isolate` vs `Thread` vs `Fiber`: an isolate owns a heap and ICB; a thread shares the process and may opt into a shared arena; a fiber stays thread-local.
  - [x] State non-goals: no implicit variable cloning, no automatic shared state, no implicit rethrow of thread exceptions at `join`, and no migrating suspended fiber stacks in v1.
  - [x] Add ICB capability gates `CAP_THREAD_CREATE=64` and `CAP_SHARED_MEMORY=128`. `CAP_SHARED_THREADS=32` stays as the legacy shared-domain enable bit: alone it normalizes to all three shared bits, omitting it denies all three, and supplying it with one fine-grained bit selects only that gate. `thread_*` checks the creation gate, shared handles/synchronization/atomics/cancellation check the memory gate, and isolates clear both fine-grained gates.

- [ ] **Thread lifecycle API**
  - [x] Add `Brocken::thread_create(sub { ... }, @args)`, `thread_join`, `thread_detach`, `thread_id`, `thread_yield`, `thread_sleep`, and `thread_is_alive`.
  - [x] Keep worker bodies static: fibers stay capture-free and parameterless, while isolate/thread inline bodies must pass every named lexical explicitly across a boundary-safe typed argument. Named workers keep the parameterized form.
  - [x] `join` returns one boxed value plus an optional exception object; exceptions never cross thread boundaries implicitly.

- [ ] **Memory model**
  - [ ] Keep per-isolate Immix heaps private. Add a shared arena only for objects explicitly marked `shared`.
  - [x] **v1 shared-cycle policy:** shared cycles are forbidden. A typed `shared` slot, `shared` parameter, thread argument, or atomic cell accepts only a raw process-owned handle or an immediate scalar cell; the lowerer rejects managed `Any` boxes, class instances, arrays/hashes, references, and closures with `Brocken::shared storage cannot hold a managed box, object, or aggregate at ...`. Atomic refcounts, a shared-object header bit/tag, Perceus ownership-domain checks, and locked trial deletion stay open for a later shared-object model.
  - [x] **Typed `Atomic<T>` slots:** `Atomic<i64>`, `Atomic<u64>`, `Atomic<bool>`, and `Atomic<ptr>` parse only under `use feature 'brocken_shared_threads';` and lower to pointer cells carrying their element type as source metadata. Generic `atomic_load/store/exchange/cmpxchg/fetch_add` intrinsics take those cells, keep the existing string-literal orders, emit typed atomic IR, and reuse the lock-serialized native emitter; the six legacy `atomic_*` intrinsics remain unchanged, and `Any` is never implicitly atomic.

- [ ] **Synchronization**
  - [x] Runtime `RwLock`, `Condvar`, `Barrier`, `Once`, and `Semaphore` objects allocated in the shared arena through the existing `bump_alloc` runtime helper; each create moves the hidden `%__heap_base` into the first argument and zeroes the platform block. Shared-arena allocation of `Mutex` handles itself remains open; v1 keeps mutex storage on process-owned malloc.
  - [x] Typed `mutex` handles with `Brocken::mutex_create/acquire/release` plus `lock ($mu) { ... }` sugar that releases on `return`/loop exit/exception and rejects holding a lock across a fiber yield/call/await.
  - [x] Typed `condvar` handles with `Brocken::condvar_create/wait/signal/broadcast`; `wait` statically requires the matching active `lock ($mu)` and raw `Brocken::cond_*` channel plumbing stays unchanged.
  - [x] Typed `rwlock` handles with `Brocken::rwlock_create/read_lock/read_unlock/write_lock/write_unlock` plus `read_lock ($rw) { ... }` / `write_lock ($rw) { ... }` sugar that releases on every exit path and rejects fiber suspension in both shared and exclusive scopes.
  - [x] Typed `barrier` handles with `Brocken::barrier_create($count)` and `Brocken::barrier_wait($barrier)` on native POSIX and Windows targets, with a mutex/condvar fallback on macOS, explicit zero Windows flags, a positive-count check, capability checks, distinct IR, and Wasm rejection. The raw intrinsic has no standalone scoped sugar; membership is derived by the safe `parallel` scope below.
  - [x] Typed `once` handles with `Brocken::once_create()`, internal `once_enter`/`once_finish`, and `once ($o) { ... }` scoped initialization. A claimant runs the body once, waiters block and skip it, success publishes the result, and a thrown value resets the object for retry and is rethrown after hidden `try`/`catch`/`finally` cleanup. Mutex/condvar-backed storage avoids `pthread_once`, distinct IR is rejected on Wasm, and fiber suspension is rejected with a separate `once initialization is active` diagnostic.
  - [x] Typed `semaphore` handles with `Brocken::semaphore_create($initial)`, `semaphore_wait`, `semaphore_post`, and `permit ($s) { ... }` scoped acquire/post cleanup. A literal negative count is rejected, waiters block on a condition variable, every exit path returns the permit, and Wasm rejects the distinct IR. Mutex/condvar-backed storage avoids POSIX `sem_*` and new PE imports, with a separate `semaphore permit is active` fiber-suspension diagnostic.
  - [x] **Safe-tier structured scopes:** `channel ($c) { ... }` snapshots the handle and closes it in a hidden `try/finally`; `guard (TYPE $state = EXPR) { ... }` hides a mutex and binds an immediate scalar payload only inside the protected block; `handoff (N, TYPE $state = EXPR) { ... }` seeds one guarded parent value, deep-copies it through a hidden channel into N static isolate workers, and binds each worker's owned copy lexically; `parallel (N) { ... }` derives barrier membership from a literal group size, creates and joins N static workers, and `rendezvous()` waits on the implicit barrier. Generated internals opt into the shared-thread gate automatically, while raw thread/barrier/once/semaphore/mutex/condvar/rwlock spellings still require `use feature 'brocken_shared_threads';`. No runtime helper is exported.
  - [x] Atomic intrinsics: legacy `atomic_*_i64` plus generic `atomic_load/store/exchange/cmpxchg/fetch_add/fence` with documented ordering names, distinct IR classes for each family, native lock-serialized lowering, and explicit Wasm rejection.

- [ ] **Channels and share-nothing interop**
  - [x] Reuse the deep-copy CCB channel path for safe handoff into isolate workers. `handoff (N, TYPE $state = EXPR) { ... }` evaluates one seed under a parent-side guard, sends N copies through an ordinary `chan_create` channel, and joins every capture-free worker in a hidden `try/finally`. The worker binds its received value lexically without a mutex because isolates clear every shared capability bit; `t/10000_katsuro/10952_guarded_handoff.t` pins AST/IR shape, validation, Wasm rejection, ABI stability, and a native two-worker run.
  - [ ] Add zero-copy ownership transfer only for explicitly moved shared boxes, with ownership checked in the lowerer.

- [ ] **Scheduler and fiber interaction**
  - [ ] Each OS thread owns its ICB, heap, and fiber scheduler; fiber stacks never migrate in v1.
  - [ ] Keep `ctx_swap`, stack guards, and ICB register pinning thread-local.
  - [x] Work stealing stays at the job-descriptor layer: `eg/work_stealing.bkn` claims scalar jobs with atomic cursors and creates each fiber locally; suspended FCBs are never migrated.

- [ ] **Cancellation and failure**
  - [x] Cooperative cancellation tokens checked at safepoints (loop back-edges, calls, channel operations, and thread creation) with safe-tier `cancellation`/`cancel` sugar, typed `Atomic<i64>` tokens, `ERR_CANCELLED` (7), and no forced thread kill.
  - [x] Deadlock diagnostics with a deterministic nested lock-order graph in tooling builds, with an opt-in `tooling_build` flag and no release-mode IR or runtime change.
  - [x] Include thread IDs in backtraces and diagnostics without changing existing single-thread message text. Shared workers seed a private `ICB::THREAD_ID`; `warn`, uncaught `die`, stderr backtraces, and `backtrace_string()` prefix `[thread ID] ` only when that word is nonzero. Pinned by layout, function-count, single-thread byte, and threaded stderr/backtrace regression tests.

- [ ] **Backends and platforms**
  - [x] Hosted pthread path for x86_64, ARM64, and RISC-V (with `CreateThread` on Windows); thread records, shared ICB views, and release calls are emitted by each native backend.
  - [ ] Unify the hosted thread path with the freestanding `clone` item in §9.
  - [x] Wasm returns an explicit unsupported diagnostic for all seven `thread_*` intrinsics, at source lowering and again at IR lowering before the isolate stubs.
  - [ ] Extend the ICB with shared-arena root and cancellation flags; the diagnostics slice above now owns the private thread-id word.

- [ ] **Testing and tooling**
  - [x] Add a `t/80000_threads/` band covering the feature gate, typed handles and durations, capability checks, native IR shapes, Wasm source and IR rejection, shared-record lifecycle boundaries, deterministic create/join/detach/id/yield/sleep/is_alive smoke with graceful skips, and the v1 acyclic shared-value diagnostics (`80600_shared_model.t`).
  - [ ] Extend the band with channel handoff, cancellation, and exception-containment cases as those surfaces land; `80300`–`81100` now cover atomic gates, IR, lifecycle, the v1 shared boundary, typed `Atomic<T>` cells, typed mutex/lock gates, IR, native lowering, cleanup paths, and contention, typed condvar gates, IR, active-lock ownership, native lowering, and producer/consumer wakeups, typed rwlock gates, IR, scoped shared/exclusive cleanup, native lowering, and reader/writer exclusion, and typed barrier gates, IR, count and handle diagnostics, native lowering, the macOS fallback, Wasm rejection, and a timed three-worker rendezvous; `81300` and `81400` now cover typed once/semaphore gates, IR, native lowering, Wasm rejection, ABI stability, scoped cleanup, retry and producer-wakeup behavior, with separate fiber-suspension diagnostics; `10950` now covers safe channel cleanup, member-derived `parallel`/`rendezvous` lowering, count validation, raw-primitive gates, Wasm rejection, ABI stability, and a native group rendezvous; `10952` now covers parent-guarded deep-copy `handoff`, capture-free isolate workers, lexical payload rejection, Wasm rejection, ABI stability, and a native two-worker run; `10953` now covers typed cancellation tokens, token flow into `parallel` workers, safepoint IR, scope and isolate-nesting rejection, Wasm rejection, ABI stability, and native loop/call cancellation; `81500` now pins the split capability bits, legacy-mask normalization, distinct thread/shared IR checks, isolate capability stripping, and native denial for each fine-grained gate; `80250` now pins checked-join exception-box delivery, integer and string payloads, parent-catch isolation, scalar-join drop behavior, worker `finally` cleanup, and consumed-release MIR on every native backend; `80260` now pins shared-arena `bump_alloc` storage, hidden `%__heap_base`, and exact platform block sizes for condvar, rwlock, barrier, once, and semaphore creates on every native backend; `80210` now pins compile-time thread-handle consumption, including double join/detach, use-after-consume, typed copies, mutually exclusive branches, reassignment, `finally` re-lowering, and generated `parallel` joins; `80350` now pins opt-in x86-64 hardware atomics, default and fallback mutex lowering, MIR shapes on SysV/Win64, byte/word/dword/qword encodings, unsupported-width and non-x86-64 fallback, Wasm rejection, ABI stability, and native contention.
  - [ ] Stress tests under TSAN/ASAN where available, plus a deterministic scheduler mode for reproducible interleavings.
  - [ ] Guardrails: existing isolate/channel tests stay unchanged, no implicit sharing is introduced, and default Brocken programs remain single-threaded.

---

## 15. Runnable Examples (`eg/`)

Goal: show a functioning compiler system with small Brocken programs that compile, link, and run from a checkout. The primary examples are real `.bkn` sources, with `.brocken` still accepted, and have documented `bkn build` / `bkn run` commands, deterministic output, and a smoke test that proves they still work.

- [x] **Fibers demo:** `eg/fibers.brocken` yields values back to the caller, resumes with a new value, and drives a second fiber with `fiber_await`. The printed interleaving makes suspend/resume visible without a debugger.
- [x] **Channels demo:** `eg/channels.brocken` fills and drains a bounded channel, checks that a full one-slot channel refuses a second send, then closes both channels.
- [x] **FFI demo:** `eg/ffi.brocken` declares typed Affix bindings for the real C `abs` symbol and calls them from a linked native image. The declaration spellings cover both the implicit symbol and an explicit rename.
- [x] **Example runner & docs:** `Brocken::Examples`, `eg/run_examples.pl`, `eg/README.md`, the main `README.md`, and `t/60000_examples/60000_examples.t` compile each example into a temporary executable and pin its exit status and stdout.
- [x] **Source-level isolate intrinsics:** `Brocken::isolate_create` / `Brocken::isolate_join` lower from `.brocken` source on native targets. A worker is a named capture-free sub or an inline body with explicit scalar captures, with up to five narrow integer/typed `chan` arguments and an i64-compatible scalar return; the synthesized wrapper seeds the worker's private ICB with the configured policy words. Wasm rejects both intrinsics explicitly. `examples/gcc_thread_test.brocken` is still stale and must not be treated as a working example.
- [x] **Isolate demo:** `eg/isolates.bkn` fans two named workers out to share-nothing OS threads and collects their raw i64 results with `isolate_join`. It is a host-only example and does not imply a shared-memory `Thread` API.
- [x] **Source extension:** `bkn` treats `.bkn` as the preferred Brocken source suffix while continuing to discover and build `.brocken` files. New projects scaffold `src/main.bkn`, and default build output strips either suffix.
- [x] **Cross-isolate channel demo:** `eg/isolate_channels.bkn` passes a shared typed `chan` handle to two share-nothing workers and collects scalar results after joining them. The wrapper forwards its own parameters instead of parent-function values, so variable-backed isolate arguments reach the worker intact. `t/10000_katsuro/10840_typed_channels.t` pins source typing, a native two-worker handoff, and a CCB created inside a worker that remains usable after `isolate_join`. Shared channels refuse boxed payloads rather than retain a sender heap; deep-copying boxed aggregates across isolate teardown still needs an ownership protocol.
- [x] **Shared-memory `Thread` API:** Add `thread_create` / `thread_join` / `thread_detach` / `thread_id` / `thread_yield` / `thread_sleep` / `thread_is_alive` only with an explicit shared-heap memory model and capability gate; keep it separate from the share-nothing isolate example.
  - [x] **Design note:** `docs/spec.md` §11.4 pins the process shared heap, `shared` pointer type, `use feature 'brocken_shared_threads';` source gate, the legacy `CAP_SHARED_THREADS=32` shared-domain enable bit plus `CAP_THREAD_CREATE=64`/`CAP_SHARED_MEMORY=128` fine-grained ICB bits, native-only restriction, atomic scalar surface, and the rule that channels notify but never confer ownership.
  - [x] **Gate and types:** `thread` and `shared` parse only under `use feature 'brocken_shared_threads';`, lower to pointer slots on native targets, are known to layout/DWARF, and are rejected with an explicit diagnostic on Wasm. `$Brocken::CAP_SHARED_THREADS` remains bit 32 as the legacy shared-domain enable bit, with `$Brocken::CAP_THREAD_CREATE` at bit 64 and `$Brocken::CAP_SHARED_MEMORY` at bit 128.
  - [x] **ICB state split:** `ICB::SHARED_HEAP` is an appended pointer; allocator and GC metadata now resolve through it while fuel, error, stack, fiber, gate, process, EH, and unwind words stay on the ICB view. Zero means the current single-heap alias, so isolates and the main program are unchanged.
  - [x] **Allocator synchronization:** A nonzero `SHARED_HEAP` block carries a process-owned mutex at its tail (`ICB::SHARED_LOCK` + 64 bytes). `shared_heap_attach` zeroes and initializes it before publication; allocator cursors, free lists, suspect buffers, GC sweeps, and reclamation paths acquire it at their outer boundaries, and with `SHARED_HEAP == 0` every guard is a no-op. `t/40000_runtime/40610_shared_heap.t` pins two ICB views over one state block, private control words, initialized lock state, nested acquisition, and lock-serialized reference counts.
  - [x] **RC and owner handshake:** Re-entrancy owner/depth moved to appended private ICB fields (`+296`/`+304`) so the owner check never races. Generated dynamic stores lower to `incref_shared($value, $heap_base)`, which takes the same process lock as `decref`; runtime helpers with an explicit heap parameter do the same, while GC restore paths stay plain under the enclosing `gc_drain` boundary. The one-argument `incref` remains the private-heap fast path. The implemented `atomic_*` surface defaults to the same process lock; hardware atomics are now an opt-in lowering described below.
  - [x] **Boundary enforcement:** `thread_create` accepts only narrow integer scalars or typed `shared` handles, rejecting ordinary `ptr`/`Any` values; `thread_join`/`thread_detach`/`thread_is_alive` require a typed `thread` handle and `thread_sleep` requires a 64-bit-or-narrow integer duration. All `thread_*` intrinsics emit a `CAP_THREAD_CREATE` check before their side effect, shared-state intrinsics emit `CAP_SHARED_MEMORY` checks, and Wasm rejects hand-built thread IR before the isolate stubs.
  - [x] **Thread primitives:** `thread_create` / `thread_join` / `thread_detach` / `thread_id` / `thread_yield` / `thread_sleep` / `thread_is_alive` lower to distinct IR classes and run on process-owned records with a shared ICB view: no private arena reclamation, no parent-frame-owned handles, and worker-side completion publication so `thread_record_release` can free detached workers on exit and join-owned records after reaping. Source lowering clamps negative sleep durations to zero and computes the POSIX timespec split once; POSIX backends call `nanosleep` and PE imports `Sleep`, with no new exported ABI helper. `t/80000_threads/` pins the native lifecycle smoke cases with graceful skips.
  - [x] **Atomics:** `atomic_load_i64` / `atomic_store_i64` / `atomic_exchange_i64` / `atomic_cmpxchg_i64` / `atomic_fetch_add_i64` / `atomic_fence` and the typed `atomic_load` / `atomic_store` / `atomic_exchange` / `atomic_cmpxchg` / `atomic_fetch_add` surface for `Atomic<T>` cells lower to distinct atomic IR classes and run under the published process mutex on the native x86-64, ARM64, and RISC-V64 backends. String-literal orders are validated at source, atomics emit a `CAP_SHARED_MEMORY` check, Wasm rejects source calls and hand-built atomic IR with the shared-thread diagnostic, and no exported ABI helper was added. `t/80000_threads/` pins gates, IR shapes, capability enforcement, main-thread semantics, cross-worker read-modify-write behavior, and typed cell lifecycle.
- [x] **Optional hardware atomics:** `Brocken->new(output => { hardware_atomics => 1 })` switches x86-64 atomic lowering from the process mutex to native plain MOV loads/stores, `LOCK XCHG`, `LOCK CMPXCHG`, `LOCK XADD`, and `MFENCE`. Only 8/16/32/64-bit cells use the hardware path; `Atomic<bool>`, wider cells, and every non-x86-64 backend keep the shared-mutex lowering. The option adds no runtime export, leaves `Brocken::Runtime::abi_v1` and the 352-function runtime unchanged, and does not relax the Wasm rejection. `t/80000_threads/80350_hardware_atomics.t` pins the option default, SysV/Win64 MIR shapes, mutex fallback, ABI invariants, and native single-thread, two-worker, and typed contention cases.
- [x] **Work-stealing fiber demo:** `eg/work_stealing.bkn` gives each shared worker a run queue of job descriptors, claims them with atomic head/tail cursors, and creates a fresh fiber on the claiming worker for each job. Fixed budgets make the collected results deterministic, and no live FCB migrates between threads.
- [x] **Nested fiber await:** every native `fiber_transfer` now stores the resuming fiber into the target's `FCB.parent`, so a target created by one fiber can be awaited by another. The awaiter resumes at its `fiber_done` check instead of the target returning to the root fiber.
- [x] **Nested fiber create:** native `fiber_create` allocates each 64 KiB stack and FCB as one process-owned block, and a hidden GC-managed record owns and frees that block. A fiber body can create another fiber directly, from a nested closure, or through a helper without carving a child stack out of its parent's fixed frame.
- [x] **Typed FFI signatures:** Affix-style `sub` declarations take their ABI from the signature. `libc()`/`libm()` route through the platform CRT on native targets; PE also accepts a string DLL name such as `user32.dll` for a platform-gated `MessageBoxA` demo. Arbitrary dylibs are rejected on ELF/MachO until ordinal-aware binding exists. On Wasm, `libc()`/`libm()` declarations fold to zero so the runtime's managed-arena paths keep working; importing native symbols into Wasm remains unsupported.

## 16. Class System Roadmap (`perlclass` / `Object::Pad`)

**Status:** Active Development (M0 complete; M1 object model shipped, including the instance-ownership contract with class-returning-call transfer, its `DESTROY` teardown, class-instance cycle scanning, `:weak` fields and locals, and the `builtin::` namespace with `weaken`/`unweaken`/`is_weak` plus the value introspection set `is_bool`/`created_as_*`/`stringify`/`numify`/`refaddr`/`reftype`/`blessed`, and the math/string helpers `ceil`/`floor`/`inf`/`nan`/`trim`)
**Targets:** v0.0.1 = `perlclass` (`use feature 'class'`) parity; v0.0.2 = selected `Object::Pad` features.

This section is the written plan for Brocken's object system. It was formerly docs/class_roadmap.md and is merged here so its status lives with the main checklist. The language design lives in docs/spec.md §§7–8.

Legend: **Shipped** (works today, exercised by tests) · **Partial** (works only for the simple case) ·
**Planned** (agreed, not built) · **Proposed** (recommended here, needs sign-off).

---

### 16.0 Baseline: what ships today

The current front end (`Brocken::Katsuro`) and lowerer implement a deliberately small, statically-typed subset. Everything below is verified against `lib/Brocken/Katsuro/{Lexer,Parser,AST,Lowerer}.pm`.

| Area | Supported today | Notes |
|---|---|---|
| Declaration | `class NAME [VERSION] [:ATTRS] { ... }` and the `class NAME;` statement form; `:isa(CLASS)` names one superclass | `:isa` resolves within the compilation unit; the optional `:isa` version argument and cross-unit `require` are not done |
| Fields | `field TYPE $name [:attr...] [= EXPR \| //= EXPR \| \|\|= EXPR];`, plus `field T @name` pointer arrays, `field [T; N] $name` inline arrays, and `field T %name` hashes | `TYPE` is required (a Brocken extension over `perlclass`) |
| Field attributes | `:param`, `:reader`, `:writer`, `:accessor`, `:weak` | `:accessor` expands to a reader plus a chaining writer. `:weak` stores the pointer without taking a reference: neither the constructor nor the generated writer increfs it, and the destructor and the cycle-scan hooks skip it, so the field cannot participate in a reference cycle |
| Accessor names | `:reader(NAME)` / `:writer(NAME)` / `:param(NAME)` carry payloads; the default name strips one leading underscore | Matches `perlclass` |
| Methods | `method NAME(TYPE $p, ...) :returns(RET) { ... }` | Typed params required; `RET` explicit or inferred; `$self` is a hidden receiver |
| ADJUST | `ADJUST { ... }` | Any number of blocks, run in declaration order; each sees `$self` and fields declared so far |
| `__CLASS__` | Shipped | Usable inside methods and field initializers (the constructor now runs with class context); evaluates to the class name as a string (F15 fixed) |
| Constructor | `Class->new(...)` (synthesised, never declared) | Positional values for `:param` fields in declaration order, then an optional trailing Hash of `name => value` overrides; `=`/`//=`/`||=` defaults; then `ADJUST`. Inlined at **every** call site, not emitted as a single `Class::new` function |
| Field access | Bare `$field` inside methods/`ADJUST`; `$obj->field` outside | Bare access is a compile-time GEP, not a call |
| Dispatch | Fully static: `$obj->m` resolves to `Class::m` by walking the receiver's static class up its ancestor chain | No vtable, no runtime lookup |
| Inheritance | Single superclass via `:isa(CLASS)`; parent fields sit first in the object; `DESTROY` chains derived→root; `SUPER::m` binds to the nearest ancestor | Fields are lexical (not inherited); methods are inherited |
| Instance | `bump_alloc(total_size)`; 8-byte header `refcount \| (tag << 24)`; fields packed from offset 8, each aligned to its natural width, object tail-padded to its max alignment | |

#### 16.0.1 Gaps against `perlclass` (the v0.0.1 work)

These are the differences that stand between the current subset and parity with `use feature 'class'`.
Brocken intentionally diverges in a few places (typed fields/methods, positional constructor args);
those are marked **Diverge** and argued in §16.1.6.

| # | `perlclass` feature | Brocken today | Disposition |
|---|---|---|---|
| C1 | `class NAME VERSION :ATTRS BLOCK` | Block form with an optional version and class attributes | **Shipped** |
| C2 | `class NAME;` statement form | Registers the name/version/attrs; a later block supplies the body | **Shipped** |
| C3 | Untyped fields `field $x`, `@x`, `%x` | Type required; `@`/`%` fields take a type (`field T @x`) and inline arrays need `[T; N]` | Diverge (types) + Partial (array/hash) |
| C4 | `:param(NAME)` + `_`-stripping default names | Custom param names and one-underscore stripping | **Shipped** |
| C5 | `:reader(NAME)` / `:writer(NAME)` + `_`-stripping | Custom accessor names and one-underscore stripping | **Shipped** |
| C6 | `:reader` on array/hash (list = contents, scalar = count) | Reader returns the base pointer; list/count needs the `want` protocol | Partial |
| C7 | `:writer` returns `$self` for chaining | Writer returns `ptr` (`$self`), so `$obj->set_x(1)->set_y(2)` chains | **Shipped** |
| C8 | `:writer` scalar-only | Writer is scalar-only | Match |
| C9 | Default operators `=`, `//=`, `||=` | All three; `||=` applies when the supplied value is false | **Shipped** |
| C10 | Multiple `ADJUST`, run in declaration order | `adjusts` is a list, lowered in order into one `Class::ADJUST` | **Shipped** |
| C11 | Superclass `ADJUST` blocks merged and run | The constructor runs every ancestor's `ADJUST` root-first | **Shipped** |
| C12 | Field initializers see earlier fields' values and may use `__CLASS__` | Initializers run with class context and see earlier fields; `__CLASS__` evaluates to the class name string (F15 fixed) | **Shipped** |
| C13 | `:isa(CLASS [VER])`, single superclass, `require` on demand | Parses and resolves `:isa(CLASS)` within the compilation unit; the optional `VER` argument and cross-unit `require` are not yet done | Partial |
| C14 | Inherited methods callable; fields *not* inherited | Inherited methods dispatch statically over the ancestor chain; fields stay lexical to the declaring class | **Shipped** |
| C15 | `SUPER::` static ancestor call | `SUPER::m` binds to the nearest ancestor strictly above the current class | **Shipped** |
| C16 | Method auto-signatures (defaults) | Typed; omitted trailing params take their `=` default | **Shipped** |
| C17 | Anonymous `method { ... }` | Missing | Planned |
| C18 | Lexical `my method` | Missing | Planned |
| C19 | Constructor takes `%arguments` named hash; fields looked up by name | Accepts positional **and** trailing hash | Diverge (superset) |
| C20 | `reftype($obj) eq "OBJECT"` | Native value; no Perl `reftype` | Diverge (n/a) |
| C21 | `DESTROY` (docs/spec.md §8.1) | Class-body `DESTROY { ... }` lowers to `Class::DESTROY`, which runs its own body then chains to the nearest ancestor's, derived-to-root; it is an ordinary inherited method, so `$obj->DESTROY` reaches it. A non-escaping `Class->new` local is reclaimed at scope exit through a generated `Class::__destroy` thunk that runs `DESTROY` exactly once, releases owned dynamic fields, then `free_obj`s the instance. A call that hands back a class-typed value is classified per function in a pre-pass: it transfers ownership only when every class-typed return is a fresh construction (or a proven-owned local/call), so the caller reclaims the instance at scope exit, while a returned `$self`/parameter/field stays borrowed and is never released by the caller (`t/10000_katsuro/10996_class_return_ownership.t`) | Shipped (escaped instances and unprovable whole-function borrows leak by design; class-typed fields shipped) |
| C22 | `:returns(Type)` return annotation replacing `-> RET` | Single type and typed tuples `:returns(A, B, ...)` (hidden caller-stack result slots) | Shipped |
| C23 | Roles | Compile-time `role`/`adjoin`/`requires` flattening shipped; `:does` and `:abstract` still open | Partial (v0.0.2 remainder) |
| C24 | `ADJUST` parameters | Missing | v0.0.2 (perlclass still TODO) |
| C25 | Metaprogramming API (PPC0022) | Missing | Defer |
| C26 | Extension attributes | Missing | Defer |

`perlclass` itself still lists C23–C26 as TODO, so "parity" for v0.0.1 means C1–C22 minus the ones
`perlclass` has not shipped either.

---

### 16.1 v0.0.1 — `perlclass` parity

#### 16.1.1 Declarations and versions (C1, C2)

**Done.** `parse_class_decl` reads an optional `VERSION` (the same literal `package NAME VERSION` takes, including a v-string) and a shared `:ATTRS` list, and both the block form and the `class NAME;` statement form are accepted. `version` and `attrs` are stored on `AST::Stmt::ClassDecl`. A body-less statement form only registers metadata: it never clobbers a definition, and a definition may be written before it. `:isa(CLASS)` is validated against the classes declared in the compilation unit (see §16.1.5 for cross-unit `require`). Tests: `t/10000_katsuro/10300_parser.t` (parser cases), `t/10000_katsuro/10980_class_inheritance.t`.

```
class Point 1.0 :isa(Base) { ... }
class Point;
```

The optional `VERSION` argument to `:isa` is not parsed yet.

#### 16.1.2 Fields, accessors, defaults (C3–C9, C12)

- **Types stay.** Brocken is statically typed; `field` keeps its required `TYPE`. A bare `field $x` can default to `Any` so `perlclass` code ports, but the type must remain expressible.
- **Array/hash fields (done).** Three spellings now parse: `field [T; N] $name` reserves `N` elements **inline** in the object, `field T @name` is one slot holding an element base, and `field T %name` is an opaque pointer slot for hash data. The layout in `register_class` gives each field a `slot_idx` (its first struct slot) and a `span` (slots occupied, `N` for an inline array, else `1`), and every `build_struct_gep` in the constructor, `populate_field_geps`, and the generated accessors now indexes by `slot_idx` rather than the 0-based class-field index — so a scalar declared after an inline array lands at the right offset. Element addressing is a plain base + `i * elemsize` GEP: an inline array's base is its own GEP, a pointer array's base is *loaded* from the slot, and neither carries the 24-byte header that a runtime-sized `my [...] @a` does (there is no array-valued expression to hand a heap pointer to a field, so the header-stepping wording above is gone). `:reader` on any of the three returns the base pointer (registered as `ptr`); the writer (pointer array / hash only — an inline array has no whole-value writer) stores a `ptr`; `:param` likewise takes a `ptr`, and a pointer-shaped field with neither `:param` nor a default is nulled in the constructor because `bump_alloc` does not zero. The roadmap's "contents in list context / count in scalar context" reader is deferred — it needs the `want` protocol. One inline array field's count must be a compile-time constant; `:param` on an inline array is rejected. Tests: `t/10000_katsuro/10970_array_hash_fields.t` (runtime, native targets).
- **Accessor naming (done).** The parser now reads attributes as `{name, arg}` records, so `:reader(NAME)` / `:writer(NAME)` / `:param(NAME)` carry their payloads, and the default accessor/param name strips exactly one leading underscore from the field name, matching `perlclass` (`$_x :param` is `new(x => ...)`, `$_x :reader` is `x()`, `$_x :writer` is `set_x()`). Chained writer calls resolve through a writer-method map rather than the `set_` prefix, so custom writer names chain too. Tests: `t/10000_katsuro/10960_class_accessor_names.t` (runtime, all native targets), parser and lowerer cases.
- **Chaining (done).** `:writer` returns `$self` (registered as `ptr`); `_expr_class` in the Lowerer resolves the class of a chained writer call so `$obj->set_x(1)->set_y(2)` type-checks.
- **`||= defaults` (done).** Accepted in `parse_field_decl` and threaded through the constructor lowering: when a value is supplied and is false, the default replaces it (`icmp eq 0` + `select`); when the field is absent, the default is stored directly. The operators themselves were then generalised off fields: `//`, `//=`, and `||=` now work on ordinary variables and in expressions (`my Any $x; $x //= 5;`, `$a // $b // 0`), with `//=`/`//` testing a `ptr`/`Any` slot against null and `||=` against zero (§3, docs/spec.md §4.6).
- **Field-init visibility (C12) (done).** Field defaults are lowered in the inlined constructor with class context: the constructor binds `$self`, sets `$current_class` (so `__CLASS__` and `$self->m` resolve), and binds each field's GEP to its name as the field is assigned, so `field $y = $x + 1` reads an earlier field — whether it was set positionally, by name, or by its own initializer. All bindings are restored at the end so they never leak into the caller, and class context is established only around the initializers so a caller passing its own field to a constructor still gets its own type. `__CLASS__` now evaluates to the qualified class name as a string (F15 fixed: it lowers to a NUL-terminated rodata blob like a string literal, so it prints and compares correctly). Tests: `t/10000_katsuro/10965_field_init_visibility.t` (runtime, native targets) and `t/10000_katsuro/11220_class_const.t`.

#### 16.1.3 Methods (C16–C18, C22)

- **`:returns(Type)`.** Done: the attribute form is now the only spelled return annotation on both `sub` and `method`, and the old `-> RET` form has been removed from the parser, core runtime, tests, and examples (§3). Typed tuples `:returns(A, B, ...)` are also supported on named subs and methods: the callee writes each value into a hidden caller-stack slot and returns `void`, and a tuple call in list context materializes a tag-7 list for ordinary destructuring. Anonymous subs keep the uniform boxed closure ABI and reject tuple annotations.
- **Parameter defaults (done).** `method greet(String $name = "someone")`. A default parses as an expression after `=`, and omitted *trailing* parameters are filled at the call site: a default may reference any earlier parameter (including one that was itself defaulted), because each value that lands in a parameter is bound to the parameter's name while the call lowers. Filling stops at the first omitted parameter without a default. Defaults evaluate in the caller's context, so they can use caller-scope variables but not the callee's fields or `$self`. Tests: `t/10000_katsuro/10950_param_defaults.t` (runtime, cross-target), parser and lowerer cases.
- **Lexical `my method`** and **anonymous `method { ... }`.** Lexical methods are a scoping change in the parser plus a private symbol naming scheme. Anonymous methods need a code-pointer value; if the body captures no fields/locals it can lower to a raw code address (like the existing non-capturing anonymous `sub`), otherwise it needs the closure environment planned for logic. Recommend shipping the non-capturing form first, and documenting the capture limitation.
- **Method attributes** beyond `:returns` (`:override`, `:common`, `:lvalue`) are Object::Pad territory; see §16.2.

#### 16.1.4 ADJUST (C10, C11, C12)

- **Multiple blocks (done).** `ClassDecl::adjusts` stores a *list*; `lower_adjust` lowers each body into one `Class::ADJUST` in declaration order.
- **Inherited chain (done).** The inlined constructor walks `_ancestors` root-first and calls each ancestor's `Class::ADJUST`, so a parent's validation runs before the child's, matching the order the object was initialized in.
- Keep the current behaviour that ADJUST sees `$self` and fields assigned so far.

#### 16.1.5 Inheritance and `SUPER::` (C13–C15)

This is the centrepiece of v0.0.1 and the only structural change to the object model.

**Shipped.** `:isa(CLASS)` resolves a single superclass within the compilation unit, and the whole chain is laid out and dispatched statically. `register_class` records each class's own fields and metadata; `_layout_class` then gives every class in the chain absolute slot indices and byte offsets (parent block first) once *all* classes are registered, so a parent may be declared after its child. Class runtimes are generated ancestors-first, so an inherited method is registered before a descendant body resolves it. Method dispatch walks the ancestor chain; `SUPER::m` binds to the nearest ancestor strictly above the current class; the constructor consumes `:param` values root-first and runs every ancestor's `ADJUST`. Tests: `t/10000_katsuro/10980_class_inheritance.t` (runtime, native targets), plus parser and lowerer cases in `t/10000_katsuro/10300_parser.t` and `10400_lowerer.t`. Still to do: the optional `:isa(CLASS VERSION)` argument and the `inherit` alias, and cross-unit `require`.

**Surface.** `class NAME :isa(PARENT [VERSION])`. A single superclass. `SUPER::method(args)` resolves to the nearest ancestor (starting at the parent of the *statically known* current class) that defines `method`.

**Layout.** An instance of a derived class is the parent's field block followed by the child's field
block; `total_size` is the sum over the whole chain. Field indices are absolute into this layout, so
an inherited method still addresses its own fields at the same offsets. This mirrors `perlclassguts`
(`xhv_class_next_fieldix`, `fieldstash`), where a subclass's fields start after the parent's.

**Privacy.** Fields are lexical: a subclass method binds GEPs only for fields *it* declares, never
the parent's. Inheritance of *methods* is public; inheritance of fields is not.

**Dispatch.** Static. `resolve_class_name` already yields the receiver's static class; extend it to
walk ancestors until it finds the method. Because the class is known at compile time, this stays a
direct call — no vtable. The trade-off is documented: a single call site cannot dispatch
polymorphically across sibling subclasses unless the receiver's static type is the common ancestor, in
which case it resolves to the ancestor's implementation. See §16.4 Q1 for the dynamic-dispatch question.

**Construction.** Give each class a `:param` name map (`name → absolute field index`) copied from
its parent and extended with its own params, replicating `xhv_class_param_map`. `new` on the most
derived class:
1. allocate `total_size`,
2. walk root→derived field initializers, consuming named args and applying defaults,
3. walk root→derived ADJUST blocks.

**`SUPER::` lowering.** When lowering a method of class `C`, a `SUPER::m` call binds to the nearest
ancestor of `C` (strictly above `C`) whose own method table has `m`. This is the forward-looking
example currently in docs/spec.md §8 (`DatabaseConnection::Static :isa(DatabaseConnection)` calling
`$self->SUPER::commit`).

**`require` on demand.** `perlclass` will `require` a superclass module if it is not loaded. Brocken
has no module loader yet (see §11 and docs/spec.md §17.4); within one compilation unit the class is
simply looked up. Cross-unit `require` is gated on the module system and should be a follow-up, not a
v0.0.1 blocker.

#### 16.1.6 Destructor (C21)

`DESTROY { ... }` is specified in docs/spec.md §8.1 and tracked in §2. The syntax and chaining are in:

- **parsing `DESTROY` as a class-body member (done).** The lexer reserves the keyword; the parser stores a list of `DESTROY` blocks on `ClassDecl::destroys`, like `ADJUST`. After `->` the reserved word is also accepted as a method name, so `$obj->DESTROY` reaches the generated method.
- **a generated `Class::DESTROY` that chains derived→root (done).** `lower_destroy` lowers the class's own blocks and then calls the nearest ancestor's `Class::DESTROY`, so teardown runs derived-to-root; a class without its own `DESTROY` simply inherits the ancestor's.
- **cascading `decref` of every managed field at reclaim (done).** The generated `Class::__destroy` thunk walks the full ancestor `fields` map and `decref`s every owned dynamic field after user `DESTROY` runs, then frees the instance. A pointer-typed field (`String`, array, hash, raw `ptr`) is not RC-tracked, so it has nothing to release. Class-typed fields (a field whose static type is another class) are now parseable and are released through their own destructors: the annotation resolves to a direct instance pointer that the field owns, so `Class::__destroy` cascades the child's destructor and the collector's generic class walker reaches it through the class's owned-field offset table. A `:weak` class-typed field opts out and is skipped by both.
- **automatic invocation when the reference count reaches 0 (done).** The runtime decrement is split so the compiled release site owns the decision: `decref_obj` decrements and returns the new count without freeing, and `free_obj` reclaims. A `ptr` local bound to a fresh `Class->new` is tracked as an owned instance and, at scope exit, the emitted code branches to the statically-known `Class::__destroy` exactly when the returned count is zero. Selecting the destructor at the call site — where the instance's static class is known — keeps the runtime dispatch-free. The local is only tracked when an escape scan proves nothing else can reach it; a local handed anywhere as a value keeps its reference, which leaks rather than dangles. `Class->new` is inlined and never a `Call`, so an instance is never an owned RC call result.
- **`gc_scan_obj` for class instances (done).** `gc_scan_obj`/`gc_restore_refs` scan Lists and Hashes (`Tag 7`/`Tag 8`), and now also class instances. The constructor stamps a dense class id into the header's auxiliary bits (tag `4`, the tag a boxed `ptr` shares but which a boxed `ptr` leaves at zero), and the compiler emits a per-class owned-field offset table plus a generated direct-call dispatcher (`Brocken::Runtime::gc_scan_class`/`gc_restore_class`) that hands the table to the generic `gc_scan_instance`/`gc_restore_instance` runtime walker. A class with no owned dynamic or class-typed field against its whole chain is marked Leaf so the collector never buffers it. `gc_drain` now runs automatically (`maybe_gc_drain` sweeps once the buffer reaches 256 suspects), and Phase 3 runs the reclaimed instance's `DESTROY` through the generated `gc_destroy_class` dispatch before freeing it.
- **a hard abort if a destructor throws during unwinding.** Pending the ownership work above; there is nothing to unwind into yet.

This pairs naturally with the inheritance layout work: teardown walks the same absolute field map. Tests: `t/10000_katsuro/10985_class_destroy.t` and `t/10000_katsuro/10990_instance_ownership.t` (runtime, native targets), plus parser and lowerer cases in `t/10000_katsuro/10300_parser.t` and `10400_lowerer.t`.

#### 16.1.7 Deliberate divergences from `perlclass`

These are intentional and should be recorded, not "fixed":

1. **Typed fields and methods.** `perlclass` is untyped; Brocken requires/propagates static types.
2. **Positional constructor arguments.** `perlclass` accepts only `%arguments`. Brocken accepts
   positional `:param` values *and* a trailing named hash. Superset, kept for ergonomics.
3. **No `reftype`/`bless` identity.** Instances are native structs, not `SVt_PVOBJ`. `Brocken::*`
   introspection is the equivalent, if and when a metaprogramming API lands.
4. **Static dispatch.** By design; see §16.1.5 and §16.4 Q1.

---

### 16.2 v0.0.2 — `Object::Pad` features

`Object::Pad` is a superset of `perlclass` that experimented first and shipped more. This section
adjudicates each feature against Brocken's constraints (AOT, static types, no Perl runtime, static
dispatch, RC/Immix). Decisions are recommendations for sign-off.

#### 16.2.1 Adopt — fits the model directly

| Feature | What it is | Why adopt | Work |
|---|---|---|---|
| `:abstract` + bodyless methods | Class may not be instantiated until subclasses supply required method bodies | Pure compile-time check; ideal for AOT | Moderate |
| `:lexical_new` | Constructor is not installed as a named method | Compile-time scoping; lets a class own its constructors | Small |
| `my class` / anonymous `class {}` | Lexically scoped / anonymous classes | Front-end scoping; anonymous classes are just unnamed struct types | Small |
| `inherit` | Newer spelling of `:isa` with a flexible argument list | Adopt as the preferred spelling once `:isa` exists; keep `:isa` as an alias | Small (on top of C13) |
| `:strict(params)` | Constructor rejects unknown named args | Better diagnostics; cheap once the `:param` map exists | Small |
| ADJUST `:params` (and/or `ADJUSTPARAMS`) | ADJUST blocks consume named constructor params | Direct extension of the `:param` map; typed in Brocken | Moderate |
| `:mutator` | lvalue accessor for a scalar field | Static lowering to get/set; useful sugar | Small |
| `:accessor` | Combined reader/writer | Implemented as an M0 win (reader + chaining writer) | Done |
| `:weak` | Accessor/constructor assignments don't take ownership | Shipped. The constructor, the generated writer, and a plain field assignment all store without an `incref` (and never `decref` the displaced value); the generated destructor and the class's collector offset table skip the field, so a weak edge cannot hold a cycle open. The referent must outlive the instance (the field may dangle otherwise). The same rule applies to a `:weak` local, and ownership can be toggled at runtime with `builtin::weaken`/`unweaken`/`is_weak` (`t/10000_katsuro/10998_weak_vars.t`) | Done |
| `:reader`/`:writer`/`:param(NAME)` + `_` rule | Custom accessor names | Same as C4/C5; adopt fully | Done (C4/C5) |
| Default `//=` and `||=` | Field default operators | `||=` implemented (C9); custom names still planned | Done (`||=`) |
| Method `:override` | Assert a method overrides an ancestor's | Compile-time check over the static method table | Small |
| Lexical / anonymous methods | Private methods; method values | Same as C17/C18 | Moderate |

#### 16.2.2 Adapt — adopt the intent, redesign for a typed static language

| Feature | `Object::Pad` semantics | Brocken plan |
|---|---|---|
| `role` + `adjoin` / `requires` (+ role `adjoin`) | Compile-time composition; a role provides methods, fields, and required-method declarations; applied at compile time | **Done: flatten at compile time.** A role is a fragment of methods + fields + `requires`. `adjoin` copies the role's members into the consuming class, dedups shared roles, runs `requires` checks, and errors on conflicting definitions. Field indices are assigned at the point of application in a deterministic order. Role methods have no standalone symbol (no `:compat`). This mirrors `Object::Pad` conceptually while staying vtable-free. |
| `BUILDARGS` | A class method that munges the constructor arg list before fields are assigned | **Adopt, typed.** Let a declared class method `BUILDARGS` receive the raw typed argument list and return the `:param` values. Since Brocken arguments are typed, the "arbitrary bag" nature is bounded. Lower it as an ordinary static method returning a known shape. |
| `BUILD` | Per-component phaser receiving the raw constructor args after fields are assigned | **Defer or adapt.** `BUILD`'s ability to inspect an arbitrary arg bag conflicts with typed constructors. If adopted, restrict `BUILD` to params declared by ADJUST `:params`, so its signature is statically known. Recommend deferring until ADJUST `:params` and roles exist. |
| Method `:common` | A method that is not selected when resolving bareword function-call names (so a class method `new` can coexist with the constructor) | **Adopt as a naming-namespace rule.** Brocken already distinguishes `Class::method` from a bare function; encode `:common` to suppress the bareword alias if/when one is introduced. |

#### 16.2.3 Defer

| Feature | Why defer |
|---|---|
| Metaprogramming API (PPC0022) | Requires a runtime class/method/field registry. A native AOT image could emit a static descriptor table, but this is a whole sub-project. |
| Extension attributes (user-defined class/field attributes) | Needs a compile-time plugin interface; wait until the built-in attribute set is stable. |
| Field initialization *blocks* `field $x { ... }` | `Object::Pad` allows full statements; Brocken can support expression defaults first and add statement blocks later. |
| `:inheritable` field inheritance | Directly contradicts the lexical-privacy rule that makes fields safe. If needed, expose fields through generated accessors instead. |
| `:lvalue` methods | Needs first-class lvalue/reference returns, which Brocken does not have yet. |

#### 16.2.4 Reject

| Feature | Why reject |
|---|---|
| `:repr(native/HASH/keys/magic/pvobj/autoselect)` | These select a *host Perl* representation. Brocken's representation is already a native struct; there is no host object to select. Accept-and-ignore `:repr(native)` for portability, error otherwise. |
| `:compat(invokable)` | Exists so role methods can be invoked on non-`Object::Pad` Perl objects during migration. Brocken has no Perl objects to migrate, and flattening already covers the legitimate use. |
| `has` (removed in `Object::Pad` 0.813) | Dead keyword; `field` is the spelling. |
| `ADJUSTPARAMS` *and* `ADJUST :params` simultaneously | Pick one spelling. Recommend `ADJUST :params` (typed) and reject `ADJUSTPARAMS` as too untyped. |

---

### 16.3 Object-model internals to build

Ordered by dependency.

1. **Class metadata registry.** Extend the `classes` hash entry with `parent`, `version`, `abstract`, `roles`, `required_methods`, and a `param_map` copied from the parent chain. This is the Brocken analogue of `xhv_class_*` in `perlclassguts`.
2. **Field map and alignment.** Absolute field indices over the whole chain; introduce alignment padding in `register_class` (currently fields are packed with no padding, which is fine for the i64-only tests but not for mixed widths).
3. **Accessor attribute records.** `[{name, arg}]` instead of bare strings; custom names and `_`-stripping are handled (a name is stored with the record that overrides it, and the registry keeps each field's resolved `param_name`).
4. **Constructor chaining.** Emit a real `Class::new` function instead of inlining the constructor at every call site (today it is inlined, which duplicates field initializers and has no class context). `new` walks root => derived initializers and ADJUST blocks over the merged `param_map`; `:strict(params)` checks leftovers; ADJUST `:params` consumes named args.
5. **Static ancestor resolution + `SUPER::`.** Extend `resolve_class_name`/`lower_method_call` to walk the chain; add an AST node for `SUPER::m`.
6. **`DESTROY` chaining + cascading teardown.**
7. **Role flattening.** Done for `role`/`adjoin`/`requires`: roles are compile-time fragments, members are appended to each consuming class before layout and code generation, and `requires` (with optional signature) is checked after class runtime generation. `:abstract` is still open.
8. **Anonymous/lexical methods.** Private naming; code-pointer lowering for non-capturing bodies.

---

### 16.4 Open design questions

- **Q1 — Dynamic dispatch.** Do we ever need a vtable? Heterogeneous collections of sibling
  subclasses, plugin registries, and `:abstract` interfaces all want it. Proposal: keep static
  monomorphic dispatch as the default (zero cost), and add an explicit opt-in interface/`does`-based
  dispatch later rather than baking a vtable into every object. Needs a decision before roles ship,
  since roles are the usual path to interface-style polymorphism.
- **Q2 — Constructor argument model.** Keep the positional superset, or move to `perlclass`'s
  named-only `%arguments`? Keeping both is friendlier but complicates `:strict(params)` and
  `BUILDARGS`.
- **Q3 — Cross-unit `:isa`/`require`.** Depends on the module system (docs/spec.md §17.4). Until then, `:isa`
  is restricted to classes in the same compilation unit.
- **Q4 — Field initializer restriction.** `Object::Pad` forbids control-flow that leaves a field
  initializer. Brocken should decide whether to enforce this or allow it (the current lowering simply
  inlines defaults into the constructor).
- **Q5 — `:param` on inherited fields.** Fields are not inherited, but `:param` *names* are (the map is
  copied). Confirm that a subclass constructor still accepts a parent's `:param(NAME)` — `perlclass`
  says yes.
- **Q6 — Anonymous method captures.** Ship non-capturing only, or block on the closure environment?

---

### 16.5 Suggested sequencing

1. **M0 (v0.0.1, no model change):** `:returns`, parameter defaults, `||=`, custom accessor names, `_`-stripping, `:writer` chaining return, multiple `ADJUST`, field-init visibility, `:accessor`, `:weak`, array/hash fields.
   *Done:* `:returns` (C22), `||=` (C9), `:writer` chaining (C7), multiple `ADJUST` (C10), `:accessor`, custom accessor names + `_`-stripping (C4, C5), parameter defaults, field-init visibility (C12), array/hash fields, `:weak`. M0 is complete. `:weak` (`t/10000_katsuro/10997_weak_fields.t`) stores a dynamic field without taking a reference, and the destructor and the collector's class offset table skip it, so a weak edge cannot hold a cycle open; its referent must outlive the instance. The object header refcount is released for a non-escaping instance at scope exit (`decref_obj`/`free_obj` with the `Class::__destroy` thunk, C21), and class instances are scanned by the cycle collector through a per-class owned-field offset table selected by the header class id. Also deferred: list-context/count readers for array/hash fields (needs the `want` protocol).
2. **M1 (v0.0.1, object model):** field-map/alignment rework; class versions and attributes; `:isa`; static ancestor resolution; `SUPER::`; constructor chaining; `DESTROY`.
   *Done:* natural-width field alignment (`t/10000_katsuro/10975_field_alignment.t`), class versions + attributes and the `class NAME;` statement form (C1, C2), `:isa(CLASS)` single inheritance (C13), static ancestor resolution and inherited method dispatch (C14), `SUPER::` (C15), constructor chaining over the ancestor `:param` chain with root-first `ADJUST` (C11), and the instance-ownership contract (`t/10000_katsuro/10990_instance_ownership.t`). `DESTROY` (C21) parses, lowers to a `Class::DESTROY` that chains derived→root, and is callable as a method (`t/10000_katsuro/10985_class_destroy.t`); a non-escaping `Class->new` local is now reclaimed at scope exit through the generated `Class::__destroy` thunk, which runs `DESTROY` exactly once, releases owned dynamic fields, then frees the instance. *Deferred:* the optional `:isa(CLASS VERSION)` argument and the `inherit` alias (class-typed fields are now done).
3. **M2 (v0.0.2):** compile-time `role`/`adjoin`/`requires` flattening is done; remaining work is `:does`/`:abstract`; ADJUST `:params`; `:strict(params)`; `:lexical_new`; `my class`; `inherit`; `:override`/`:common`; lexical/anonymous
   methods.
4. **M3 (v0.0.2+):** `BUILDARGS`; metaprogramming descriptor tables; extension attributes; lvalue methods.

Each milestone should add a focused test alongside the feature (the existing class tests live in
`t/10000_katsuro/` and `t/40000_runtime/40200_runtime_alloc.t`).
