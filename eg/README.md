# Runnable Brocken examples

These are real Brocken source programs, not Perl drivers around the compiler. Each one compiles, links, and runs from a checkout.

| Example | What it shows | Run it |
| --- | --- | --- |
| `fibers.brocken` | `fiber_create` / `fiber_yield` / `fiber_call`, plus `fiber_await` from the caller | `perl bin/bkn run eg/fibers.brocken` |
| `channels.brocken` | Bounded `chan_create` / `chan_send` / `chan_recv` / `chan_try_send` / `chan_close` | `perl bin/bkn run eg/channels.brocken` |
| `ffi.brocken` | Calling the real C `abs` symbol through `Brocken::libc` | `perl bin/bkn run eg/ffi.brocken` |

To build instead of run, pass `-o`:

```sh
perl bin/bkn build -o fibers eg/fibers.brocken
```

Fibers and `Brocken::libc` are native-only: Wasm lowers `libc` to a null pointer and rejects fibers at compile time. The examples above are therefore host programs.

## Verifying all examples

`run_examples.pl` compiles each example into a temporary executable, runs it, and compares its exit status and stdout with the values pinned in `Brocken::Examples`:

```sh
perl eg/run_examples.pl
prove -Ilib t/60000_examples/60000_examples.t
```
