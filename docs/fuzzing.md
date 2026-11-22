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
includes the profile, so an EH or wide case can be replayed without remembering to pass its `--profile` flag.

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

# Run the wide profile to exercise full-width typed and boxed stringification.
perl bin/fuzz_runner.pl --profile wide --count 200 --seed 20261122

# Replay one reported case.
perl bin/fuzz_runner.pl --id 0102030405060708090a
```

`--count` runs the whole batch, prints a pass/fail summary, and exits `1` if any case failed. `--id` exits `0` when the
case passes and `1` when it fails. The failure report includes the full source and the exact reason: mismatch, compile
failure, codegen failure, link failure, or execution failure.

## Failure signatures

Minimization must not "reduce" a bug into a different bug. Before reducing, the runner records a **failure signature**:
the result's status, a normalized form of its reason, the observed result fields (`got`, `got_stdout`, and
`got_stderr`) when present, and a source anchor listing the observable statements (`exit`, `return`, `say`, `print`,
`die`, `warn`, `throw`) in the program.

Normalization of the reason deliberately erases:

- decimal, hexadecimal, and floating-point constants,
- quoted strings,
- generated variable names (`$v1`, `$l2`, `@a`, `%h`),
- source locations and file paths.

The observed fields are kept exactly. Without them, an empty program that exits `0` would be accepted as a reduction
of any wrong-exit-code mismatch, because both results would normalize to the same "Expected N, got N" wording. Keeping
`got` pins the symptom, while still allowing reductions that leave the final observed value unchanged.

Thus these two results share one signature:

```text
fail|Expected 3 (masked 3), got 234|got="234"|anchor=exit
fail|Expected 9 (masked 9), got 234|got="234"|anchor=exit
```

but a result with `got="17"` does not, and neither does a candidate that deleted the `exit`. A `fail` result never
matches a `compile_fail` result. The internal helper is `Brocken::Fuzz::_failure_signature($result, $source)`; passing
the source is what adds the anchor.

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
- It preserves the failure **class, observed result, and observable statements**, not the exact diagnostic wording.
  Constants and variable names in the final message may differ, but `got`, stdout, stderr, and the sequence of
  `exit`/`say`/`die`-style statements must match. This is why a wrong-exit-code case with an observed code of `0`
  cannot shrink to an empty program.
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
