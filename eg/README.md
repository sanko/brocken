# Runnable Brocken examples

These are real Brocken source programs, not Perl drivers around the compiler. Each one compiles, links, and runs from a checkout.

| Example | What it shows | Run it |
| --- | --- | --- |
| `fibers.brocken` | `fiber_create` / `fiber_yield` / `fiber_call`, plus `fiber_await` from the caller | `perl bin/bkn run eg/fibers.brocken` |
| `channels.brocken` | Bounded `chan_create` / `chan_send` / `chan_recv` / `chan_try_send` / `chan_close` | `perl bin/bkn run eg/channels.brocken` |
| `ffi.brocken` | Typed Affix declarations calling the real C `abs` symbol | `perl bin/bkn run eg/ffi.brocken` |
| `isolates.bkn` | `isolate_create` / `isolate_join` fan-out to share-nothing OS threads | `perl bin/bkn run eg/isolates.bkn` |
| `isolate_channels.bkn` | A shared typed `chan` handle passed into two isolates, with scalar results received after both workers are joined | `perl bin/bkn run eg/isolate_channels.bkn` |
| `work_stealing.bkn` | Two shared-memory workers claim job descriptors from per-worker queues, steal from a tail, and run each job in a local fiber | `perl bin/bkn run eg/work_stealing.bkn` |

To build instead of run, pass `-o`:

```sh
perl bin/bkn build -o fibers eg/fibers.brocken
```

Brocken source uses the `.bkn` suffix; `.brocken` remains accepted for older programs. Fibers, isolates, and shared-memory threads are native-only, and Affix declarations name native shared libraries, so these examples are host programs. On Wasm there is no CRT to route `libc()`/`libm()` to: those declarations fold to zero, preserving the runtime's managed-arena fallbacks. Importing arbitrary native symbols into a Wasm module is not supported yet. The isolate examples return scalar `i64` results through `isolate_join` and carry scalar values through a shared typed `chan` handle whose CCB is process-owned on native targets. They do not imply a shared-memory `Thread` API; boxed cross-heap payloads are refused by shared channels rather than left dangling after a worker heap is reclaimed. `work_stealing.bkn` uses the gated shared-memory thread and atomic intrinsics instead: its queues carry scalar job descriptors, and each claiming worker creates its own fiber so no live FCB crosses a thread boundary.

## Verifying all examples

`run_examples.pl` compiles each example into a temporary executable, runs it, and compares its exit status and stdout with the values pinned in `Brocken::Examples`:

```sh
perl eg/run_examples.pl
prove -Ilib t/60000_examples/60000_examples.t
```

The runner mirrors `bkn`'s output-shaping flags, so the same sources can be measured with or without runtime line stripping and DCE:

```sh
perl eg/run_examples.pl --no-strip-runtime-lines --no-dce
perl eg/run_examples.pl --no-strip-runtime-lines --dce
perl eg/run_examples.pl --strip-runtime-lines --no-dce
perl eg/run_examples.pl --strip-runtime-lines --dce
```

It prints each executable's size plus a total, making the effect of each flag easy to compare. The compiler defaults `strip_runtime_lines` on and `dce` off; pass the flags explicitly to compare each combination.
