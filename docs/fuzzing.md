# Fuzzing and Failure Minimization

`Brocken::Fuzz` generates deterministic Brocken programs, compiles and runs them, and reports any mismatch between the
simulated result and the emitted executable. `bin/fuzz_runner.pl` is the command-line driver. Two workflows are
supported: finding failures and reducing them to a small reproducer.

## Case IDs

Every generated case has a compact reversible identifier. It is the information needed to regenerate the exact same
program later, without storing the source:

| Profile | Bytes | Layout |
|---|---:|---|
| `general` | 10 | `V` seed, `V` case number, `C` max ops, `C` max vars |
| `eh` | 11 | the general layout plus one `C` profile byte (id `1`) |
| `wide` | 11 | the general layout plus one `C` profile byte (id `2`) |

`Brocken::Fuzz::encode_case_id` and `Brocken::Fuzz::decode_case_id` are the canonical codec. A reported ID always
includes the profile, so an EH or wide case can be replayed without remembering to pass its `--profile` flag. The
generator sorts every hash-derived name list, so the same tuple produces the same source in every process regardless of
Perl's hash seed.

```perl
use Brocken::Fuzz;

my $id = Brocken::Fuzz::encode_case_id( 20260713, 4, 20, 5, 'eh' );
my ( $seed, $case_num, $max_ops, $max_vars, $profile ) =
    Brocken::Fuzz::decode_case_id($id);
```

## Finding and replaying failures

```sh
# Run a seeded batch of exactly 200 cases.
perl bin/fuzz_runner.pl --count 200 --seed 20260713

# Run the EH profile until a failure is found or the time limit expires.
perl bin/fuzz_runner.pl --profile eh --time-limit 300

# Run the wide profile to exercise full-width stringification and f64-to-128 conversion.
perl bin/fuzz_runner.pl --profile wide --count 200 --seed 20261122

# Replay one reported case.
perl bin/fuzz_runner.pl --id 0102030405060708090a
```

`--count` runs the whole batch, prints a pass/fail summary, and exits `1` if any case failed. `--id` exits `0` when the
case passes and `1` when it fails. The failure report includes the full source and the exact reason: mismatch, compile
failure, codegen failure, link failure, or execution failure.

An execution failure reported as `Exec: spawn failed: Inappropriate I/O control operation` is not automatically a host
flake. Confirm it by running the emitted executable directly (or under a debugger) before dismissing it: a past Windows
case produced that diagnostic but was a deterministic access violation caused by a register-liveness interval ending
before a post-label use in the entry epilogue. Encoded IDs are tied to the generator that produced them, so replay the
ID from the failure report instead of relying on an old example.

### Whole-function promotions

The lowerer decides native-slot promotions from the whole function before lowering any statement. A `bool` that is widened
by a later assignment is boxed from its declaration or parameter entry onward, in free subroutines and methods alike, so
an earlier array, field, or call read keeps the full value.
The oracle cannot discover that from the assignment it is currently simulating, so `generate_program` generates a
candidate, parses it with the compiler's own front end, and asks `Brocken::Katsuro::Lowerer::_scan_promotions` which
slots would be promoted. It then replays generation with those slots already promoted.

Every generator `rand()` draw goes through `Brocken::Fuzz::_rand`, which counts draws. The replay starts from the saved
draw count and the global stream is restored to the first pass's end, so discovering a promotion never changes the
source or expected value of the next case in the batch. The replay converges on the promotion set of the source it
finally emits; generation is bounded to a small number of passes.

The oracle also mirrors the compiler's numeric rules, including Perl-style stringification of native one-bit false values,
truncation-toward-zero `fptosi`, exact IEEE-field float-to-128 conversion with saturation, ternary and short-circuit
result widening, and cancellation-free signed 128-to-`f64` conversion. It keeps a float marker on integral-looking `f64`
results so an integer destination still takes the float conversion path, and it renders boxed `f64` with the runtime's
`%.1f`. A divide by zero inside a callee aborts that call with a zero return value while the caller continues; only a
top-level divide by zero ends the generated program. A mismatch from one of these paths is therefore treated as a
compiler bug rather than an oracle drift.

The `wide` profile adds `f64` sources that are converted into `i128`/`u128` slots, from both decimal literals and runtime
values (including `builtin::nan()` and `builtin::inf()`). Their expected text comes from the same IEEE-field conversion
the compiler uses, so the 2**64 split, truncation toward zero, and saturation are all asserted. The `f64` values are not
printed directly: the runtime's software float formatter diverges from the oracle's `%.1f` at full width, so only their
exact integer conversions are compared.

## Failure signatures

Minimization must not "reduce" a bug into a different bug. Before reducing, the runner records a **failure signature**:
the result's status, a normalized form of its reason, both the expected and observed result fields (`expected`,
`exp_stdout`, `exp_stderr`, `got`, `got_stdout`, and `got_stderr`) when present, and a source anchor listing the
observable statements (`exit`, `return`, `say`, `print`, `die`, `warn`, `throw`) in the program.

Normalization of the reason deliberately erases:

- decimal, hexadecimal, and floating-point constants,
- quoted strings,
- generated variable names (`$v1`, `$l2`, `@a`, `%h`),
- source locations and file paths.

The expected and observed fields are kept exactly. Without the expected side, a reducer could change the oracle's own
expectation while keeping the observed value and return a "reproducer" that no longer exercises the original
disagreement. Without the observed side, an empty program that exits `0` would be accepted as a reduction of any
wrong-exit-code mismatch. Keeping both pins the exact disagreement.

The anchor also keeps the expression of `exit` and `return`, not just the keyword. Otherwise `exit $wrong_value;` could
shrink to `exit 0;` while preserving the observed code and destroying the mismatch. Output producers keep just the
keyword because `exp_stdout`/`exp_stderr` already pin their payloads.

Thus these two results share one signature:

```text
fail|Expected 3 (masked 3), got 234|expected="3"|got="234"|anchor=exit $v
fail|Expected 9 (masked 9), got 234|expected="9"|got="234"|anchor=exit $v
```

but a result with `got="17"`, a changed `expected`, or a deleted `exit` does not. A `fail` result never matches a
`compile_fail` result. The internal helper is `Brocken::Fuzz::_failure_signature($result, $source)`; passing the source
is what adds the anchor.

## Minimizing a failing case

```sh
perl bin/fuzz_runner.pl --minimize 0102030405060708090a

# Cap the work for a particularly large generated program.
perl bin/fuzz_runner.pl -m 0102030405060708090a --max-tests 200 --max-rounds 10
```

`--minimize` regenerates the original program from the case ID, confirms that it fails, then repeatedly rewrites the
source. A rewritten source is kept only when its failure signature is identical to the baseline. The command prints the
baseline failure, the signature, the number of candidate tests, and the minimized source. It exits `1` because the
original case is a failing case; a passing case exits `0`.

`--id` and `--minimize` are mutually exclusive.

### Reduction passes

Each round applies three passes, restarting a pass whenever it succeeds:

1. **Chunk deletion.** Statements are removed one at a time. A line that opens a brace starts a chunk that continues
   until its brace balance returns to zero, so a whole `sub`, `try`, or `if` body is removed atomically. Braces inside
   string literals are ignored.
2. **Assignment simplification.** The right-hand side of one simple assignment is replaced with `0`. Operators such
   as `==`, `+=`, and `<=` are excluded, so only plain assignments are considered.
3. **Literal simplification.** One numeric literal is replaced with `0` and then `1`; one string literal is replaced
   with the empty string of the same quote style. Identifiers such as `i64` or `$v1` are not treated as literals.

After all three passes stop making progress, another round begins, allowing later simplifications to make earlier
chunk deletions viable. The search is bounded by `--max-tests` (default 500) and `--max-rounds` (default 20), and a
seen-set prevents re-testing identical candidates. The result is deterministic for a given case ID and host.

### API

```perl
use Brocken::Fuzz;

my $result = Brocken::Fuzz::minimize_case_id($id, max_tests => 300);

say $result->{source};      # minimized Brocken source
say $result->{signature};   # failure signature that was preserved
say $result->{tests};       # candidate programs compiled/run
say $result->{rounds};      # reduction rounds performed
say $result->{result}{reason};  # failure of the minimized source
```

The returned hash contains:

| Field | Meaning |
|---|---|
| `source` | The smallest source found that preserves the signature. |
| `case_id` | The original case ID, when minimizing by ID. |
| `signature` | The failure signature that every accepted candidate had to match. |
| `tests` | Number of candidate programs tested. |
| `rounds` | Number of reduction rounds run. |
| `baseline` | Full `test_program` result for the original program. |
| `result` | Full `test_program` result for the minimized program. |

To minimize a program that is not tied to a case ID, call the method form:

```perl
my $fuzz = Brocken::Fuzz->new( seed => 1 );
my $result = $fuzz->minimize( {
    source   => $source,
    expected => 3,
} );
```

All keys are passed through to `test_program`, so stdout/stderr expectations and command-line arguments are preserved
during reduction. Only `source` changes.

### Limits and caveats

- The reducer is source-level and syntactic. It does not understand Brocken semantics; it relies on `test_program` to
  reject candidates that no longer reproduce the bug.
- It preserves the failure **class, expected result, observed result, and observable statements**, not the exact
  diagnostic wording. Constants and variable names in the final message may differ, but `expected`, `got`, stdout,
  stderr, and the sequence of `exit`/`say`/`die`-style statements (including exit/return expressions) must match. This
  is why a wrong-exit-code case with an observed code of `0` cannot shrink to an empty program.
- A program whose failure depends on a large literal may keep that literal, because changing it changes the observed
  result and makes the case pass.
- The reducer targets generated programs, which are small and flatly structured. Hand-written programs with macros or
  unusual formatting may reduce less aggressively.
- Every accepted candidate is recompiled and executed, so expensive cases can hit `--max-tests` before reaching a
  global minimum. The result is still a valid reproducer.

## Suggested triage workflow

1. Run a batch and record the reported case ID.
2. Replay it once with `--id` to confirm the failure on your host.
3. Minimize it with `--minimize`.
4. Paste the minimized source into a new regression subtest near the relevant band in `t/50000_fuzz/`.
5. Fix the compiler bug, then confirm both the minimized source and the original case ID pass.
