# Testing tempus

All code is pure Zig 0.17.1 using only the Zig standard library and native OS
interfaces. No third-party libraries, vendored reference implementations, or
linked libraries are allowed, including in tests and examples. Development
tooling stays separate from the library.

## Layout and style

- Put tests in `tests/<area>-test/*.zig` and import each file from
  `tests/main.zig`, Tachyon-style. Library sources contain no test blocks.
- Keep every file at or under 500 lines. Use short comments that explain why,
  not what. Do not use emojis.
- Test only public behavior through caller-owned state. Share test-only
  fakes through `tests/support.zig`, not the library.

## Red-green loop

For every implementation, feature, or bug fix, specify first a deterministic
failing test for the intended reason, then make the minimal change, then refactor
and rerun. Steps:

1. Write the smallest deterministic test that fails for the intended reason.
   Run it and confirm the failure is the missing behavior, not a setup error.
2. Make the minimal change that addresses that failure. Do not fix adjacent
   problems in the same step.
3. Refactor only with the suite green, then rerun the focused test and the full
   suite. Keep Debug and ReleaseSafe green.
4. No implementation, feature, or bug fix lands before its failing test.

## Determinism

- Prefer caller-supplied `std.Io` and `std.Io.Threaded` to a second pool; do not
  create one inside the library or tests. The executor is an explicit parameter.
- Drive completion, cancellation, and overload with manual gates, fixed seeds,
  and injected clocks. Avoid sleeps, wall-clock assertions, real network I/O,
  and host state. Loopback tests use an ephemeral listener only.
- Bound every wait and retry so a regression fails instead of hanging.
- In the pinned Zig 0.17.1 `std.Io` and `std.Io.Threaded`, `std.Io.async` may
  execute immediately on the caller under saturation, including inline. On a
  fresh `std.Io.Threaded` backend with `async_limit = .nothing`, it runs inline
  for nonblocking work. Distinguish inline task completion from a Tempus user
  callback deferred to a later loop turn. Never use `std.Io.async` to offload
  blocking loop work.
- `std.Io.concurrent` must use an explicit bounded `concurrent_limit` (for the
  overload test, `.limited(1)`). When the slot is held by a gated busy task, a
  new submission is rejected before acceptance with `error.ConcurrencyUnavailable`:
  no callback runs, the call does not wait on the loop, and the caller may
  resubmit later.
- Preserve loop-thread completion and cancellation/lifetime semantics: a handle
  stays valid until its terminal state is observed, and cancellation never
  races lifetime release.

## Red-green concurrency scenarios

Each failing test below must be deterministic and prove one contract.

- **Cancellation race**: submit an operation, release it against a completion
  gate, and cancel on another gate. Assert exactly one terminal outcome and no
  use-after-free. Red: old path double-completes or frees while a waiter still
  reads. Minimal change: linearize completion and cancellation into one terminal
  transition. Rerun both orderings.
- **Inline completion**: use a fresh `std.Io.Threaded` backend with
  `async_limit = .nothing` and a nonblocking task so `std.Io.async` executes
  inline on the caller. Assert the inline task completes and that the Tempus
  user callback is deferred to a later loop turn. Red: code blocks the loop
  thread, requires deferred task completion, or conflates inline task completion
  with the deferred user callback. Minimal change: accept inline task completion
  on the same path while scheduling the user callback on a later loop turn.
- **Overload**: configure `std.Io.concurrent` with `concurrent_limit = .limited(1)`
  and hold a gated busy task, then submit another. Assert the submission is
  rejected before acceptance with `error.ConcurrencyUnavailable`, invokes no
  callback, does not wait on the loop, and may be resubmitted by the caller
  after the slot completes. Red: submission queues without bound, blocks the
  loop, or invokes a callback for rejected work. Minimal change: reject the
  limit before acceptance, propagate the error, and let the caller resubmit.
- **Shutdown**: start active and queued work, then shut down. Assert queued work
  is cancelled or drained, shutdown returns only after outstanding tasks reach
  a terminal state, and no callback or release runs afterward. Red: late
  completion touches freed state. Minimal change: track and join/cancel before
  returning.
- **Deterministic scheduling**: replay the same gate and seed sequence twice and
  assert identical outcomes and ordering. Red: timing-dependent assertion flakes
  under a forced gate order. Minimal change: remove ambient timing and make the
  ordering explicit.

## Commands

`nix develop` (default shell), `nix develop .#musl` (Linux musl shell), and
`direnv allow` (optional `.envrc` selection) are available now for the pinned Zig
0.17.1 shell. These Zig checks are future commands and apply once the build
exists:

```sh
zig fmt --check .
zig build check
zig build test       # full suite over tests/main.zig
```

See [CONTRIBUTING.md](CONTRIBUTING.md) for the checks that work in the current
setup-only tree.
