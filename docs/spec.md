# The Brocken Language Specification

**Author:** Sanko Robinson
**Version:** v0.0.1
**Status:** Active Development

> **Implementation Note:** This document specifies the target language and compiler architecture. Brocken is under active development. Sections below describe the authoritative design and current implementation invariants. For outstanding milestones and known gaps, refer to [`TODO.md`](../TODO.md).

---

## 1. Philosophy & Compiler Architecture

### 1.1 What This Compiler Does

Brocken is a systems programming language with the ergonomics and expressiveness of modern Perl. The Brocken compiler parses this Perl-like syntax and compiles it Ahead-Of-Time (AOT) directly into standalone native machine code (Linux ELF, Windows PE, macOS Mach-O, and WebAssembly) for x86_64, ARM64, and RISC-V architectures.

**Brocken's compiler and self-hosted runtime are written in Perl 5 and Brocken rather than C; it uses no GCC and no LLVM.** Everything from the instruction encoders to the linker is written from scratch. Native images may still use linker-resolved OS imports and, on x86-64 ELF, libgcc for unwinding; a freestanding no-libc mode remains a milestone.

### 1.2 Core Pillars

- **Zero-Dependency AOT Execution:** Output binaries need no Brocken runtime interpreter. I/O and threading are implemented via direct kernel system calls or linker-resolved OS-level dynamic imports; a fully freestanding no-libc configuration is still outstanding.
- **Self-Hosted Runtime (`core.brocken`):** The garbage collector, memory allocator, fiber scheduler, and channels are not written in C. They are written in Brocken using the Unsafe Native Subset (`use feature 'brocken_native_types';` and `Brocken::*` intrinsics).
- **Share-Nothing Concurrency:** Concurrency relies on independent OS threads (Isolates) with strict thread-local heaps. Because heaps are isolated, **reference counting requires zero atomic locks**.[^rcgc]
- **Deterministic Memory:** Memory is managed by Immediate Reference Counting utilizing an Immix Bump-Allocator[^immix] and segregated free lists (`free16_head` and `free_big_head`). Circular references are handled by Bacon & Rajan trial deletion.[^trialdeletion]
- **Ultra-Modern Perl Ergonomics:** Brocken adopts modern Perl idioms while shedding historical parsing ambiguities: invariant sigils, Corinna-style classes with `ADJUST`/`DESTROY`, compile-time attributes, strict lexical scoping, and structured exception handling.[^perldocs]

### 1.3 Known Incomplete

This is the design of record. Several items originally listed as future work have shipped; [`TODO.md`](../TODO.md) remains the authoritative tracker for what is still outstanding.

- **Perceus (10.1):** Borrow annotations, RC-pair elision, and terminal affine moves are inferred in the middle end; general reuse analysis is still future work, and the Caller-Borrows contract remains enforced by the lowering conventions.
- **Concurrency (11):** Isolates, the fiber scheduler, thread-local heaps, bounded channels, and inlined mutex/condvar synchronization are shipped. Channel aggregates are deep-copied across heap boundaries. The gated shared-memory thread model in 11.4 ships with typed mutexes, `lock` sugar, typed reader-writer locks, typed barriers, typed one-time initialization, typed semaphores, lock-serialized atomic intrinsics, and a work-stealing job demo. Safe-tier `channel`, `guard`, `handoff`, `parallel`, and `rendezvous` scopes provide structured cleanup, scoped state, cross-worker guarded copies, and member-derived collectives without exposing raw handles; `cancellation` and `cancel` add cooperative safepoints over the same typed atomic machinery.
- **Exceptions (9.2):** `try`/`catch`/`finally` use zero-cost unwinding on x86-64 ELF (DWARF `.eh_frame` through libgcc) and x86-64 PE (Windows SEH). Other native targets and WebAssembly retain the ICB SJLJ dispatcher. `finally` runs for `last`, `next`, and `return`.
- **Language Surface:** Invariant postderef tokens (`->$*`, `->@*`, `->%*`) (5), anonymous closures (7.3), role flattening, and versioned packages are shipped. The special-variable registry covers the supported punctuation variables; other spellings are reserved with explicit diagnostics. The v5.4x compatibility track supports `use VERSION`/pragmas, `our`, `local`, `const`, string interpolation, postfix modifiers on declarations, and `STDOUT`/`STDERR` selection on `say`/`print`. File I/O through `open`/`close`, `print $fh`/`say $fh`, `<$fh>`, `readline`, and `eof` is available on native targets. Literal `m//` matching with `=~`/`!~` and edge anchors (`^`, `$`) is available as a compatibility slice, along with quantifiers, dot, character classes, the ASCII `\d`/`\D`/`\w`/`\W`/`\s`/`\S` shorthands, alternation, capturing `(...)` and non-capturing `(?:...)` groups, the `i`, `m`, `s`, and `x` modifiers, literal and non-global substitution, reusable `qr//` descriptors in native `ptr` or untyped `Any` scalars, and the match variables `$1`..`$9`, `$&`, ``$` ``, `$'`, and `$+`; string `eval` remains outside the current surface.
- **Backends:** x86_64 is the reference backend; ARM64 and RISC-V are fully supported. WebAssembly rodata and data segments are implemented and validated in CI. Native images still depend on OS imports, and a freestanding no-libc configuration remains open.

[`TODO.md`](../TODO.md) is the authoritative tracker for work in progress.

---

## 2. Lexical Structure, Variables & Sigils

### 2.1 Element Sigils

Brocken follows Perl's element sigils: a single element is read with `$`, a whole array or a slice with `@`, and a whole hash with `%`. The sigil on an access names what the expression yields, while the bracket picks the container: `$arr[0]` and `$map{"key"}` are elements, `@arr[LIST]` and `@map{KEYS}` are slices, and `%map` is the whole table.

| Sigil | Container | Whole container | Single element | Slice |
|---|---|---|---|---|
| `$` | Scalar / Object / Reference | `$x` | — | — |
| `@` | Array | `@arr` | `$arr[0]` | `@arr[LIST]` |
| `%` | Hash | `%map` | `$map{"key"}` | `@map{KEYS}` |

The declaration sigil is fixed: `my @arr` and `my %map` always name an array and a hash. For compatibility the older `@arr[0]` and `%map{"key"}` element spellings are still accepted, but `$` is the form to write. A reference is taken with `\$x`, `\@arr`, or `\%map`.

### 2.2 Scoping, Declarations & Special Constants

Variables are lexically scoped:
- `my` - Lexical variable declaration.
- `our` - Package-scoped global variable.
- `local` - Temporarily save and replace a declared package global for the current dynamic extent. The restored value is shared with every callee and closure that reads the same package cell. The current subset accepts one scalar `our` global, restores on normal block exit, loop exit/back edge, `return`, `last`/`next`, same-frame `try`/`catch`/`finally` exit, and exceptions that unwind out of the declaring frame into a caller handler. Native x86-64 uses a hidden cleanup-only unwind region, with active `try` scopes pushing a marker so a bare throw with no user handler still falls through; SJLJ targets use a cleanup-kind handler that is skipped for unhandled throws. Active flags prevent double restoration and skip saves that were never executed. The subset rejects arrays, special variables, lexical targets, postfix modifiers, and compound initializers.
- `state` - Persistent lexical variable. Each declaration has one cell in a lazily allocated table on its isolate's control block; a plain `=` initializer runs once per isolate, while `//=` and `||=` re-check the persistent value on every execution.
- `const` - Compile-time constant (emitted into `.rodata`).

**Compile-Time Pseudo-Constants:**
- `__PACKAGE__` - String name of the enclosing package (defaults to `"main"`).
- `__CLASS__` - String name of the enclosing class within a method or class body.
- `__FILE__` - String literal of the current compilation unit filename.
- `__LINE__` - Integer constant of the current source line.

### 2.3 Perl Special Variables

Brocken reserves Perl's punctuation variables and routes every one through a single registry
(`Brocken::Katsuro::Special`) that decides what a reserved spelling means. An *implemented* variable lowers to real
behavior; a *planned* one is reserved but a compile error until its runtime backing exists, never a silent `undef`.

| Variable | Status | Meaning |
|---|---|---|
| `$_` | implemented | The implicit `for`/`foreach` loop variable and the `map`/`grep` block parameter. |
| `@_` | implemented | The arguments of a variadic `sub`/`method` (one written without a parameter list), in call order; a bare `shift`/`pop` operates on it. |
| `$a`, `$b` | implemented | The comparison variables for `sort { ... }`. |
| `$@` / `$EVAL_ERROR` | implemented | Error payload from the last failing `try` block. |
| `@ARGV` | supported | Command-line invocation arguments (excluding the program name). |
| `%ENV` | supported | Process environment hash. |
| `$$` / `$PID` | implemented | Isolate or process ID (a `getpid` syscall on POSIX, `GetCurrentProcessId` on Windows, zero on Wasm). |
| `$!` / `$ERRNO` | implemented | Host platform system call error code (`errno`) through the platform's per-thread errno accessor. |

---

## 3. The Type System & Nullability

Brocken maintains a strict syntactic and physical separation between **managed/nullable Perl containers** (Capitalized) and **unboxed raw machine types** (lowercase).

### 3.1 Unboxed Machine Types (The Unsafe Subset)

Enabled via `use feature 'brocken_native_types';`, these bypass Fat Scalar overhead and do not participate in reference counting:

* `i1` (Native 1-bit integer; a wider value stored in it is masked to bit 0)
* `i8`, `u8`, `i16`, `u16`, `i32`, `u32`, `i64`, `u64`, `i128`, `u128` (Integers)
* `f32`, `f64` (IEEE 754 Floating Point)
* `bool` (Logical boolean; promoted to `Any` when handed a value a one-bit slot cannot hold -- see below)
* `ptr` (Opaque 64-bit machine pointer)
* `chan` (Typed channel-control-block handle; lowers to the same 64-bit pointer representation as `ptr`)
* `int` (Alias for `i64` on all current targets)
* `void` (Zero-width unit return type)

`chan` is the exception to the feature gate in this section: it is an ordinary typed handle, not an unchecked numeric representation, so a declaration such as `my chan $queue` is always accepted. `thread` and `shared` are also pointer-shaped handles, but they belong to the separate shared-memory domain and require `use feature 'brocken_shared_threads';`.

**`bool` vs `i1`:** `i1` is the raw one-bit integer, and storing a wider value in it masks to bit 0 (`my i1 $b = 24;` yields `0`, because `24 & 1` is `0`). `bool` is *logical*: a `bool` local that is assigned a value a one-bit slot cannot hold is instead **promoted to `Any`** for the whole function, so the value survives (`my bool $b = false; $b = $b || -26;` leaves `$b` holding `-26`, matching Perl). The compiler warns when it promotes. A `bool` that is only ever assigned genuine booleans -- comparisons, `!`/`not`, `true`/`false`, or the literals `0`/`1` -- stays an `i1`.

**Native types are advisory hints.** A native type name describes how a value is *stored* -- it buys speed by skipping the Fat Scalar -- not a promise about what the variable holds. A native local handed a value its kind cannot represent is **promoted to `Any`** for the whole function so the value survives, and the compiler warns; nothing is silently truncated. Kinds that are mutually representable never promote:

* an `int` or `float` destination accepts any integer, any float, or a `ptr`;
* a `ptr` destination accepts an `int`, another `ptr`, a `String`, or a class instance (a `ptr` holds a machine address, so `my ptr $p = 0;` is fine);
* a `bool` destination accepts only a genuine boolean (`bool`, `Bool`, or `i1`), so any wider integer, float, or reference promotes it.

Integers and floats interconvert at any width, so `my i8 $x = $some_i64;` and `my f64 $x = 5;` keep their slot. Narrow float-to-integer assignments convert through the full 64-bit integer result first and only then mask to the destination, so an out-of-range `f64 -> i32` follows the hardware `fptosi` result rather than a wrapped 32-bit conversion; `fptosi` truncates toward zero rather than rounding to nearest. Unsigned integer sources are zero-extended before an int-to-float conversion; for a `u64` source the compiler uses a `2**64` bias/select correction so values above `i64::MAX` keep the right floating-point value. A 128-bit integer is converted as `high * 2**64 + low`, with both words converted as unsigned magnitudes when their top bit is set and the high word kept signed for `i128`; tag-6 boxes use the same rule. A signed negative pair uses the algebraically equivalent `(high + 1) * 2**64 + (low - 2**64)` form so small negatives do not cancel to `0.0` (for example, unary negation promotes `u64 19` to `i128 -19`, which converts to `-19.0`). A float converted to `i128`/`u128` uses both words: the value is split at the `2**64` boundary, truncated toward zero, and recombined as `high * 2**64 + low` with the low word held as unsigned bits. Values outside the destination range saturate to its minimum or maximum, and NaN becomes zero. A literal is converted exactly from its IEEE fields before saturation, so `my u128 $x = 18446744073709551616.0;` keeps the full `2**64`.

`bool` promotion is decided from the assignment's **static type**, not its observed runtime value. Arithmetic, comparisons, negation, ternary expressions, and numeric conversions whose result type is known to be non-boolean promote the destination; a statically boolean RHS does not. Read results whose type is not statically known -- array elements, object fields, and calls -- keep the native `bool` slot and truncate to its low bit, so an unknown box holding `2` still stores `0`. Managed types (`Any`, `Int`, `String`, classes) are never promoted.

**Nullability:** Unboxed machine types **cannot be `undef`**. If uninitialized, they default to `0`, `0.0`, or `false`.

### 3.2 Managed Perl Containers (Fat Scalars)

Variables without an explicit type default to `Any`. Managed types are dynamically allocated on the thread-local Immix heap[^immix] and tracked via reference counting.[^rcgc]

* `Any` - Universal dynamic 16-byte Fat Scalar.
* `Int` - Boxed integer (`i64`).
* `Float` - Boxed float (`f64`).
* `Bool` - Boxed boolean.
* `String` - Managed pointer to UTF-8 length-prefixed, NUL-terminated bytes.
* `Class` - Managed heap object instance pointer.

**The Fat Scalar Layout (`Any`):**[^fatscalar]
```
Offset  Size  Field
0       2     Reference Count (u16, max 65535 pins the object)
2       1     GC Flags (u8: Bit 0=Suspect, Bit 1=Buffered, Bit 2=Leaf, Bits 3..4=Color)
3       1     Type Tag (u8: see Tag table below)
4       4     Auxiliary Data: Cached String Byte-Length or Class ID (u32)
8       8     Payload (u64 / f64 / ptr)
```

**Type Tags:**
- `0` = Undef / Null
- `1` = Int (narrow integers, `i1`..`i32`)
- `2` = Int (`i64`)
- `3` = Float (`f64`)
- `4` = Ptr (Boxed `String` or Class Instance)
- `5` = Dynamic Variant Container
- `6` = Int128 (`i128` / `u128`)
- `7` = List (Immutable / fixed list buffer)
- `8` = Hash (Open-addressing table)
- `9` = Array (Heap-promoted growable array)

**String vs. Class Disambiguation (Tag 4):**
For Tag 4, Offset 4 stores:
- **String:** The cached `u32` byte length of the string.
- **Class Instance:** A non-zero `u32` Class ID. Class instances place fields starting at Offset 8.

**Wide Scalar Boxes (Tag 6):** A tag-6 scalar is a 32-byte extension of the Fat Scalar: the standard 8-byte header is followed by the low word at `+8`, the high word at `+16`, and the allocation's size key at `+24`, which lets `bump_alloc` reclaim the slot from `free_big`. When a wide box is freed, `+16` is zeroed so array/hash allocators (which size their slabs by the field at `+16`) skip it; they do not need a tag check in their hot recycle loops. Bit 32 of the header is the signedness key (`0` = `i128`, `1` = `u128`); bits 24..31 still hold the type tag. An untyped `Any` local assigned an integer literal that does not fit in `i64` is promoted to a tag-6 box rather than truncated to its low word, so `my $x = 18446744073709551617;` prints its full value. Wide boxes are never placed on the 16-byte free list.

**Nullability:** Managed containers **default to `undef`** (Type Tag 0, Payload 0).

**String to Numeric Coercion:**
When a `String` (managed Fat Scalar or string literal) is assigned to or returned as an unboxed numeric type (`i64`, `f64`, etc.):
- The value does not evaluate to its memory pointer.
- The string is coerced numerically following Perl semantics: leading digits are parsed, and if the string contains non-numeric characters or has no digits, a runtime warning is emitted to `stderr` (`Argument "%s" isn't numeric in numeric conversion`) and non-numeric values yield `0` (or `0.0`).
- Raw machine pointers (`ptr`) created via `ptr_add`, syscalls, or `0` remain raw pointers and may be bitcast to `i64` without string inspection.

### 3.3 `undef` and `defined`

- **As a Value Literal:** `$var = undef;` resets a managed variable to the undefined state (Tag 0, Payload 0) and decrefs its previous value.
- **As a Mutator Builtin:**
  - `undef($var);` (Same as `$var = undef;`)
  - `undef(@arr);` (Empties array elements in-place)
  - `undef(%hash);` (Empties hash keys and values in-place)
- **The `defined` Builtin:** `if (defined $var)` checks if a managed container has Type Tag `!= 0`. For raw native types (`i64`, `f64`, `bool`), `defined` evaluates to compile-time constant `true`.

---

## 4. Operators, Strings & Truthiness

### 4.1 Truthiness Rules (Perl Semantics)

In Brocken, exactly four conditions evaluate to **false**:
1. `0` (Integer `0` or Float `0.0`)
2. `"0"` (String)
3. `""` (Empty string)
4. `undef` (Null pointer / Uninitialized managed variable)

All other values—including `0.5`, `-1`, `"00"`, `"false"`, and any object pointer—evaluate to **true**.
In conditionals (`if ($x)`), dynamic `Any` variables invoke the runtime helper `is_truthy(ptr)`.

### 4.2 Stringification

The `say()`, `print()`, and concatenation (`.`) operators automatically stringify values:
- `Int` and `i64` invoke `i64_to_str` / `u64_to_str`.
- `i128` and `u128` invoke `i128_to_str` / `u128_to_str`. These operate on the full 128-bit register pair, so values above `2**64` and below `-2**64` keep their magnitude. `i128_to_str` negates the minimum value in unsigned arithmetic to avoid an overflowing negation.
- A boxed `Any` selects at runtime: tag 3 goes through `unbox_f64`, tag 4 is the string pointer itself, tag 2 and narrower integer tags use `unbox_i64`, and tag 6 calls `i128_box_to_str`, which reads both payload words and honors the header's signedness bit.
- `Float` and `f64` invoke runtime `sprintf("%f")`.
- Native `bool`/`i1` slots stringify to `"1"` or `""` (the promoted `Any` form of `bool` keeps its full numeric text).
- Classes and Arrays stringify to `"ClassName=ptr:0x..."`.

`say` and `print` are variadic: every argument is stringified and the pieces are concatenated, so `say('a', 'b')` prints `ab`. A `String` argument is passed through unchanged. A bare `STDOUT` or `STDERR` handle may select the output stream (`print STDERR "oops";`); `STDIN` is rejected for output. Internally each handle is a 32-byte descriptor holding fd, mode flags, and a latched error word; `STDOUT` keeps the portable `puts` path while `STDERR` and file handles write through the descriptor's fd. Both retain Brocken's trailing newline.

On native targets `open(MODE, PATH)` returns an opaque descriptor stored in a native `ptr` local, and `print $fh`/`say $fh` write through it; `close($fh)` releases its fd. `MODE` is a compile-time literal (`r`, `r+`, `w`, `w+`, `a`, `a+`, `x`, `x+`) folded into POSIX/CRT open flags. `<$fh>`, `readline($fh)`, `<STDIN>`, and `<>` read one line (including its newline) as a String box, or return undef at EOF; `eof($fh)` reports true only after buffered bytes drain and a refill returns no data. Read-capable descriptors own a fixed 4 KiB raw read-ahead record outside the managed heap, with its pointer packed above the latched error byte; no new runtime helper or source-level `Handle` type is introduced. Named input builtins default to STDIN and yield to a user sub of the same name, while `<$fh>` is syntax. Wasm rejects file-backed handles and input handles until WASI `fd_read`/`fd_write` imports exist. Configurable buffering and text mode remain tracked under Brocken I/O in [`TODO.md`](../TODO.md).

The string comparison operators `eq`, `ne`, `lt`, `gt`, `le`, `ge`, and `cmp` stringify both operands and compare the bytes with the runtime helper `str_cmp` (unsigned order, so a proper prefix sorts first and a null `String` compares equal to `""`); `cmp` yields `-1`, `0`, or `1`.

The compatibility match operators `=~` and `!~` accept a compile-time literal `m/PATTERN/[imsx]`, a direct `qr//` value, or a scalar holding a `qr//` descriptor on the right. The left operand is stringified by the same path as the string comparisons, so the result is `Bool`. Plain patterns and edge anchors use the existing `str_index`, `str_rindex_end`, `str_len`, and `str_cmp` helpers: `^P` searches from offset zero, `P$` checks a rightmost match against the end, and `^P$` compares the whole string. Quantifiers, dot, character classes, alternation, and capturing `(...)` or non-capturing `(?:...)` groups compile into a printable byte program interpreted by the single `regex_match` helper. Capture groups emit `G` open/close records and quantified groups emit `C` clear records with a nine-bit capture mask that reset their captures per iteration; the helper keeps working offsets separate from committed offsets and writes the latter only after an overall match succeeds, so failed backtracking and a failed match never disturb the match variables. Modifiers are canonicalized to `imsx`: `/i` folds ASCII case in literals and classes, `/m` lets edge anchors match around embedded newlines, `/s` lets dot match newline, and `/x` ignores unescaped whitespace and `#` comments outside character classes. `$1`..`$9`, `$&`, ``$` ``, `$'`, and `$+` read the committed match record through one `match_var` helper and are empty strings before the first match; `$+` names the highest-numbered group that participated. At most nine captures are accepted. Delimiters may be paired or repeated as in Perl's quote-like operators; an escaped metacharacter or delimiter stands for its literal byte, including escaped anchors. Interior or repeated anchors, string-pattern interpolation, group modifiers, and more than nine captures remain explicit compile errors.

`qr/PATTERN/[imsx]` compiles the same literal byte program into an immutable descriptor pointer. It may be used directly on the right of `=~`/`!~` or stored in a native `ptr` scalar and reused. A descriptor boxed in an untyped `Any` scalar is unwrapped before matching, so a plain scalar can hold it too when its value provably came from `qr//`. A copied or later-assigned descriptor keeps that provenance; an ordinary string or other unknown dynamic value is a compile-time error rather than a silent non-match. The runtime helper still validates the descriptor magic as a backstop. A compiled matcher unpacks the descriptor and delegates to `regex_match`, so captures and match variables work at every use. The same descriptor may be named by a simple `$name` on the pattern side of `s///`. Pattern interpolation remains unsupported until runtime regex compilation exists.

Non-global `s/PATTERN/REPLACEMENT/` binds with `=~` to a scalar `String` or untyped variable. `PATTERN` is either a compile-time literal using the same paired or repeated delimiters as `m//`, or a simple stored `$name` holding a `qr//` descriptor in a native `ptr` or untyped `Any` scalar. The replacement stays a compile-time literal; unescaped `$` and `@` in it are rejected, while `\$` and `\@` stand for those literal bytes. A literal pattern reuses the byte program and hidden match record through `regex_substitute`; a stored descriptor uses `regex_substitute_compiled`, which unpacks the same program, anchors, entry, and modifier bits through `regex_match_compiled`. In both cases `$1`..`$9`, `$&`, ``$` ``, `$'`, and `$+` describe the original subject; the target is rewritten only when the match succeeds. A failed substitution leaves the target and the previous match variables unchanged. `!~`, non-scalar targets, string-pattern interpolation, modifiers on a stored pattern name, numeric pattern variables, `/g`, `/e`, NUL bytes in the replacement, and numeric typed targets are explicit compile errors.

### 4.3 String Interpolation (Strict)

Inside double quotes (`"..."`):
1. **Scalars interpolate:** `say("Hello, $name!");`
2. **Disambiguated Scalars:** `say("Total: ${count}kg");`
3. **Container Elements interpolate:** `say("Item: $arr[0]");` and `say("Value: $map{key}");`
4. **Method calls DO NOT interpolate:**
   ```perl
   say("Point: (" . $pt->x . ")"); # Correct concatenation
   ```

### 4.4 Auto-Increment (`++`) and Decrement (`--`)

- Applied to numbers, steps values in place.
- Applied to a `String` (ptr), invokes `str_inc_bytes` (magical ASCII alphanumeric carry) or `str_dec_bytes` (numeric decrement).
- Applied to an `Any` slot, invokes `inc_slot` / `dec_slot` to manage reference counting and box allocation.

### 4.5 Ranges (`..`)

The range operator in a `for` loop header lowers to a **zero-allocation induction loop**:
```perl
for my $i (0 .. 1000) { ... }
```

### 4.6 Binary and Compound Assignment Operators

Compound assignments (`+=`, `-=`, `*=`, etc.) lower to `$target = $target OP $expr`.

**128-bit mixed signedness:** There is no bidirectional rank promotion for `i128`/`u128`. The comparison predicate is
chosen from the **left operand's** type: `i128` comparisons are signed, `u128` comparisons are unsigned, and the right
operand is reinterpreted at that width. Thus `my u128 $a = 5; my i128 $b = -82; say($a < $b);` prints `1`, because the
left operand makes the comparison unsigned and `-82` is read as `2**128 - 82`. Reversing the operands makes the
comparison signed and prints `0`. The fuzzer oracle uses the same rule. Division and remainder follow a related rule:
the wider operand decides the operation's signedness (the left operand on a tie), and the narrower operand is extended
to that width first. Thus `my u64 $u = 5; my i128 $i = -3; say($u / $i);` prints `-1` because the wider signed
`i128` makes the division signed, while `my i64 $i = -5; my u128 $u = 3; say($i / $u);` divides the sign-extended `-5`
as unsigned and prints a huge positive quotient.

**Shift counts:** `<<` and `>>` keep the left operand's width and signedness; the right operand is converted to a signed `i64` count and does not participate in width promotion. A count in `[0, width)` shifts normally (`>>` is arithmetic for signed left operands and logical for unsigned ones). A negative count or a count at least as large as the left width is out of range: `<<` and unsigned `>>` yield `0`, while signed `>>` sign-fills, yielding `-1` for a negative left operand and `0` otherwise. The low-level `Brocken::shl` and `Brocken::shr` intrinsics follow the same rule (`Brocken::shr` is always logical), so runtime helpers cannot accidentally inherit the hardware's masked count. This is deterministic on every backend and is what the fuzzer oracle computes.

#### Defined-or, Logical-or, and Logical-and (`//`, `||`, `&&`)

- `//` yields its left operand when **defined** (non-null for pointers and `Any` boxes) and its right operand otherwise.
- `||` yields its left operand when **true** and its right operand otherwise.
- `&&` yields its left operand when **false** and its right operand otherwise.
- `//=` assigns only if the destination is **undefined** (null). Degrades to `=` on native types.
- `||=` assigns if the destination evaluates to **false** via `is_truthy(ptr)`.

**Evaluation Semantics:**
`//`, `||`, and `&&` all **short-circuit**: the right operand is not evaluated when the left already decides the result, so `false && $x` and `$x || $y` never read the side they do not need (a division by zero in the skipped operand is harmless).

`||` and `&&` follow Perl's *value* semantics, not a boolean one: the expression yields whichever operand decides it. So `0 || -26` is `-26`, `3 && 4` is `4`, and `$b = false; $b || -26;` leaves `$b` holding `-26`. Truthiness is Perl's (§4.1) -- an integer is true when non-zero, a float when non-zero (not when it truncates), and a box through `is_truthy(ptr)`. The result type unifies the two operands: the widest integer type of the two (at least `i64`, unsigned when either operand is unsigned) when both are integers, `f64` when either is a float, `ptr` when both are pointers, and a box otherwise. This is what lets a native `bool` (or any advisory native slot) that receives a `||`/`&&` result be promoted to `Any` rather than truncated (see §3.1). The conditional operator `?:` uses the same value semantics and result unification; it never narrows a selected arm to the other arm's type. Two arms of the same float width keep that width (an `f32`/`f32` select stays `f32`), since the IR has no float widening or narrowing.

---

## 5. References & Postfix Syntax

```perl
# References
my $scalar_ref = \"Hello";
my @arr = (10, 20, 30);
my $arr_ref = \@arr;

# Hash Literals use parentheses and fat commas:
my %config = (host => "localhost", port => 8080);
my $hash_ref = \(host => "localhost", port => 8080);

# Anonymous list and code references:
my $list_ref = \(10, 20, 30);
my $code_ref = \(sub { return 7; });
$code_ref->();

# Element Access
say( $arr[0] );
say( $config{"host"} );
```

A reference is a raw pointer: the shape of the pointee is compile-time metadata, not a runtime tag. Postfix dereference
reads that metadata with `->$*`, `->@*`, `->%*`, `->@[...]`, and `->@{...}`; `$r->[i]` and `$r->{"key"}` are the
arrow-element spellings of the same paths. A sub or method that postdereferences a reference parameter must declare the
shape with a trailing annotation, so the callee knows how to interpret the pointer and every call site can validate the
argument:

```perl
sub read_i64(ptr $r :ref_scalar(i64)) :returns(i64) { return $r->$*; }
sub sum_growable(ptr $r :ref_array(i64)) :returns(i64) { my $n = 0; for my $v ($r->@*) { $n += $v; } return $n; }
sub read_fixed(ptr $r :ref_array(i64, 3)) :returns(i64) { return $r->@[2]; }
sub read_key(ptr $r :ref_hash) :returns(i64) { return $r->{"key"}; }
```

`:ref_scalar(T)` names the pointee type, `:ref_array(T[,N])` names the element type and optionally a fixed element count
(omitting `N` declares a growable array), and `:ref_hash` declares a hash-table reference. Annotations may be written on
`ptr` or `Any` parameters; an annotated `Any` still travels as a raw pointer. The ABI is unchanged -- only a pointer is
passed -- and metadata follows a copy of the reference into another `$` variable.

`\(1,2,3)` materializes a growable `Any` array and returns a reference to its first element; `\(sub {...})` stores the
closure in a scalar cell. A code reference recovers the closure with `->$*` and calls it through `$r->()`, the same
indirect-call path a closure-valued `$c()` uses. Code references need a native target: the Wasm backend has no
`call_indirect`.

---

## 6. Containers & Built-in Functions

### 6.1 Arrays

Arrays are declared with explicit types:
```perl
my [i64; 10] @fixed;   # Stack-allocated array of 10 elements
my [i64] @growable;     # Heap-promoted growable array (Tag 9)
```

A bare `@arr` is its element count in scalar context (`my $n = @arr;`, `@_`) and its elements in list context (a `for`
iterable, an argument list). A constant-sized stack array folds to a constant count; a growable array reads the count
field of its tag-9 header at runtime.

**Array Builtins:**
- `push @arr, $val` (Appends, returns new length)
- `pop @arr` (Removes and returns last element)
- `shift @arr` (Removes and returns first element)
- `unshift @arr, $val` (Prepends, returns new length)
- `splice @arr, $offset, $length, @list` (Removes `$length` elements from `$offset` and replaces them with the list, returning the last removed element; `$length` is optional and defaults to "to the end", a negative `$offset` counts from the end, and a negative `$length` leaves that many elements at the end)

`push`, `pop`, `shift` and `unshift` work on both `i64` and managed (`Any`) element arrays; for an `Any` array the array
owns a reference to each stored box, so `push`/`unshift` take one and `pop`/`shift` hand the removed box's reference to
the caller. `splice` is `i64`-only for now.

- `@arr[LIST]` - An array slice: in list context it returns a Tag 7 List of the selected elements, in subscript order (not array order); in scalar context it is the slice's last element. `LIST` is a comma list of indices (`@arr[3, 0]`), a `from .. to` range (`@arr[1..3]`), or a single local array of indices (`@arr[@idx]`). A lone ordinary index (`@arr[3]`, `@arr[$i]`) is still plain element access. Assignment `@arr[LIST] = @values` stores each value into its subscript; a subscript past the end of the values is set to `undef`, and an extra value is ignored. The right side is read in full before any store, so `@arr[0,1] = @arr[1,0]` swaps. Only plain `=` is a slice store. A range must fold to constant integer bounds.

**Tag 9 Array Layout (Heap):**
```
Offset  Size  Field
0       8     Header (RC: u16, Flags: u8, Tag: 9)
8       8     Element Count N (i64)
16      8     Capacity bytes (capacity * elem_size, >= N * elem_size)
24      ...   Element array data
```
The capacity field is the block's true allocation size and the size key the runtime's free list matches on; `push`, `unshift` and `splice` grow it geometrically (doubling), so a run of appends is amortized O(1) rather than reallocating the block every time.

### 6.2 Hashes (O(1) Linear Probing)

Hashes in `core.brocken` use open addressing with linear probing and power-of-two capacities.[^hashing]
- Keys are borrowed NUL-terminated strings. Values take refcount ownership (`incref`).
- Displaced values are automatically `decref`d. Table release recursively decrefs all values.

**Tag 8 Hash Layout:**
```
Offset  Size  Field
0       8     Header (RC: u16, Flags: u8, Tag: 8)
8       8     Live Entry Count (i64)
16      8     Bucket Area Size in Bytes (capacity * 32)
24      8     Tombstone Count (i64)
32      8     Insertion-Order Head Bucket Index (i64, -1 if empty)
40      8     Insertion-Order Tail Bucket Index (i64, -1 if empty)
48      8     `each` Cursor Bucket Index (i64, -1 = start from the head, -2 = exhausted)
56      ...   Buckets Array (capacity * 32 bytes)
```

**Bucket Geometry (32 bytes):**
```
Offset  Size  Field
0       8     Key Pointer (ptr; 0 = empty, 1 = tombstone)
8       8     Value Pointer (ptr / i64)
16      8     Prev Bucket Index in Insertion Order (i64)
24      8     Next Bucket Index in Insertion Order (i64)
```

**Hash Builtins:**
- `keys %hash` - Returns a Tag 7 List of string keys in insertion order.
- `values %hash` - Returns a Tag 7 List of values in insertion order.
- `exists $hash{"key"}` - Returns boolean `i1`.
- `delete $hash{"key"}` - Removes entry and transfers value ownership to caller.
- `@hash{@keys}` - A hash slice: returns a Tag 7 List of the values for `@keys`, in the keys' order. A key the hash does not hold yields `undef`. The keys are a comma list (`@h{"a", "b"}`) or a single local array (`@h{@keys}`). Assignment `@hash{@keys} = @values` stores each value under its key; a key past the end of the values is set to `undef`, and an extra value is ignored.
- `each %hash` - Returns the next `(key, value)` pair in insertion order as a Tag 7 List of two boxes, or an empty list once the walk has passed the last entry. A per-table cursor remembers the position; the walk restarts from the head after it is exhausted, and `keys`/`values` reset it. The idiomatic loop is `for my ($k, $v) (each %h) { ... }`.

**Hash Assignment:** A whole-hash assignment is a copy, never an alias.
- `%h = %g` copies every entry of `%g` into a fresh table; afterwards `%h` and `%g` are independent.
- `%h = (%a, %b, key => value, ...)` merges the named sources (hash variables or literals), in order, into a fresh table that replaces the old contents. A later source overwrites a duplicate key's value while the key keeps the position of its first insertion. A source may be `%h` itself.

### 6.3 Context Introspection (`want`)

Subroutines query calling context via `want`:
```perl
if (want('list'))   { return (1, 2, 3); }
if (want('scalar')) { return 42; }
if (want('void'))   { return; }
```
Functions receive a hidden `%__want` argument (0 = void, 1 = scalar, 2 = list). A position that consumes a list tells the call sitting directly in it `want('list')`: the iterable of a `for`/`foreach` loop, and every element of an argument list, since Perl evaluates arguments in list context. The override is scoped to that call; an operator between the list and a nested call imposes its own scalar context.

### 6.4 The `builtin::` Namespace

| Builtin | Semantics |
|---|---|
| `builtin::true()` / `builtin::false()` | Emits constant `i1` (`1` / `0`). |
| `builtin::is_tainted(EXPR)` | Evaluates for side effects; returns `false`. |
| `builtin::weaken($v)` / `unweaken($v)` | Modifies variable ownership tracking. |
| `builtin::is_weak($v)` | Compile-time check if `$v` is `:weak`. |
| `builtin::is_bool($v)` | Checks for native `i1`/`bool` or boxed Tag 1. |
| `builtin::created_as_string($v)` | Checks for string provenance (Tag 4, Class ID 0). |
| `builtin::created_as_number($v)` | Checks for numeric provenance (Tag 1, 2, 3, or 6). |
| `builtin::stringify($v)` | Renders `$v` as a `String` pointer. |
| `builtin::numify($v)` | Converts `$v` to `f64`. |
| `builtin::refaddr($v)` | Yields address of container/pointer as `u64`. |
| `builtin::reftype($v)` | Returns `"SCALAR"`, `"ARRAY"`, `"HASH"`, or `"OBJECT"`. |
| `builtin::blessed($v)` | Returns class name string, or `undef`. |
| `builtin::ceil($v)` / `floor($v)` | Rounds `$v` to `i64` via SSA instructions. |
| `builtin::inf(SIGN)` / `nan()` | Returns IEEE 754 infinity or NaN as `f64`. |
| `builtin::trim($v)` | Strips leading/trailing ASCII whitespace. |
| `builtin::indexed(@arr)` | Unrolls array into flat `(index, value)` lists. |
| `builtin::caller([FRAME])` / `caller([FRAME])` | Perl-style frame introspection (see below); the unqualified spelling requires parentheses. |
| `builtin::backtrace([SKIP[, MAX]])` | Returns a flat tag-7 list, five fields per non-runtime frame. |
| `builtin::backtrace_string([SKIP[, MAX]])` | Returns the same frames in `rt_print_backtrace`'s text format. |

`caller(FRAME)` is context-sensitive, as in Perl. In scalar context it returns the package name of the frame's caller, or
`undef` when the frame does not exist. In list context it returns all eleven documented fields as a fixed-width list:
`($package, $filename, $line, $subroutine, $hasargs, $wantarray, $evaltext, $is_require, $hints, $bitmask, $hinthash)`.
Frame 0 is the current subroutine: field 3 names that subroutine and fields 0-2 describe where it was called from.
Runtime frames are skipped when numbering. Brocken has no string `eval`, `require`, lexical hint, or per-frame
`wantarray` metadata, so fields 4 through 10 are present but `undef`; an out-of-range frame yields an empty result.

`builtin::backtrace()` returns subroutine, package, file, line, and column for each frame, innermost first, as five
consecutive elements per frame. `builtin::backtrace_string()` renders the same frames as `Stack trace:\n` followed by
`  at SUB (FILE line N, col M)\n` lines, exactly like the runtime's own backtrace printer. Both accept an optional
frame `SKIP` and a `MAX` capped at 64. Native frame pointers, function symbols, and line tables back these helpers; on
Wasm the frame helpers degrade to `undef`/empty results. Source-level `warn` and `die` keep their existing messages and
do not append a location suffix. Inside a shared-memory worker, runtime and compiler-emitted diagnostics prefix their
first line with `[thread ID] `; the main thread, isolates, and single-thread programs keep byte-identical text.

---

## 7. Subroutines, Attributes & Signatures

### 7.1 Signatures & Calling Conventions

A sub or method can return a typed tuple with `:returns(A, B, ...)`. The callee writes each value into a hidden caller-stack slot and returns `void`; the ABI needs no multi-register return convention. A tuple-returning call is a list expression: in list context it materializes a tag-7 list, so `my (i64 $a, i64 $b) = pair();` unpacks the values. Using a tuple call in scalar context is a compile error. Anonymous subs keep the uniform boxed closure ABI and do not declare tuple returns.

```perl
sub pair(i64 $x) :returns(i64, bool) {
    return ($x + 1, $x > 0);
}
my (i64 $n, bool $ok) = pair(2);
```

**Hidden Parameters:**
- Free functions receive `%__heap_base` (`ptr`) and `%__want` (`i64`).
- Methods receive `%__heap_base` (`ptr`), `%__want` (`i64`), and `%self` (`ptr`).
- A capturing closure additionally receives `%__env` (`ptr`), and a variadic sub or method (see below) receives
  `%__args` (`ptr`), a growable array of its boxed arguments. Each is appended after the parameters listed above.
- A tuple-returning callable receives one hidden `%__ret0..N` (`ptr`) result slot per returned value. These are appended
  **after** every hidden and user parameter, so all other parameter positions stay stable.
- An `:affix` foreign declaration receives **none** of these hidden parameters; its signature is the foreign ABI exactly.

**Forward Prototypes:**
```perl
sub calculate(i64 $x) :returns(i64);
```

**Foreign Functions (Affix style):**
A prototype carrying `:affix` binds a typed signature to a foreign symbol. The library is `libc()`, `libm()`, or a
string literal DLL name on PE; the symbol defaults to the sub name and may be renamed with a second string or identifier.
The return type and every parameter type are explicit, so pointer arguments are unboxed at the call site and floating-point
ABIs are preserved. `Brocken::libc(...)` has been removed. On Wasm there is no CRT routing: calls to `libc()`/`libm()`
declarations fold to a zero value so the runtime's managed-arena fallbacks continue to work; importing native symbols into
a Wasm module is not supported yet.

```perl
sub abs(i64 $value) :returns(i64) :affix(libc());
sub absolute(i64 $value) :returns(i64) :affix(libc(), 'abs');
sub pow(f64 $base, f64 $exp) :returns(f64) :affix(libm(), 'pow');
```

**Optional Parentheses:**
A call to a known sub may omit its parentheses. The name is a list operator followed by a comma-separated argument
list that runs to the end of the statement (or the enclosing delimiter):
```perl
sub render2(String $name) :returns(String) { return 'Hi, ' . $name; }
say render2 'Alex';          # same as say( render2('Alex') )
```
A comma immediately after the name ends its (empty) argument list, so `say render, render2 'Alex'` is
`say( render(), render2('Alex') )`. The argument list is syntactic, not inferred from the signature: `render 'Test'` on a
zero-parameter sub is an ordinary arity error. A type keyword may be a sub name (`sub i64() { ... }`) and follows the
same rules.

A known sub followed by `[...]` uses Perl's bracketed array-reference call form: `Mutex[i64]` is `Mutex([i64()])`, and
`RwLock[Array[i64]]` nests the same way. The brackets are an anonymous arrayref argument rather than a subscript on
the bareword; the callee decides what the argument means, so no type syntax is added to the parser. A known sub name
stays a bareword before `(`, `->`, `{`/`}`, and `=>`; a `]` ends a bracketed argument list and makes a known sub a
zero-argument call, as with `i64` inside `Mutex[i64]`. `say`/`print` may likewise drop their parentheses and take a
bare list.

**Parameter Defaults:**
```perl
sub connect(String $host, i64 $port = 8080) { ... }
```

**Named Parameters:**
A parameter prefixed with `:` is a *named parameter*. A call site may fill it with a trailing fat-comma pair instead of
by position; the pair's key is the parameter name. Positional arguments still fill the leading parameters in order, so a
named parameter may also be supplied positionally, and a named parameter must follow the positional ones:
```perl
sub configure(String $host, :i64 $port = 8080) :returns(i64) { ... }

configure('localhost');                 # $port takes its default
configure('localhost', 9000);           # $port = 9000, positionally
configure('localhost', port => 9000);   # $port = 9000, by name
```
An omitted named parameter takes its default. Naming a parameter the signature does not declare, or one already
supplied positionally, is a compile error, as is a required parameter left unfilled. Named parameters are supported in
`sub` and `method` signatures; an anonymous sub rejects them, because an indirect call has no signature to match names
against.

**Variadic Subs (`@_`):**
A `sub`/`method` written *without* a parameter list (`sub f { ... }`, `method f { ... }`) is variadic: it accepts any
number of arguments, which are boxed into one growable `Any` array bound to `@_`. The array travels as the hidden
`%__args` parameter and the callee owns it, releasing each element and then the array at scope exit. A bare `shift`
or `pop` acts on `@_`, and `push`/`unshift` grow it:
```perl
sub first { return $_[0]; }        # any number of arguments, indexed by position
sub take { return shift; }         # a bare shift takes the first argument
```
A declared parameter list keeps its fixed arity and does not expose `@_`: `sub f() {}` takes no arguments, and
`sub f($x) {}` takes exactly one. Reading `@_` in either is a compile error, as is an implicit `shift` outside a
variadic sub.

### 7.2 Variable & Field Attributes

- `:weak` - Disables refcount ownership on variables/fields, breaking reference cycles.
- `:param` - Generates constructor arguments for fields: `Class->new(field => $val)`.
- `:reader` - Generates getter accessor methods: `$obj->field()`.
- `:writer` - Generates mutators returning `$self`: `$obj->set_field($val)`.
- `:accessor` - Combines `:reader` and `:writer`.

Accessor names strip **exactly one leading underscore** (`field $_id :reader;` generates `$obj->id()`).

---

## 8. Object-Oriented Programming (Classes)

```perl
class DatabaseConnection {
    field ptr  $handle   :param :reader;
    field bool $is_open  = true;

    ADJUST {
        if (Brocken::ptr_cmp_eq($handle, 0)) {
            die "Invalid database handle";
        }
    }

    method query(String $sql) :returns(ptr) {
        die "Connection is closed" unless $is_open;
        return Brocken::syscall_by_name("query", $handle, $sql);
    }

    DESTROY {
        if ($is_open) {
            Brocken::syscall_by_name("close", $handle);
            $is_open = false;
        }
    }
}
```

### 8.1 Destructor (`DESTROY`) & Field Teardown Semantics

1. **Release Site:** When an instance's refcount reaches zero via `decref_obj`, execution routes to `Class::__destroy`.
2. **Object Resurrection:** Inside `DESTROY`, storing `$self` increments its refcount. If `RC > 0` after `DESTROY`, teardown is aborted and the object survives.
3. **LIFO Field Teardown:** If `RC == 0`, fields are decref'd in **LIFO** (reverse declaration) order before the memory slab is recycled via `free_obj`.

### 8.2 Roles (Compile-Time Flattening)

A role is a reusable fragment of fields, methods, and method requirements. It is declared like a class but is not a
type and cannot be instantiated. A class composes one or more roles with `adjoin RoleName;`; roles may also adjoin
other roles.

```perl
role Printable {
    field i64 $width :param :reader;
    requires describe() :returns(ptr);

    method render() :returns(ptr) {
        return $self->describe();
    }
}

class Report {
    adjoin Printable;
    method describe() :returns(ptr) { return "report"; }
}
```

Before layout or code generation, the lowerer appends each role's fields and methods to the consuming class in
deterministic order: class-local members first, then each adjoined role's own members, then that role's adjoined
roles. A shared base role is copied once. No `Role::` functions, class IDs, struct layouts, or GC dispatch entries
are emitted, so dispatch stays zero-cost and static.

`requires NAME;` asserts that the class supplies a method of that name. An optional signature, as in
`requires compare(Any $other) :returns(i64);`, also checks arity, parameter types, and return type. Requirements may
be satisfied by explicit methods, inherited methods, or generated readers and writers. Duplicate field names,
duplicate method names, conflicting generated accessor names, a role field shadowing an inherited field, an unknown
role, or a role cycle are compile-time errors. Role bodies may not contain anonymous subs or `state` declarations,
because a role's AST is shared between every class that adjoins it. For the same reason, a role and its consuming
class (or parent role) must be declared in the same package.

---

## 9. Control Flow & Error Handling

### 9.1 Control Flow Statements

- `if`, `elsif`, `else`, `unless`
- `while`, `for`, `foreach`
- `last`, `next`
- Postfix modifiers: `return $x if $cond;`

Simple statements end with `;`. As in Perl, the `;` is optional on the **last** statement of a block: a statement whose next token is a closing `}` (or the end of the file) may drop its terminator. A statement in the middle of a block still needs it, because without the `;` the parser cannot tell where one statement ends and the next begins (`my $x = 1 return $x` is an error). This applies to `return`, assignment, `say`/`print`, `last`/`next`, and postfix modifiers; compound statements never required a `;`. `my` and `state` declarations currently require a terminator, and accepting postfix modifiers on declarations is tracked in [`TODO.md`](../TODO.md).

```perl
sub render() { return 'blah' }   # no `;` before the closing brace
```

### 9.2 Exceptions (`try / catch / finally`)

On x86-64 ELF and PE, exceptions use zero-cost table-driven unwinding; other native targets and WebAssembly use landing pads backed by an SJLJ (`setjmp`/`longjmp`) handler chain on the ICB (`ICB::EXCEPTION_HANDLER_STACK`):

```perl
try {
    die "Fatal error";
}
catch ($err) {
    warn("Recovered: $err");
}
finally {
    say("Cleanup complete");
}
```

The thrown value is carried as a boxed `Any`, so `catch ($err)` binds a dynamic value: an integer `throw` unboxes back to its number, and the message from `die` (or a `throw` of a string) reads back as that string.

### 9.3 Process & Diagnostic Builtins

- `exit($code = 0)`: Flushes stdio and terminates via kernel exit.
- `warn(@msgs)`: Writes formatted text to `stderr` (FD 2).
- `die(@msgs)`: Formats error and raises an exception (exits with 255 if uncaught).

---

## 10. Memory Model: Reference Counting & Immix

### 10.1 The Caller-Borrows Contract

- Callers pass references without incrementing refcounts.
- Callees borrow arguments and must not decrement them on exit.
- Returning a field promotes it to an **owned** reference (`incref` on return).

The Katsuro middle end now infers the corresponding ownership facts from lowered IR: borrowed parameters are recorded on the module, redundant return-affine `incref`/`decref` pairs on the same lexical slot are cancelled, and a terminal use of a local transfers its existing reference to the caller instead of incrementing and immediately releasing it.

### 10.2 Immix Bump Allocator, Compaction & Large Object Space

Heap memory is divided into 32 KiB blocks containing 256-byte lines.[^immix]

- **Block Layout (32 KiB):**
  - `[block + 0..31]`: 256-bit line state bitmap (2 bits per line: `0`=Free, `1`=Live, `2`=Pinned).
  - Line 0: bytes `32..255` usable (224 bytes).
  - Lines 1..126: 256 bytes usable each.
  - Line 127: bytes `32512..32751` usable (240 bytes).
  - `[block + 32752..32759]`: `live_count` (`i64`).
  - `[block + 32760..32767]`: `next_free` (`i64`).
- **Two-Bit Line States:** Each line tracks whether it is *Free*, *Live*, or *Pinned*. Multi-line spans and evacuated objects mark all lines they occupy as *Pinned* (state `2`) to prevent line-level reuse during sweep cycles.
- **Opportunistic Line Compaction:** Fragmented blocks with sparse live counts can evacuate surviving live objects to contiguous free lines via `evacuate_obj`, freeing entire blocks for recycling into `free_blocks`.
- **Large Object Space (LOS):** Allocations $\ge 4\text{ KiB}$ bypass the 32 KiB tiled Immix grid and are allocated out-of-line in Large Object Space (LOS) bumping downward from the ceiling of the arena via `ICB::los_head` (or via OS virtual memory mappings). The runtime helper `block_of($hb, $addr)` inspects `ICB::los_head` and the arena boundary to distinguish Immix blocks from LOS memory, bypassing block metadata and live-count operations for large objects.
- **Segregated Free Lists:**
  - `ICB::free16_head` (offset 48): Recycles 16-byte Fat Scalars.
  - `ICB::free_big_head` (offset 144): Recycles variable-sized Tag 8 and Tag 9 slabs.

### 10.3 Cycle Collection (Bacon & Rajan Trial Deletion)

Cyclic references are collected via Bacon & Rajan trial deletion.[^trialdeletion]
- `decref` and `decref_obj` enqueue non-leaf objects with $RC > 0$ onto the suspect buffer.
- `maybe_gc_drain` automatically triggers `gc_drain` when `suspect_count >= 256`.
- `suspect_count` is set to `-1` during drains to prevent recursive re-entry.
- Four-phase drain: MarkGray, ScanBlack, Destroy, and Collect.

---

## 11. Concurrency: Isolates, Fibers, Threads, and Channels

### 11.0 Model Contract

Brocken keeps three concurrency domains distinct. The compiler and runtime enforce the boundaries; a handle from one domain is not implicitly valid in another.

| Domain | Execution owner | Heap and metadata | Teardown | Explicit handoff |
|---|---|---|---|---|
| Isolate | One OS thread with a private pinned ICB | Private Immix heap; reference counting needs no allocator lock | `isolate_join` waits and reclaims the private arena | Named capture-free worker, or inline worker whose named lexicals are passed explicitly as up to five narrow integer or typed `chan` arguments |
| Fiber | The OS thread that created it; never migrates | Uses its owner's heap and ICB; owns only a 64 KiB stack and FCB | Explicit `fiber_call`/`fiber_yield`/`fiber_await`; a hidden managed record frees the stack/FCB block when unreachable | One boxed `Any` payload per transfer, plus the target handle for `fiber_await` |
| Thread | One OS thread with a private ICB view of process-owned state | Process shared heap under `use feature 'brocken_shared_threads';` and the fine-grained `CAP_THREAD_CREATE`/`CAP_SHARED_MEMORY` gates | `thread_join` reaps the worker record; `thread_detach` releases it without waiting | Named worker or inline worker with explicit narrow integer or typed `shared` captures only; ordinary isolate-local `ptr`/`Any` values are rejected |

Isolates remain the default because private heaps keep the ordinary reference-counting paths lock-free. A fiber is a thread-local execution context, not a second heap domain: it borrows its owner's ICB and heap and cannot cross a thread boundary. A shared-memory thread is the explicitly gated second domain for workloads that need shared memory; it does not convert an isolate heap into a shared heap, and an isolate does not inherit any shared capability bit automatically.

The v1 non-goals are part of this contract:

- **No implicit variable cloning.** Isolate, fiber, and thread entry bodies are static. Fibers stay capture-free and parameterless. An isolate or thread inline worker may name a lexical only when that same lexical is also passed explicitly as a boundary-safe typed argument; there is no implicit environment, clone, or shared-cell promotion. Values cross a boundary only through those explicit arguments, typed channel/shared handles, or the single fiber handoff payload.
- **No automatic shared state.** Managed objects stay in the heap that created them unless they are explicitly allocated or published through the gated shared model. Ordinary `ptr`/`Any` values cannot cross a `thread_create` boundary, and shared channels carry immediate scalars only.
- **No implicit exception rethrow at `join`.** `isolate_join` and `thread_join` return raw result/status words; `thread_join_result` returns an explicit `(Any $value, Any $exception)` pair whose exception slot is null on success. No exception crosses a thread boundary implicitly: a checked join never sets `$@` or resumes the worker's unwind, scalar join and detach drop any unconsumed exception box, and detach suppresses the worker's exit status entirely. Fiber completion likewise carries a value rather than exception cargo, and ordinary `throw`/unwind stays in the current fiber.
- **No migrating suspended fiber stacks.** An FCB and its 64 KiB stack stay on the thread that created them. `eg/work_stealing.bkn` may steal queued job descriptors, but each worker creates and runs its own fibers.
- **No ambient scheduler or policy.** The fiber intrinsics stop at creation, explicit transfer, yield, and completion. Timers, cancellation tokens, nurseries, I/O integration, and generic `Future`/`Monitor` objects are policies for Brocken source or an embedder, not native ABI promises.

### 11.1 Isolates (OS Threads)

An Isolate is a share-nothing OS thread with an independent Immix heap and Isolate Control Block (ICB) pinned to a hardware register (`r14` on x86_64, `x28` on ARM64, `s11` on RISCV64).[^isolate]

#### 11.1.1 Public isolate API

Native targets expose two `Brocken::*` intrinsics. Wasm rejects them with an explicit diagnostic because it has no OS-thread or private-heap primitive.

| Intrinsic | Result | Behavior |
|---|---|---|
| `Brocken::isolate_create(worker, ...)` | Opaque `i64` handle | Starts a statically named sub (bare name or string literal) or an inline `sub { ... }` on a new OS thread with its own ICB and arena. Up to five 64-bit-or-narrow integer or typed `chan` arguments are forwarded; an inline body names its captures as those arguments, and the worker must return an i64-compatible integer scalar. |
| `Brocken::isolate_join($handle)` | Raw `i64` | Waits for the isolate, reclaims its private heap, and returns the worker's single result word. Pointers into that heap dangle after the join. |

The lowerer synthesizes a static wrapper so a source-level worker keeps its ordinary hidden `%__heap_base`/`%__want` ABI: the isolate ICB becomes the heap base, the wanted context is scalar, and the configured fuel, memory limit, and capability mask are seeded into the private ICB before the worker's own entry checks run. The wrapper forwards its own parameters, so variables and channel handles created in the parent reach the worker as the same bits rather than as undefined parent-block values. On Windows the join result is an OS thread exit code and therefore carries only 32 bits; treat it as a status word, not a full-width pointer.

An inline worker body has no parameter list and no private closure environment. Every scalar lexical it reads must also appear as a trailing argument, in the same order, and each such argument must be a simple scalar variable naming a free lexical whose source type is a narrow integer or a typed `chan` handle; a missing, non-variable, unused, repeated, or non-boundary-safe capture is a compile-time error. The hoist pass turns the named captures into typed parameters of a hidden static function, so nothing allocated in the parent heap is silently retained. Typed channels keep using the existing shared-CCB or deep-copy receive path; ordinary strings, arrays, hashes, `Any` boxes, and isolate-local pointers are not implicit capture candidates.

```perl
use feature 'brocken_native_types';
sub worker(i64 $value) :returns(i64) {
    return $value + 1;
}
my i64 $iso = Brocken::isolate_create(worker, 41);
my i64 $ret = Brocken::isolate_join($iso);   # 42
```

### 11.2 Fibers (Green Threads)

Fibers are cooperative coroutines multiplexed inside an Isolate. Each fiber maintains a 64 KiB stack and a Fiber Control Block (FCB) swapped via assembly `ctx_swap`.[^ctxswitch]

#### 11.2.1 Public fiber API

The supported source-level surface is four `Brocken::*` intrinsics on native targets. Wasm rejects them with an explicit diagnostic because it has no native stack-switching primitive.

| Intrinsic | Result | Behavior |
|---|---|---|
| `Brocken::fiber_create(sub { ... })` | Opaque fiber handle | Compiles an inline anonymous sub into a static wrapper and initializes its FCB. The body must have no captures and no parameters; both restrictions are compile-time errors. The handle is a hidden GC-managed record whose destructor frees the fiber's process-owned stack/FCB block. |
| `Brocken::fiber_call($fiber, $value)` | Boxed `Any` | Starts a new fiber or resumes a suspended one, transferring exactly one value. The result is the value yielded by the fiber, or its return value on the final transfer. |
| `Brocken::fiber_yield($value)` | Boxed `Any` | Suspends the running fiber, hands one value to its resume parent, and later returns the value supplied by the call that resumes it. |
| `Brocken::fiber_await($fiber)` | Boxed `Any` | Transfers `undef` repeatedly until `FCB.done` is set, then returns the fiber's final value. |

Every switch carries one boxed `Any` payload. Typed `i128`/`u128` values are promoted to 32-byte tag-6 boxes on the way in and unboxed by typed assignment on the way out, so full-width values such as `i128::MIN` and `u128::MAX` survive calls, yields, returns, and `await`. Applications that need multiple values pass a list or hash aggregate; the switch ABI deliberately has one payload register. The lower-level `fiber_transfer` remains the primitive underneath `fiber_call` and `fiber_await`, but it is not part of the stable surface.

Returning from a fiber body lowers to `FiberReturn`: it publishes the boxed result, sets `FCB.done`, and switches back to the resume parent. `FCB.parent` is dynamic: every `fiber_transfer` overwrites it with the fiber that is resuming the target, so a target created by main can be awaited from inside another fiber and still return to its awaiter. The synthesized wrapper then loops, yielding `undef`; a later `fiber_call` therefore sees `undef` rather than re-running the body. `fiber_await` observes the done flag and returns the `FiberReturn` value without consuming an extra undefined yield. Each stack and FCB is one `malloc` block owned by a hidden managed record, so `fiber_create` is safe inside a fiber body, a nested closure, or a helper called from one: no child stack is carved out of the parent's fixed frame.

```perl
use feature 'brocken_native_types';
my $worker = Brocken::fiber_create(sub {
    my i128 $w = -170141183460469231731687303715884105728;
    my $reply  = Brocken::fiber_yield($w);
    return $reply;
});
my $yielded = Brocken::fiber_call($worker, 0);
my $replied = Brocken::fiber_call($worker, 7);
my $final   = Brocken::fiber_await($worker);   # already done; returns undef
```

#### 11.2.2 How Brocken differs from Acme::Parataxis

Brocken borrows the semantic shape of Acme::Parataxis[^parataxis] -- a stackful `yield($value)`, a call/transfer distinction, and `await` as a convenience -- but not its hosted runtime. The differences are deliberate:

| Concern | Acme::Parataxis | Brocken | Why |
|---|---|---|---|
| Scheduling | `fiber`/`spawn` creates a fiber and enqueues it on a scheduler with an event loop and native worker pool. | `fiber_create` creates a fiber but does not schedule it; `fiber_call` is an explicit parent-to-child switch and `fiber_yield` returns to the resume parent. | Brocken compiles to standalone code with no interpreter or ambient scheduler. AOT code needs an explicit transfer edge so ownership and stack-limit swaps are visible at the call site. |
| `await` | Awaits any fiber, `Future`, or `Monitor`; may suspend across timers, I/O, and thread-pool work, and rethrows target exceptions. | `fiber_await($fiber)` loops on one handle's `FCB.done` bit and returns its boxed final value, including nested awaits from another fiber. | There is no generic completion object, event loop, or cross-fiber exception cargo in the native ABI. The loop is lowered to a few `fiber_transfer`/`fiber_done` instructions, and each transfer reparents the target to the awaiter. |
| Values | Perl scalars and list context pass arbitrary arguments and return values. | One boxed `Any` value in and one out, with tag-6 wide boxes for `i128`/`u128`. | The context switch has one payload register. A fixed-size box is also what lets typed assignments recover native wide values without a runtime interpreter. |
| Lifecycle | Fibers are scheduler objects with futures, cancellation tokens, `nursery`, timeouts, and async I/O helpers. | A fiber is a static wrapper plus FCB; there is no nursery, cancellation token, timer, or I/O integration in the intrinsic API. | Those are policies that can be built in Brocken or an embedder. The compiler contract stops at creation, handoff, yield, and completion so the runtime stays share-nothing and deterministic. |
| Fiber bodies | Any callable Perl code, including closures and parameter lists. | Inline, capture-free, parameterless anonymous subs only. Hidden entry arguments are synthesized and reloaded on every switch. | Native `ctx_swap` must save ABI-saved registers and hidden entry state explicitly; keeping the entry a known static wrapper avoids passing a heap closure box as the C-level fiber entry. Nested creation is safe because the child stack comes from a process-owned allocation, not the parent's fixed frame. |
| Stack protection | Guard pages are allocated with `mmap` around each C stack. | Fixed 64 KiB fiber stacks with compiled stack-limit checks seeded into the FCB and swapped with the ICB limit on each switch. | Brocken owns its stack bounds in generated code; it does not depend on host `mmap` guard pages or a C-level fiber library. |
| Exceptions | A fiber's death is stored and rethrown by `await`. | `throw`/unwind operates in the current fiber; completion carries a value, not an exception object. | The done bit and payload are single native words. Exception policy remains part of Brocken's existing SJLJ/DWARF/SEH machinery rather than the fiber ABI. |

Both projects trace their stackful-coroutine shape to Wren's concurrency model; Brocken implements only the primitive context-switch layer and leaves scheduling, cancellation, and I/O policy to higher layers. `eg/work_stealing.bkn` is a source-level scheduling policy built on that primitive: shared workers queue job descriptors, claim them with atomic cursors, and create each fiber locally on the worker that runs it.

### 11.3 CSP Channels

Channels provide synchronized communication between Isolates. A source declaration spells the control-block handle `chan`, which lowers to the same 64-bit pointer IR value as `ptr`; `chan_create`, `chan_send`, `chan_recv`, `chan_try_send`, `chan_try_recv`, and `chan_close` all require a pointer-shaped first argument. A handle created in the parent can be passed through `isolate_create` to a named worker or named as an explicit capture of an inline worker. On native targets the CCB is always process-owned: a failed `malloc` fails the create rather than placing a shareable handle in one isolate's private arena, which `isolate_join` would unmap. Wasm keeps the linear-heap fallback because its single heap is shared by every logical thread.

`Brocken::chan_create_shared($capacity)` creates a CCB marked for cross-isolate use. A shared channel refuses pointer-shaped payloads: `chan_send` drops them and `chan_try_send` returns false. Only immediate scalar values cross, so no sender heap needs to outlive the worker that produced a message. An ordinary `chan_create` channel still deep-copies aggregates into the receiving heap for same-heap or carefully lifetime-managed use, but class instances and unknown tags remain shared raw pointers and are not safe across an isolate teardown. There is deliberately no `chan_destroy` yet: native CCBs remain process-owned for the process lifetime because the runtime has no `mutex_destroy` or `cond_destroy` intrinsics. `eg/isolate_channels.bkn` shows the scalar handoff with deterministic collected results, including receiving after both workers have been joined. The safe-tier `handoff` scope builds on that same ordinary-channel deep-copy path while keeping the mutex in the parent that seeds it.

### 11.4 Shared-Memory Threads

The eight `thread_*` intrinsics, six `atomic_*` scalar intrinsics, three typed mutex intrinsics plus scoped `lock`, four typed condvar intrinsics, five typed rwlock intrinsics plus scoped `read_lock`/`write_lock`, two typed barrier intrinsics, one typed once constructor plus two internal once intrinsics with scoped `once`, and three typed semaphore intrinsics plus scoped `permit` are implemented on native targets under explicit gates. Share-nothing isolates remain the default concurrency primitive; this is a second, explicitly gated domain for workloads that need shared memory. `Brocken::shared_alloc` remains design-only.

| Intrinsic | Result | Behavior |
|---|---|---|
| `Brocken::thread_create(worker, ...)` | Typed `thread` handle | Starts a static named or explicitly capturing inline worker on a process-owned record. |
| `Brocken::thread_join($handle)` | Raw `i64` | Reaps the worker, releases the record, and returns the worker result word. |
| `Brocken::thread_join_result($handle)` | `(Any $value, Any $exception)` | Reaps the worker and returns a boxed result plus an explicit exception box; must be used in list context. |
| `Brocken::thread_detach($handle)` | `void` | Releases the record without waiting and suppresses the detached worker's exit status. |
| `Brocken::thread_id()` | `i64` | Returns the calling OS thread's platform id. |
| `Brocken::thread_yield()` | `void` | Gives up the current time slice; no handle or payload crosses a boundary. |
| `Brocken::thread_sleep($duration_ms)` | `void` | Sleeps in milliseconds; negative durations clamp to zero. POSIX uses `nanosleep` with a stack-local two-word `timespec`, Windows uses `Sleep`. |
| `Brocken::thread_is_alive($handle)` | `i64` | Reads the record release state: join-owned (`0`) and detach-requested (`1`) are alive, worker-finished (`2`) and released (`3`) are not. `join`/`join_result`/`detach` consume the handle, so source lowering rejects any later query or consumption of that handle. |

- **Process shared heap.** A `thread` uses process-owned heap and allocator state, not a private mapped arena. Every thread sees the same Immix/free-list heap and the same reference-count metadata. The ICB carries a `SHARED_HEAP` tail pointer: zero for the main ICB and every isolate, so allocator accessors alias the ICB itself, while a shared worker keeps its control words private and points the field at a shared state block published by `thread_shared_state_init`. A nonzero state block carries a process-owned mutex at `+184` (64 bytes); `shared_heap_attach` zeroes and initializes it before publication. Re-entrancy owner/depth words are appended to each private ICB view (`+296`/`+304`), so checking the owner before taking the mutex is not itself a race. Allocator, free-list, suspect-buffer, sweep, reclamation, and reference-count boundaries acquire the process lock at their outer edges; compiled dynamic stores call `incref_shared` with the current ICB view, while private-heap calls keep the one-argument `incref` fast path. With `SHARED_HEAP == 0` every guard is a no-op, so single-heap programs keep the old lock-free paths. GC restore paths call plain `incref` because `gc_drain` already holds the enclosing boundary. The worker's record and control block are process-owned malloc storage: the worker publishes completion on exit, and join/detach converge with it in `thread_record_release`, which frees the record exactly once under the state block's process mutex. Typed condvar, rwlock, barrier, once, and semaphore creates instead allocate zeroed process-lifetime platform blocks from the shared arena through the existing `bump_alloc` helper, passing the caller's hidden `%__heap_base` as the first argument; mutex handles stay malloc-backed. There is no sync-handle destroy intrinsic in v1, so these arena blocks live for the process lifetime without a new runtime export or ABI change. No isolate arena reclamation runs for a shared thread. Native `atomic_*` intrinsics reuse this process lock by default rather than issuing hardware atomics; opt-in x86-64 hardware instructions are an output-option optimization, not a correctness prerequisite for this lock-serialized design.
- **Explicit source gate and type.** Source opts in with `use feature 'brocken_shared_threads';`; without it, `thread`, `shared`, `mutex`, `condvar`, `rwlock`, `barrier`, `once`, `semaphore`, and `Atomic<T>` are not types. They lower to pointer bits like `chan`. `thread_create` accepts only 64-bit-or-narrow integer scalars or typed `shared`/`Atomic<T>` handles; an ordinary `ptr`, `Any`, isolate-local reference, or other typed handle is a compile-time error at that boundary. `thread_join`, `thread_join_result`, `thread_detach`, and `thread_is_alive` likewise accept only a typed `thread` handle; `thread_sleep` accepts only a 64-bit-or-narrow integer duration. `thread_join_result` is a list-producing intrinsic and is a compile error in scalar context. `thread_join`, `thread_join_result`, and `thread_detach` are compile-time consumers of a typed handle: after one consumer lowers, any other consumer or any `thread_is_alive` on the same source handle is rejected with `Brocken::$op expects an unconsumed thread handle`; `thread_is_alive` itself is non-consuming. The lowerer keys this by the handle's variable storage (or the direct-create IR result), snapshots alternate branch states and merges them at the join point, and allows a synthesized finally's same source consumer node to be lowered on both its exception and normal paths. Reassigning a typed thread slot installs a fresh unconsumed handle, while a typed copy of a handle shares its consumption state with the original.
- **Acyclic shared values (v1).** Shared cycles are forbidden: there is no shared-object header bit, shared refcount domain, or shared-cycle collector yet. A typed `shared` local/parameter, a typed `shared` thread argument, and an atomic cell accept only raw process-owned handles or immediate scalar cells. The lowerer rejects a managed `Any` box, class instance, array, hash, reference, or closure at those boundaries with `Brocken::shared storage cannot hold a managed box, object, or aggregate at ...`; the existing ordinary-`ptr`/`Any` thread-boundary diagnostics are unchanged. `Brocken::shared_alloc` and zero-copy shared-box handoff remain future work; hardware atomics are now an opt-in x86-64 lowering whose values still obey this acyclic boundary.
- **Capability gate.** `$Brocken::CAP_SHARED_THREADS = 32` remains the legacy shared-domain enable ICB bit. When a policy mask is normalized, bit 32 enables the shared domain: on its own it expands to `$Brocken::CAP_THREAD_CREATE = 64` and `$Brocken::CAP_SHARED_MEMORY = 128`, omitting it clears both fine-grained gates, and supplying it with just one fine-grained bit selects only that gate. Every `thread_*` intrinsic requires the source feature gate plus `CAP_THREAD_CREATE`, while mutex, condvar, rwlock, barrier, once, semaphore, atomic, and cancellation operations require `CAP_SHARED_MEMORY`. Each emits its single-bit check before the operation, so a removed gate records `ERR_SECURITY` (3) instead of spawning a worker or mutating shared state. The two gates are independent: `CAP_SHARED_MEMORY` alone cannot create a worker, and `CAP_THREAD_CREATE` alone cannot touch a shared cell. An isolate ICB clears all three shared bits, so a share-nothing worker can neither spawn shared threads nor acquire shared state. Wasm rejects both the source intrinsics and hand-built thread/mutex/condvar/rwlock/barrier/once/semaphore IR before any isolate stub is emitted, with the diagnostic prefix `Shared-memory threads are not supported on Wasm targets at `.
- **Static worker shape.** `thread_create` keeps workers static: either a named sub with at most five scalar arguments or an inline body whose free lexicals are named as explicit trailing arguments. Inline bodies have no parameter list and no closure environment; every capture must be a simple scalar variable with a narrow integer or typed `shared`/`Atomic<T>` source type, and hidden parameters keep those declared types. It synthesizes a `__thread_N` wrapper that receives a hidden process-owned record, forwards a shared-heap ICB view as `%__heap_base`, seeds no private arena, and returns a typed `thread` handle. `thread_join` yields the worker's `i64`-compatible result; `thread_join_result` reads the worker's raw result word and optional exception box from the record, boxes the result on the joining ICB, and hands the pair to a list-context caller without rethrowing. `thread_detach` releases the process-owned record without waiting and suppresses the detached worker's return value so it cannot overwrite the process status; `thread_id` returns the platform thread id. `thread_yield` and `thread_sleep` are ambient calls with no worker handle; source lowering clamps the duration to non-negative milliseconds and emits seconds/remainder/nanoseconds so each backend only emits a call. `thread_is_alive` reads the same release word the worker and `thread_record_release` update, without consuming the handle.
- **Atomic scalar access.** The `atomic_load_i64`, `atomic_store_i64`, `atomic_exchange_i64`, `atomic_cmpxchg_i64`, `atomic_fetch_add_i64`, and `atomic_fence` intrinsics operate on naturally aligned 64-bit `shared` cells with explicit string-literal orders. Loads accept `relaxed`, `acquire`, and `seq_cst`; stores accept `relaxed`, `release`, and `seq_cst`; exchange, cmpxchg, fetch_add, and fence accept all five orders. Source lowering publishes the shared state block with `thread_shared_state_init` before any atomic operation, and each atomic IR carries that state pointer as its first operand. By default, native backends take the process mutex around the ordinary load/store/ALU sequence, so every accepted order receives sequentially consistent behavior. `output => { hardware_atomics => 1 }` switches x86-64 to native sequences: relaxed/acquire/release loads and stores are plain MOV, a `seq_cst` store is `LOCK XCHG`, RMW operations use `LOCK XCHG`/`LOCK CMPXCHG`/`LOCK XADD`, and fences emit `MFENCE`; unsupported widths and all non-x86-64 backends keep the mutex path. Aggregates and boxed values are not atomic: publish an initialized shared pointer with release semantics and read it with acquire semantics. Ordinary reads or writes of a shared cell remain a non-atomic protocol.
- **Typed atomic cells.** `Atomic<i64>`, `Atomic<u64>`, `Atomic<bool>`, and `Atomic<ptr>` are also feature-gated source types. Like `shared`, each lowers to pointer bits, but it carries its element spelling as source-type metadata and is accepted only by the generic `atomic_load`, `atomic_store`, `atomic_exchange`, `atomic_cmpxchg`, and `atomic_fetch_add` intrinsics. Loads and stores use the same order sets as their `i64` counterparts; RMW operations accept all five orders. `fetch_add` is restricted to `Atomic<i64>` and `Atomic<u64>`. Typed atomic IR carries the element type explicitly so all three native backends choose the correct load/store width. By default they take the shared process mutex; with `hardware_atomics` enabled, `Atomic<i64>`, `Atomic<u64>`, and `Atomic<ptr>` use the x86-64 native path while `Atomic<bool>` (an `i1` cell) keeps the mutex path. No runtime export is introduced by either path. Managed values remain rejected at every typed atomic boundary by the v1 acyclic-value rule.

- **Typed mutexes and scoped locks.** `mutex` is a feature-gated source type that lowers to pointer bits. `Brocken::mutex_create()` allocates and initializes process-owned platform storage (zero-initialized `SRWLOCK` on Windows, `pthread_mutex_init` on POSIX); `Brocken::mutex_acquire($mu)` and `Brocken::mutex_release($mu)` accept only a typed `mutex` handle. All three intrinsics check `CAP_SHARED_MEMORY`, have distinct IR classes, and are rejected on Wasm at both source and IR lowering. `lock ($mu) { ... }` lowers the handle once, acquires it, and wraps the body in a hidden `try/finally` so the release runs on normal exit, `return`, `last`/`next`, and exception unwind. A compile-time active-lock depth rejects `fiber_yield`, `fiber_call`, and `fiber_await` inside the protected region; v1 does not serialize a suspended fiber while it owns a mutex. No runtime helper is exported and the ABI marker stays `Brocken::Runtime::abi_v1`.
- **Typed condition variables.** `condvar` is a feature-gated source type that lowers to pointer bits. `Brocken::condvar_create()` allocates a zeroed block from the process shared arena via `bump_alloc` and initializes process-owned platform storage (zeroed and initialized `CONDITION_VARIABLE` on Windows, `pthread_cond_init` on POSIX); `Brocken::condvar_signal($cv)` and `Brocken::condvar_broadcast($cv)` accept only a typed `condvar` handle. `Brocken::condvar_wait($cv, $mu)` accepts a typed condvar plus a typed mutex and is a compile error unless a statically active `lock ($mu)` names that same mutex; the wait uses the exact handle captured by that lock. All four intrinsics check `CAP_SHARED_MEMORY`, have distinct IR classes, and are rejected on Wasm at both source and IR lowering. The raw `Brocken::cond_init/cond_wait/cond_signal/cond_broadcast` intrinsics remain ungated runtime plumbing for channels and are unchanged. No runtime helper is exported and the ABI marker stays `Brocken::Runtime::abi_v1`.
- **Typed reader-writer locks.** `rwlock` is a feature-gated source type that lowers to pointer bits. `Brocken::rwlock_create()` allocates a zeroed block from the process shared arena via `bump_alloc` and initializes process-owned platform storage (zero-initialized `SRWLOCK` on Windows, `pthread_rwlock_init` on POSIX); `Brocken::rwlock_read_lock/read_unlock/write_lock/write_unlock` accept only a typed `rwlock` handle. `read_lock ($rw) { ... }` and `write_lock ($rw) { ... }` lower the handle once to shared or exclusive acquire/release pairs inside a hidden `try/finally`, so `return`, `last`/`next`, and exception unwind all release the lock. The compile-time active-lock depth rejects `fiber_yield`, `fiber_call`, and `fiber_await` in either scope; `condvar_wait` stays typed-mutex-only and rejects both read and write scopes. Every rwlock intrinsic and both scoped statements check `CAP_SHARED_MEMORY`, have a distinct IR family, and are rejected on Wasm at source and IR lowering. No runtime helper is exported and the ABI marker stays `Brocken::Runtime::abi_v1`.
- **Typed barriers.** `barrier` is a feature-gated source type that lowers to pointer bits. `Brocken::barrier_create($count)` allocates and zeroes a shared-arena block via `bump_alloc`, then initializes it with `InitializeSynchronizationBarrier` on Windows, `pthread_barrier_init` on POSIX, or a `pthread_mutex_t`/`pthread_cond_t` pair with generation counters on macOS where Darwin never shipped the POSIX barrier API; `Brocken::barrier_wait($bar)` accepts only a typed `barrier` handle, passes an explicit zero flags word on Windows, and uses a generation-checked condvar rendezvous on macOS. Both intrinsics check `CAP_SHARED_MEMORY`, have a distinct `BarrierOp` IR family, and are rejected on Wasm at source and IR lowering. There is no standalone scoped barrier intrinsic: a raw barrier is a rendezvous, not an owned lock, so direct use requires the programmer to keep the participant count equal to the number of workers that will arrive. No runtime helper is exported and the ABI marker stays `Brocken::Runtime::abi_v1`.
- **Typed once objects.** `once` is a feature-gated source type that lowers to pointer bits. `Brocken::once_create()` allocates and zeroes a shared-arena block via `bump_alloc`, holding a mutex, condvar, and state word (`0` uninitialized, `1` claimed, `2` published); `once_enter` returns `1` to the claiming thread and `0` to a thread that skips an already published body, blocking waiters on the condvar while a claim is active. `once_finish($o, $status)` publishes on success (`1`), resets the state to `0` and broadcasts on any nonzero non-success, and is a no-op for `0`. `once ($o) { ... }` lowers the handle once, keeps a hidden claim token plus failure flag and saved exception, and wraps the body in hidden `try`/`catch`/`finally` blocks: only the claimant runs the body, waiters skip it, a thrown value resets the object for a later retry and is rethrown after cleanup, and `return`/`last`/`next` still finish the claim. The claimant's finalizer publishes completion on success. The scope rejects `fiber_yield`, `fiber_call`, and `fiber_await` with a distinct `once initialization is active` diagnostic, but it is deliberately outside the tooling lock-order graph. `once` uses `pthread_mutex_*`/`pthread_cond_*` on POSIX and SRW locks plus `CONDITION_VARIABLE` on Windows, avoiding `pthread_once`; a distinct `OnceOp` IR family is rejected on Wasm. No runtime helper is exported and the ABI marker stays `Brocken::Runtime::abi_v1`.
- **Typed semaphores.** `semaphore` is a feature-gated source type that lowers to pointer bits. `Brocken::semaphore_create($initial)` allocates and zeroes a shared-arena block via `bump_alloc`, holding a mutex, condvar, and i64 permit count; a literal negative count is a compile error. `Brocken::semaphore_wait($s)` decrements a positive count under the mutex and otherwise sleeps on the condvar until a post arrives, and `Brocken::semaphore_post($s)` increments the count and signals one waiter. `permit ($s) { ... }` lowers to a hidden wait plus a hidden `try`/`finally` post, so normal exit, `return`, `last`/`next`, and exception unwind all return the permit. The scope rejects `fiber_yield`, `fiber_call`, and `fiber_await` with a distinct `semaphore permit is active` diagnostic and is outside the tooling lock-order graph. The implementation uses `pthread_mutex_*`/`pthread_cond_*` on POSIX and SRW locks plus `CONDITION_VARIABLE` on Windows, avoiding POSIX `sem_*` and new PE imports; a distinct `SemaphoreOp` IR family is rejected on Wasm. No runtime helper is exported and the ABI marker stays `Brocken::Runtime::abi_v1`.

- **Safe-tier scopes.** `channel ($c) { ... }` snapshots a typed `chan` handle into a hidden local and closes the snapshot in a hidden `try/finally`, so reassignment inside the body or an early exit cannot leak the wrong handle. `guard (TYPE $state = EXPR) { ... }` creates a hidden mutex, binds an immediate scalar payload inside the protected block, and reuses `lock` cleanup on every exit path. The payload is a lexical name of that block: reads after the block, shadowing an outer lexical, and later redeclarations are compile errors, and fiber suspension is rejected while the hidden mutex is active. `handoff (N, TYPE $state = EXPR) { ... }` (with N optional, defaulting to one) evaluates EXPR once under a parent-side hidden guard, copies it through an ordinary deep-copy `chan` into N share-nothing isolate workers, and binds each worker's owned copy to `$state` inside the body. The mutex stays in the parent because isolates deliberately clear every shared capability bit; the worker sees only its lexical payload and no raw channel or mutex handle. A hidden `try/finally` joins every worker and closes the channel. `parallel (N) { ... }` takes a positive integer literal group size, creates one barrier for exactly N static workers, and joins every handle in a hidden `try/finally`; `rendezvous()` is legal only inside that body and waits on the implicit barrier. Membership is therefore derived from the scope count rather than a user-maintained `barrier_create` argument. The worker bodies are generated top-level subs whose only parameters are the implicit channel or barrier. These constructs do not add runtime exports or change `Brocken::Runtime::abi_v1`, and Wasm rejects their generated shared-thread intrinsics at source lowering. Programmers still need `use feature 'brocken_shared_threads';` to spell the raw `thread`, `barrier`, `once`, `semaphore`, `mutex`, `condvar`, `rwlock`, and `Atomic<T>` primitives themselves; the safe forms opt their internals into the same gate.
- **Structured cancellation.** `cancellation ($token) { ... }` allocates one hidden `Atomic<i64>` token in the shared heap and binds it to a lexical name for the body. `cancel()` requests the innermost active token and `cancel($token)` requests a named active token by publishing `1` with release order; tokens are never released because the shared allocator has no free operation. Loop back-edges, calls, channel operations, and thread creation acquire every active token and branch to the ordinary function exit on a request, writing `ERR_CANCELLED` (7) without disturbing an earlier error code. This is cooperative only: no worker is forcibly killed, and cancellation does not rethrow across a join. `parallel` passes the token to its static shared workers as a typed `Atomic<i64>` argument so they observe the same request; `handoff` is rejected inside a cancellation scope and cancellation is rejected inside a handoff body because isolates clear every shared capability bit. No ICB word is added, no runtime helper is exported, and `Brocken::Runtime::abi_v1` is unchanged. Wasm rejects the generated atomics through the shared-thread guard.
- **Tooling lock-order diagnostics.** `tooling_build => 1` enables a compile-time, per-function lock-order graph over scoped `lock`, `read_lock`, `write_lock`, and generated `guard` acquisitions. Each nested acquisition adds an edge from every active lock to the new lock in source order; a cycle is reported as `Brocken tooling: deterministic lock-order cycle: ... at ...` with the source location of the acquisition that closes it. The flag defaults off for ordinary builds, is enabled by `Brocken::Tooling::diagnostics`, and is exposed as `bkn check --tooling-build`. It emits no IR, adds no runtime helper or export, and leaves `Brocken::Runtime::abi_v1` unchanged.
- **Channels are notifications, not ownership.** A shared channel still carries only immediate scalars. It orders message delivery but does not make a boxed payload shared; use the atomic/shared-pointer rules for data and channels for wakeups.
- **Work-stealing demo.** `eg/work_stealing.bkn` gives each shared worker a run queue of job descriptors: the owner claims from the head and a thief claims from the tail using atomic cursors. Fixed budgets make the split deterministic regardless of worker timing. Each claimed descriptor creates a fresh fiber on the claiming worker's ICB; no live FCB or fiber stack crosses a thread boundary.

Implementation order: source types and capability constant (done), least-privilege shared capability split (done), ICB shared-state indirection (done), allocator/reference-count synchronization with private re-entrancy words and lock-serialized `incref_shared` (done), runtime thread primitives with boundary and capability enforcement (done), Wasm source and IR rejection (done), lock-serialized atomic intrinsics with native backend lowering (done), work-stealing job demo (done), checked boxed join result with explicit exception (done), v1 acyclic shared-value boundary (done), typed `Atomic<T>` cells with lock-serialized generic intrinsics (done), typed mutex handles with `lock` cleanup and fiber-suspension rejection (done), typed condvar handles with active-lock ownership checks (done), typed rwlock handles with scoped shared/exclusive cleanup (done), typed barrier handles with native rendezvous (done), typed once handles with scoped initialization, retry on failure, and exception rethrow (done), typed semaphore handles with scoped permits and cleanup (done), safe-tier channel cleanup and member-derived parallel rendezvous (done), safe-tier guarded scalar state with hidden mutex cleanup and lexical payload (done), safe-tier deep-copy handoff into isolate workers with parent-side guard and hidden cleanup (done), structured cooperative cancellation with typed tokens and safepoints (done), shared-arena allocation for typed condvar/rwlock/barrier/once/semaphore handles (done), compile-time thread-handle consumption enforcement (done), opt-in x86-64 hardware atomic instructions with mutex fallback (done). A live fiber stack must never migrate between threads; only queued job descriptors may be stolen.

---

## 12. Compilation Pipeline & Intrinsics

1. **Katsuro (Frontend):** Lexer and Pratt Parser build the AST.
2. **Lindsay (Middle-end):** SSA IR lowering, reference count insertion, and constant folding.[^ssa]
3. **Jenny (Backend):** Linear scan register allocation[^linearscan], machine code encoding, and format linking (ELF64, PE32+, Mach-O, Wasm).[^linker]

### 12.1 Intrinsics (`Brocken::*`)

| Intrinsic | MIR Output |
|---|---|
| `Brocken::ptr_add(p, off)` / `ptr_sub(p, off)` | `add` / `sub` (typed as `ptr`) |
| `Brocken::ptr_cmp_gt(a, b)` / `_lt` / `_ge` / `_le` / `_eq` | `icmp ugt` / `ult` / `uge` / `ule` / `eq` |
| `Brocken::load_i64(ptr)` / `store_i64(ptr, val)` | `load i64` / `store i64` |
| `Brocken::load_i32(ptr)` / `store_i32(ptr, val)` | `load i32` / `store i32` |
| `Brocken::load_i8(ptr)` / `store_i8(ptr, val)` | `load i8` / `store i8` |
| `Brocken::load_u16(ptr)` / `store_u16(ptr, val)` | `load u16` / `store u16` |
| `Brocken::load_f64(ptr)` / `store_f64(ptr, val)` | `load f64` / `store f64` |
| `Brocken::i64_add(a, b)` / `i64_sub(a, b)` | `add` / `sub` |
| `Brocken::band` / `bor` / `bxor` / `shl` / `shr` | `and` / `or` / `xor` / `shl` / `lshr` |
| `Brocken::syscall(n, ...)` | Raw platform `syscall` instruction |
| `Brocken::syscall_by_name(name, ...)` | Platform-resolved syscall by string name |
| `:affix(library, symbol)` on a typed sub | Native foreign binding; replaces the removed `Brocken::libc(...)` intrinsic |
| `Brocken::heap_base()` | Load of the isolate's `%__heap_base` pointer |
| `Brocken::fiber_create(sub { ... })` | `fiber_create` of a synthesized static wrapper (11.2.1) |
| `Brocken::fiber_call($f, $value)` | `fiber_transfer` with one boxed payload |
| `Brocken::fiber_yield($value)` | `fiber_yield` with one boxed payload |
| `Brocken::fiber_await($f)` | `fiber_transfer`/`fiber_done` loop (11.2.1) |
| `Brocken::isolate_create(worker, ...)` | `isolate_create` of a synthesized static wrapper (native only, 11.1.1) |
| `Brocken::isolate_join($handle)` | `isolate_join` (native only, 11.1.1) |
| `Brocken::thread_create(worker, ...)` | `thread_create` of a synthesized `__thread_N` wrapper with a process-owned shared state view (native only, 11.4) |
| `Brocken::thread_join($handle)` | `thread_join` of a typed `thread` handle (native only, 11.4) |
| `Brocken::thread_join_result($handle)` | `thread_join_result` with caller value/exception result slots (native only, 11.4) |
| `Brocken::thread_detach($handle)` | `thread_detach` of a typed `thread` handle (native only, 11.4) |
| `Brocken::thread_id()` | `thread_id` (native only, 11.4) |
| `Brocken::thread_yield()` | `thread_yield`, lowered to `nanosleep({0,0})` or `Sleep(0)` (native only, 11.4) |
| `Brocken::thread_sleep($duration_ms)` | `thread_sleep` with clamped milliseconds plus POSIX timespec operands, lowered to `nanosleep` or `Sleep` (native only, 11.4) |
| `Brocken::thread_is_alive($handle)` | `thread_is_alive` of a typed `thread` handle, reading the record release state (native only, 11.4) |
| `Brocken::atomic_load($cell, $order)` | Typed `atomic_load` on an `Atomic<T>` cell (native only, 11.4) |
| `Brocken::atomic_store($cell, $value, $order)` | Typed `atomic_store` on an `Atomic<T>` cell (native only, 11.4) |
| `Brocken::atomic_exchange($cell, $value, $order)` | Typed `atomic_exchange` on an `Atomic<T>` cell (native only, 11.4) |
| `Brocken::atomic_cmpxchg($cell, $expected, $desired, $order)` | Typed `atomic_cmpxchg` on an `Atomic<T>` cell (native only, 11.4) |
| `Brocken::atomic_fetch_add($cell, $value, $order)` | Typed `atomic_fetch_add` on `Atomic<i64>`/`Atomic<u64>` (native only, 11.4) |
| `Brocken::atomic_load_i64($cell, $order)` | `atomic_load_i64` with an explicit order (native only, 11.4) |
| `Brocken::atomic_store_i64($cell, $value, $order)` | `atomic_store_i64` with an explicit order (native only, 11.4) |
| `Brocken::atomic_exchange_i64($cell, $value, $order)` | `atomic_exchange_i64` with an explicit order (native only, 11.4) |
| `Brocken::atomic_cmpxchg_i64($cell, $expected, $desired, $order)` | `atomic_cmpxchg_i64` with an explicit order (native only, 11.4) |
| `Brocken::atomic_fetch_add_i64($cell, $value, $order)` | `atomic_fetch_add_i64` with an explicit order (native only, 11.4) |
| `Brocken::atomic_fence($order)` | `atomic_fence` with an explicit order (native only, 11.4) |
| `Brocken::mutex_create()` | `mutex_create` with malloc-backed process-owned platform storage and a capability check (native only, 11.4) |
| `Brocken::mutex_acquire($mu)` | `mutex_acquire` of a typed `mutex` handle (native only, 11.4) |
| `Brocken::mutex_release($mu)` | `mutex_release` of a typed `mutex` handle (native only, 11.4) |
| `lock ($mu) { ... }` | Hidden `try/finally` around the protected body, with acquire before and release after (native only, 11.4) |
| `channel ($c) { ... }` | Hidden snapshot of a typed `chan` handle plus `try/finally` close (safe tier, 11.4) |
| `guard (TYPE $state = EXPR) { ... }` | Hidden mutex plus a block-scoped immediate scalar payload, released by `lock` cleanup (safe tier, 11.4) |
| `handoff (N, TYPE $state = EXPR) { ... }` | Parent guard over one seed, N deep-copy channel sends to static isolate workers, and a worker-local lexical payload (safe tier, native only, 11.4) |
| `cancellation ($token) { ... }` | Hidden shared `Atomic<i64>` token plus cooperative safepoints at loops, calls, channel operations, and thread creation (safe tier, native only, 11.4) |
| `cancel()` / `cancel($token)` | Release-store `1` to the innermost or named active cancellation token (safe tier, native only, 11.4) |
| `Brocken::condvar_create()` | `condvar_create` with shared-arena platform storage and a capability check (native only, 11.4) |
| `Brocken::condvar_wait($cv, $mu)` | `condvar_wait` on a typed condvar and the mutex held by the active `lock` (native only, 11.4) |
| `Brocken::condvar_signal($cv)` | `condvar_signal` of a typed `condvar` handle (native only, 11.4) |
| `Brocken::condvar_broadcast($cv)` | `condvar_broadcast` of a typed `condvar` handle (native only, 11.4) |
| `Brocken::rwlock_create()` | `rwlock_create` with shared-arena platform storage and a capability check (native only, 11.4) |
| `Brocken::rwlock_read_lock($rw)` / `rwlock_read_unlock($rw)` | Shared acquire/release of a typed `rwlock` handle (native only, 11.4) |
| `Brocken::rwlock_write_lock($rw)` / `rwlock_write_unlock($rw)` | Exclusive acquire/release of a typed `rwlock` handle (native only, 11.4) |
| `read_lock ($rw) { ... }` / `write_lock ($rw) { ... }` | Hidden `try/finally` around a shared or exclusive scope (native only, 11.4) |
| `Brocken::barrier_create($count)` | `barrier_create` with shared-arena platform storage and a capability check (native only, 11.4) |
| `Brocken::barrier_wait($barrier)` | `barrier_wait` on a typed barrier handle, with an explicit zero flags word on Windows and a generation-checked mutex/condvar rendezvous on macOS (native only, 11.4) |
| `Brocken::once_create()` | `once_create` with shared-arena mutex/condvar/state storage and a capability check (native only, 11.4) |
| `Brocken::once_enter($once)` / `once_finish($once, $status)` | Internal claim/publish intrinsics used by scoped `once`; both require the typed handle and capability (native only, 11.4) |
| `once ($once) { ... }` | One-time initialization with hidden claim, failure, exception, and `try`/`catch`/`finally` cleanup (native only, 11.4) |
| `Brocken::semaphore_create($initial)` | `semaphore_create` with shared-arena mutex/condvar/count storage and a capability check; rejects a negative literal count (native only, 11.4) |
| `Brocken::semaphore_wait($semaphore)` / `semaphore_post($semaphore)` | Consume or publish one permit through a typed semaphore handle (native only, 11.4) |
| `permit ($semaphore) { ... }` | Hidden `semaphore_wait` plus `try/finally` post around the protected scope (native only, 11.4) |
| `parallel (N) { ... }` | N static workers sharing one implicit barrier, joined in a hidden `try/finally` (safe tier, native only, 11.4) |
| `rendezvous()` | `barrier_wait` on the implicit barrier of the enclosing `parallel` scope (safe tier, native only, 11.4) |
| `Brocken::chan_create($capacity)` | `chan_create` returning a typed `chan`/`ptr` handle |
| `Brocken::chan_create_shared($capacity)` | `chan_create_shared`, a CCB that refuses boxed payloads so it is safe across isolate teardown |
| `Brocken::chan_send($chan, $value)` / `chan_try_send` | `chan_send` / `chan_try_send` |
| `Brocken::chan_recv($chan)` / `chan_try_recv` | `chan_recv` / `chan_try_recv`, deep-copying into the receiver heap |
| `Brocken::chan_close($chan)` | `chan_close` |
| `Brocken::icb_size()` | Compiled byte size of the ICB structure (320) |
| `Brocken::block_size()` | Size of an Immix memory block (32768) |

The `thread_*`, `mutex_*`, `condvar_*`, `rwlock_*`, `barrier_*`, `once_*`, `semaphore_*`, and `atomic_*` intrinsics require `use feature 'brocken_shared_threads';`. `thread_*` checks `CAP_THREAD_CREATE` and the shared-state intrinsics check `CAP_SHARED_MEMORY`. The legacy `CAP_SHARED_THREADS` bit enables the shared domain when a policy mask is normalized: alone it expands to both gates, omitting it clears both, and supplying it with one fine-grained bit selects only that gate. Wasm rejects their source calls and hand-built thread, mutex, condvar, rwlock, barrier, once, semaphore, or atomic IR with `Shared-memory threads are not supported on Wasm targets at ...`, before the isolate stubs are emitted. By default atomics reuse the published shared state block's process mutex; opt-in x86-64 hardware atomics keep the same IR and capability checks without reading that lock. Neither path adds an exported runtime helper or changes `Brocken::Runtime::abi_v1`. The safe-tier `channel`, `guard`, `handoff`, `parallel`, `rendezvous`, `cancellation`, and `cancel` forms generate internals that satisfy the same gate and capability checks without letting the programmer spell those raw handles; they add no exports and leave the ABI marker unchanged.

---

## 13. Building & Reproducibility

Builds are byte-reproducible. All hash walks in register allocation, code generation, and symbol tables are deterministically sorted. Setting `SOURCE_DATE_EPOCH` pins timestamps across Windows PE and native linkers.[^repro]

---

## 14. Debugging & Diagnostics

- **DWARF v5:** Emits `.debug_line`, `.debug_info`, `.debug_abbrev`, `.debug_frame`, and accelerated `.debug_names` tables.[^dwarf]
- **Native Backtraces (`.brk_sym`):** Emits a packed binary symbol table into ELF, PE, and Mach-O files to allow symbol resolution in stripped release binaries without external DWARF files.[^brksym]
- **Thread Tags:** Shared-memory workers stamp `warn`, uncaught `die`, and stringified/printed backtraces with `[thread ID] ` from a private ICB word. Zero on the main ICB and every isolate leaves existing single-thread diagnostics unchanged. The word and its internal tag helper add no runtime export and leave `Brocken::Runtime::abi_v1` unchanged.
- **Output Customization:** `Brocken->new(output => { ... })` groups image-shaping flags. `strip_runtime_lines` is enabled by default and removes runtime source locations from `.brk_line`; `.brk_sym` still carries runtime function names for the function-only backtrace fallback. `bkn build/run/check --no-strip-runtime-lines` restores the full table. Opt-in `dce` drops unreferenced `Brocken::Runtime::*` blobs after codegen: roots are every user/synthesized function plus exports, GC dispatch, backtrace anchors and native EH helpers, and edges come from emitted call/address fixups. `bkn build/run/check --dce` enables it; `--no-dce` is the default. User-defined exports are always retained. Opt-in `abi_dce` builds on blob DCE by importing a fixed allowlist of state-explicit runtime helpers from a shared ELF/PE library built with `bkn build-runtime` or `Brocken->build_runtime_library`; `runtime_library` names the imported image and `runtime_exports` may only narrow the allowlist. ELF adds a `DT_NEEDED` entry and PE uses its normal import table. The runtime exports a single published marker (`Brocken::Runtime::abi_v1`, covering the full state-explicit helper set: box/context readers, string scanners, unaligned payload readers, i128 word shifting, and i64 array/hash accessors) and each client imports it, so a stale library fails at load time; bump the marker only for a future real ABI change. Mach-O and Wasm reject this shared-runtime ABI. `hardware_atomics` is off by default; enabling it selects native x86-64 instructions for 8/16/32/64-bit atomic cells and leaves all other targets and widths on the process-lock path. Helpers that allocate or reclaim through a heap/ICB, touch GC/EH state, resolve image-relative rodata, class or backtrace tables, or call user closures remain client-owned until a shared-heap/thread ABI exists.

---

## 15. Sandboxing & Runtime Limits

### 15.1 ICB Layout

The Isolate Control Block is pinned to a hardware register (`r14` on x86_64, `x28` on ARM64, `s11` on RISCV64). Generated from `Brocken::Layout`, its fields are:

| Offset | Field | Type | Description |
|---|---|---|---|
| 0 | `heap_cursor` | `ptr` | Legacy bump allocator pointer |
| 8 | `current_fcb` | `ptr` | Active Fiber Control Block pointer |
| 16 | `fiber_head` | `ptr` | Head of active fiber list |
| 24 | `immix_cursor` | `ptr` | Immix line bump cursor |
| 32 | `immix_limit` | `ptr` | Immix line allocation limit |
| 40 | `free_blocks` | `ptr` | Head of reusable block list |
| 48 | `free16_head` | `ptr` | Segregated 16-byte free list |
| 56 | `suspect_buffer_head` | `ptr` | Bacon & Rajan cycle suspect ring |
| 64 | `fuel` | `i64` | Remaining instruction step budget |
| 72 | `err_code` | `i64` | Runtime abort code |
| 80 | `current_block` | `ptr` | Active 32 KiB Immix block |
| 88 | `memory_limit` | `i64` | Heap memory ceiling in bytes |
| 96 | `memory_used` | `i64` | Active heap bytes allocated |
| 104 | `capabilities` | `i64` | Permission capability bitmask |
| 112 | `gate_table` | `ptr` | Host bind gate dispatch table |
| 120 | `host_icb` | `ptr` | Host ICB reference during gate dispatch |
| 128 | `exception_handler_stack` | `ptr` | Head of SJLJ `jmp_buf` handler chain |
| 136 | `thrown_value` | `i64` | Payload passed to `throw`/`die` |
| 144 | `free_big_head` | `ptr` | Segregated free list for large Tag 8 and Tag 9 slabs |
| 152 | `stack_limit` | `ptr` | Floor stack limit threshold |
| 160 | `suspect_count` | `i64` | Number of live entries in suspect buffer (-1 = drain active) |
| 168 | `arena_size` | `i64` | Total bytes allocated for the isolate arena |
| 176 | `los_head` | `ptr` | Top-of-arena downward bump cursor for Large Object Space (LOS) |
| 184 | `process_argc` | `i64` | Cached process argument count |
| 192 | `process_argv` | `ptr` | Cached process argument pointer table |
| 200 | `process_envc` | `i64` | Cached environment entry count |
| 208 | `process_envp` | `ptr` | Cached environment pointer table |
| 216 | `process_argv_value` | `ptr` | Lazily materialised `@ARGV` table |
| 224 | `process_env_value` | `ptr` | Lazily materialised `%ENV` table |
| 232 | `state_table` | `ptr` | Persistent lexical state table |
| 240 | `unwind_ip` | `ptr` | Saved instruction pointer for native unwind scratch |
| 248 | `unwind_fp` | `ptr` | Saved frame pointer for native unwind scratch |
| 256 | `unwind_landing` | `ptr` | Selected landing-pad address |
| 264 | `unwind_frame_size` | `i64` | Frame size used to locate caller-saved spills |
| 272 | `unwind_action` | `i64` | Selected LSDA action |
| 280 | `unwind_exception` | `ptr` | In-flight exception wrapper |
| 288 | `shared_heap` | `ptr` | Zero for single-heap ICBs; otherwise the process-shared heap state block |
| 296 | `shared_lock_owner` | `ptr` | Private ICB view that currently holds the process lock |
| 304 | `shared_lock_depth` | `i64` | This view's re-entrancy count for nested runtime boundaries |
| 312 | `thread_id` | `i64` | Zero for the main ICB and isolates; a shared worker's private platform thread id for diagnostics |

**Total ICB Size:** **320 bytes**.

A process-shared heap state block reuses this same 320-byte header for allocator metadata. Its offsets 184..247 hold the 64-byte process mutex. Re-entrancy and thread-id state are not stored there: they live in the three appended private fields above, so a thread never reads a shared owner word before owning the mutex and diagnostics never race on shared allocator metadata. Normal ICB fields remain at their original offsets.

### 15.2 Sandboxing Flags

- **Fuel:** `ICB::FUEL` decrements at function entry and loop back-edges; reaching zero halts with `ERR_NO_FUEL` (2).[^fuel]
- **Capabilities:** `ICB::CAPABILITIES` gates privileged intrinsics (`CAP_FS_READ=1`, `CAP_FS_WRITE=2`, `CAP_NET=4`, `CAP_SYSTEM=8`, `CAP_FFI=16`; `CAP_SHARED_THREADS=32` is the legacy shared-domain enable bit for 11.4, expanding to `CAP_THREAD_CREATE=64` and `CAP_SHARED_MEMORY=128` when granted alone).[^caps]
- **Stack Guards:** Monitored against `ICB::STACK_LIMIT`; overrun halts with `ERR_STACK` (6).[^stackguard]
- **Cancellation:** A requested safe-tier token is observed at cooperative safepoints and records `ERR_CANCELLED` (7) in `ICB::ERR_CODE`. The token lives in a shared `Atomic<i64>` cell, so no new ICB field is introduced.[^cancel]

---

## 16. Security Considerations

- **Hash Collision Resistance:** v0.0.1 utilizes open addressing with identity hashes; keyed SipHash-2-4 is planned for v0.0.2 to prevent HashDoS attacks.[^siphash]
- **CSPRNG:** System entropy is collected directly via kernel system calls (`getrandom`, `BCryptGenRandom`, `getentropy`).[^csprng]

---

## 17. Tooling & Ecosystem

- **Fuzzer (`Brocken::Fuzz`):** Replayable random differential program testing keyed by compact hex `case_id` strings.[^fuzzing]
- **Test Harness (`Test2::Tools::Brocken`):** Native execution, TAP testing, and QEMU cross-architecture emulation runner.

---

## 18. Glossary

| Term | Definition |
|---|---|
| **Isolate**[^isolate] | A share-nothing OS thread with independent heap and pinned ICB. |
| **Fiber**[^ctxswitch] | Cooperative green thread inside an isolate scheduled by `ctx_swap`. |
| **ICB**[^isolate] | Isolate Control Block (240-byte struct pinned to hardware register). |
| **FCB**[^ctxswitch] | Fiber Control Block: spilled registers, saved SP, and resume PC. |
| **Fat Scalar**[^fatscalar] | 16-byte `Any` tagged dynamic value. |
| **Immix**[^immix] | 32 KiB block, 256-byte line mark-region bump allocator. |
| **Trial Deletion**[^trialdeletion] | Bacon & Rajan cycle reclamation algorithm. |

---

## 19. Index & Technical Footnotes

[^arm64]: Arm Architecture Reference Manual (ARMv8-A) <https://developer.arm.com/documentation/ddi0487/latest> · AAPCS64 <https://github.com/ARM-software/abi-aa/blob/main/aapcs64/aapcs64.rst>.
[^backtrace]: `backtrace_symbols(3)` <https://man7.org/linux/man-pages/man3/backtrace_symbols.3.html> · libunwind <https://www.nongnu.org/libunwind/>.
[^brksym]: Brocken-specific packed symbol table: `{count, [start_rva, end_rva, name_offset]..., string_pool}`.
[^caps]: H. M. Levy, "Capability-Based Computer Systems" <https://homes.cs.washington.edu/~levy/capabook/>.
[^cancel]: Brocken safe-tier cooperative cancellation contract, §11.4; cancellation is a request observed at safepoints, never a forced thread termination.
[^csp]: C. A. R. Hoare, "Communicating Sequential Processes", CACM 1978 <https://doi.org/10.1145/359576.359585>.
[^csprng]: RFC 8439 <https://www.rfc-editor.org/rfc/rfc8439> · NIST SP 800-90A <https://csrc.nist.gov/pubs/sp/800/90/a/r1/final>.
[^ctxswitch]: Boost.Context <https://www.boost.org/doc/libs/release/libs/context/>.
[^dwarf]: DWARF v5 Standard <https://dwarfstd.org/doc/DWARF5.pdf>.
[^ehframe]: LSB exception frames <https://refspecs.linuxfoundation.org/LSB_5.0.0/LSB-Core-generic/LSB-Core-generic/ehframechpt.html>.
[^elf]: System V gABI <https://refspecs.linuxfoundation.org/elf/gabi4+/contents.html>.
[^fatscalar]: R. Ierusalimschy et al., "The Implementation of Lua 5.0" <https://www.lua.org/doc/jucs05.pdf> · Perl SV Internals <https://perldoc.perl.org/perlguts>.
[^fuel]: Wasmtime fuel metering <https://docs.wasmtime.dev/api/wasmtime/struct.Config.html>.
[^fuzzing]: K. Claessen, J. Hughes, "QuickCheck", ICFP 2000 <https://doi.org/10.1145/1806596.1806604>.
[^hashing]: Open addressing with linear probing <https://en.wikipedia.org/wiki/Open_addressing>.
[^immix]: S. M. Blackburn, K. S. McKinley, "Immix: A Mark-Region Garbage Collector with Space Efficiency, Fast Collection, and Mutator Performance", PLDI 2008 <https://doi.org/10.1145/1375581.1375586>.
[^isolate]: Erlang process architecture <https://www.erlang.org/doc/reference_manual/processes.html>.
[^linearscan]: M. Poletto, V. Sarkar, "Linear Scan Register Allocation", TOPLAS 21(5), 1999 <https://www.cs.ucla.edu/~palsberg/course/cs132/linearscan.pdf>.
[^linker]: J. R. Levine, "Linkers and Loaders" <https://linker.iecc.com/>.
[^macho]: OS X ABI Mach-O File Format Reference <https://github.com/aidansteele/osx-abi-macho-file-format-reference>.
[^parataxis]: Acme::Parataxis, "Lightweight Cooperative Fibers" <https://metacpan.org/pod/Acme::Parataxis>.
[^pe]: Microsoft Portable Executable and COFF Specification <https://learn.microsoft.com/en-us/windows/win32/debug/pe-format>.
[^perldocs]: `perlclass` <https://perldoc.perl.org/perlclass> · `perlop` <https://perldoc.perl.org/perlop>.
[^rcgc]: G. E. Collins, "A Method for Overlapping and Erasure of Lists", CACM 3(12), 1960 <https://doi.org/10.1145/367390.367400>.
[^repro]: SOURCE_DATE_EPOCH specification <https://reproducible-builds.org/specs/source-date-epoch/>.
[^riscv]: The RISC-V Instruction Set Manual, Volume I <https://github.com/riscv/riscv-isa-manual>.
[^siphash]: J.-P. Aumasson, D. J. Bernstein, "SipHash: A Fast Short-Input PRF" <https://doi.org/10.1007/978-3-642-34931-7_28>.
[^ssa]: R. Cytron et al., "Efficiently Computing Static Single Assignment Form and the Control Dependence Graph", TOPLAS 1991 <https://doi.org/10.1145/115372.115320>.
[^stackguard]: GCC stack-clash protection <https://gcc.gnu.org/onlinedocs/gcc/Instrumentation-Options.html>.
[^triple]: LLVM Target Triplet documentation <https://llvm.org/doxygen/Triple_8h_source.html>.
[^trialdeletion]: D. F. Bacon, V. T. Rajan, "Concurrent Cycle Collection in Reference Counted Systems", ECOOP 2001 <https://doi.org/10.1007/3-540-45337-7_12>.
[^wasm]: WebAssembly Core Specification <https://webassembly.github.io/spec/core/>.
[^x86]: Intel 64 and IA-32 Architectures Software Developer’s Manual <https://www.intel.com/content/www/us/en/developer/articles/technical/intel-sdm.html>.
