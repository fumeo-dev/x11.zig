# Request-submission benchmark

This benchmark establishes a reproducible baseline for the existing
`Client.send()` + `Client.discard()` path. It is separate from the normal build
and CI test targets.

## Run

Use Zig 0.17.1 and start Termux:X11 (or another X server) first. The
benchmark resolves the display number from `DISPLAY` (default `:0`) and tries
these Unix socket locations in order:

1. `$TMPDIR/.X11-unix/XN` (Termux's normal location).
2. `$PREFIX/tmp/.X11-unix/XN` (Termux fallback).
3. `/tmp/.X11-unix/XN` (standard Linux fallback).

Set `X11_SOCKET` to override discovery with an exact socket path.

```sh
zig version
zig build bench -Doptimize=ReleaseFast
```

For example, use this override if the server was started with a custom
`TMPDIR`:

```sh
X11_SOCKET="$TMPDIR/.X11-unix/X0" zig build bench -Doptimize=ReleaseFast
```

The display number is taken from `DISPLAY`, so a server on `:1` uses `XN` with
`N=1` rather than assuming `X0`.

The benchmark executable can be compiled without running it:

```sh
zig build bench-build -Doptimize=ReleaseFast
```

Record the output of `zig version`, the build mode, target, X server/version,
device or machine, and socket configuration with each result. Compare only
measurements made with the same toolchain, optimization mode, server, and
workload.

## Workload and measurement boundaries

Each measured sample contains 256 submissions of `MapWindow` against the
connection's root window. Repeating `MapWindow` on the already-mapped root is
valid and avoids creating resources or generating a reply for every request.
Each returned Cookie is explicitly discarded.

The harness performs three warmup samples and reports the minimum, median,
and maximum of 21 measured samples.

Four stages are reported:

- **Encoding + temporary `Writer.Allocating`:** constructs and deinitializes
  the same temporary allocating writer used by `Client.send()`, and encodes
  one 8-byte `MapWindow` request per operation.
- **`Client.send()` only:** times request submission while storing Cookies in
  a fixed-size stack array; discarding those Cookies happens after the timer.
- **`Client.discard()` only:** prepares the requests before the timer, then
  times only the discard calls.
- **`Client.send()` + `Client.discard()`:** measures the combined public path,
  including request encoding, temporary writer allocation, request
  registration, Cookie construction, buffered writing, and discard handling.

Each stage is timed before flushing. Explicit flushes and a `GetInputFocus`
reply used to establish server progress occur after the timer stops. This
prevents network round-trip time from being counted and lets the Inbox retire
discarded request entries between samples. The send-only and discard-only
stages are separate measurements; their values should not be added and treated
as an exact reconstruction of the combined path because they are separate
batches with normal measurement variation.

The benchmark deliberately does not expose private Client internals merely to
time Cookie construction or request registration in isolation. The separate
stages help identify where submission time is spent, but their medians are not
a precise additive decomposition of the combined path.

This harness establishes a baseline; it does not claim that a particular
implementation is faster. Do not compare its results directly with the
historical one-off numbers in Issue #31 unless the original workload and
environment are reproduced.

## First observed baseline

Recorded 2026-12-20 from one benchmark invocation on Android/Termux using
Termux:X11. The benchmark build was `ReleaseFast` with Zig 0.17.1 (the version
required by the checked-in package and by the validation script). The run used
three warmup samples and 21 measured samples of 256 requests each. Values are
nanoseconds per request; min/median/max are calculated across the 21 batch
measurements.

| Measured stage | Minimum | Median | Maximum |
| --- | ---: | ---: | ---: |
| Encoding + temporary `Writer.Allocating` | 105.77 | 216.65 | 221.15 |
| `Client.send()` + `Client.discard()` | 241.59 | 557.69 | 729.57 |

This is the first observed baseline, not an optimization claim. The supplied
output excerpt did not include the target architecture/OS, exact X socket
path, X server vendor/release, or device model; retain those details with
subsequent runs. The separate measurements added to the harness allow the
submission and discard costs to be examined independently in a later run.

## Termux baseline — X.Org Foundation 12101099

Reported run: Zig 0.17.1, `ReleaseFast`, Termux:X11 / X.Org Foundation server
release `12101099`. Flush and `GetInputFocus` synchronization were outside the
measured regions.

| Measured path | Minimum | Median | Maximum |
| --- | ---: | ---: | ---: |
| Encoding + temporary `Writer.Allocating` | 104.87 ns/request | 105.77 ns/request | 539.96 ns/request |
| `Client.send()` only | 177.59 ns/request | 180.59 ns/request | 289.96 ns/request |
| `Client.discard()` only | 77.23 ns/request | 79.33 ns/request | 83.84 ns/request |
| `Client.send()` + `Client.discard()` | 248.80 ns/request | 253.61 ns/request | 260.82 ns/request |

The earlier combined-path median of 557.69 ns/request is superseded by this
isolated run. Separately measured medians are not strictly additive because
they come from independent timed batches. These results establish a baseline;
they do not by themselves identify an unnecessary operation or justify a
Client lifecycle change. Preserve request ordering, Cookie validation, Inbox
routing, and explicit discard semantics in any subsequent optimization.

### Reproduction workload parameters

The harness uses 3 warm-up batches, 21 measured batches, and 256 requests per
batch. Reported values are normalized to nanoseconds per request and summarize
the sample distribution with minimum, median, and maximum. Flush and the
`GetInputFocus` synchronization barrier are outside the timed regions. The
benchmark is compiled in CI but is not executed there because machine and
server timing varies between runners.
