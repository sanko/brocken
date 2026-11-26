# Runnable Brocken examples

These are real Brocken source programs, not Perl drivers around the compiler. Each one compiles, links, and runs from a checkout.

| Example | What it shows | Run it |
| --- | --- | --- |
| `fibers.brocken` | `fiber_create` / `fiber_yield` / `fiber_call`, plus `fiber_await` from the caller | `perl bin/bkn run eg/fibers.brocken` |
| `channels.brocken` | Bounded `chan_create` / `chan_send` / `chan_recv` / `chan_try_send` / `chan_close` | `perl bin/bkn run eg/channels.brocken` |
| `ffi.brocken` | Typed Affix declarations calling the real C `abs` symbol | `perl bin/bkn run eg/ffi.brocken` |

To build instead of run, pass `-o`:

```sh
perl bin/bkn build -o fibers eg/fibers.brocken
```

Fibers are native-only, and Affix declarations name native shared libraries, so the examples above are host programs. On Wasm there is no CRT to route `libc()`/`libm()` to: those declarations fold to zero, preserving the runtime's managed-arena fallbacks. Importing arbitrary native symbols into a Wasm module is not supported yet.

## Verifying all examples

`run_examples.pl` compiles each example into a temporary executable, runs it, and compares its exit status and stdout with the values pinned in `Brocken::Examples`:

```sh
perl eg/run_examples.pl
prove -Ilib t/60000_examples/60000_examples.t
```
