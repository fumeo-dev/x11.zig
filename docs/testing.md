# Testing

This document distinguishes test discovery, behavioral coverage, integration
checks, and code coverage. A passing test count is not a coverage percentage.

## Commands

Run from the repository root with the Zig version required by
`build.zig.zon` and CI:

```sh
zig fmt --check .
zig build test --summary all
zig build examples
zig build integration-build
```

`zig build integration-build` compiles the live-server executable without
running it. `zig build integration` executes it and requires an X server on the
selected display. CI starts Xvfb and runs both unauthenticated and
Xauthority-enabled scenarios. Use `zig fmt .` to apply formatting locally;
`zig fmt --check .` verifies formatting without changing files.

## Test layers

### Unit tests

Tests are kept beside the implementation they exercise. They should be
independent of a running X server and should cover protocol data and internal
state transitions deterministically.

The unit-test build root must reference declarations in imported modules so
Zig discovers their tests. This was previously missing: `zig build test`
could build an executable that ran zero tests. PR #44 added declaration
references and fixed fixtures/helpers exposed when the suite was enabled. The
merged PR reported 74/74 passing tests. Re-run the command above on the current
revision; do not treat a historical count as a guarantee for later changes.

The core unit suite exercises:

- `Client`: opening-option validation, required-authorization preflight,
  automatic authorization candidate ordering, transport retry classification,
  default-screen selection, typed
  Cookies, request submission, blocking waits and non-blocking polling,
  multiple-response completion, event transfer, borrowed socket handles,
  errors, ownership, lifecycle transitions, and request-local decode recovery.
- `Connection`: numeric TCP endpoint parsing, no-data timed reads, consuming
  reader-buffered bytes before socket reads, and immediately available socket
  input using `std.testing.io` loopback streams.
- `Inbox`: packet framing, incremental split headers and payloads, multiple
  packets per input chunk, interleaved replies/errors/events, both byte orders,
  blocking completion after partial polling, discard before and during partial
  responses, allocation-failure retry after input consumption, sequence
  reconstruction, FIFO behavior, ownership transfer, and packet-size limits.
- `Handshake`: setup request encoding and setup response parsing.
- `protocol`: shared responses, request-contract checks, and X11 error decoding.
- Core request/event declarations: byte encoding and typed decoding.
- Typed X11 error codes: all 17 core values and lossless preservation of
  unknown core/extension codes; KeyPress modifier, button, and reserved bits.
- `ValueList` and window-attribute requests: mask construction, omitted fields,
  explicit zero values, typed value ordering, and both byte orders.
- `QueryExtension` and Client extension state: padded request names, present
  and absent replies, both byte orders, malformed replies, prefetch/cache
  resolution, foreign metadata rejection, negotiated-opcode submission,
  GenericEvent identification, and outgoing request-size checks.
- Generated `QueryTree`: flat-namespace export, both-byte-order request/reply
  fixtures, empty and non-empty child lists, malformed/truncated lengths,
  allocation failure, and typed Client response retry/deinitialization.
- `Display.Name`: pure display-name parsing, supported protocol prefixes, local and TCP forms, bracketed and unbracketed IPv6, scope identifiers, numeric bounds, and display/screen canonicalization.
- `Display.Resolver`: injected `DISPLAY` lookup, local socket path construction, TMPDIR absolute-path handling, Unix path-length validation, local Unix-first and loopback fallback ordering, explicit Unix transport constraints, concrete numeric TCP targets, per-address DNS candidate/identity pairing, requested-family filtering, IPv4-mapped IPv6 identity normalization, and display/screen retention.
- `Display.Xauthority`: strict record parsing to EOF, FamilyLocal/IPv4/IPv6/FamilyWild matching, file-order selection, canonical display-number matching, configured/default path behavior, missing versus unreadable explicit-file distinctions, exact and excessive file-size boundaries, allocation-failure cleanup, and credential-length validation. Permission-based unreadable-file coverage is skipped when the test process is privileged and the OS therefore permits reading the fixture.
- The pinned XML protocol generator: deterministic output, checked-in output
  freshness, supported request/reply/list/event constructs, and explicit
  rejection of unsupported declarations.

`Connection` now has deterministic loopback coverage for the non-blocking
read path and reader-buffer ordering. Broader connection setup and cleanup
failure paths still need deterministic fixtures where practical. `Display`
is now a namespace. `Display.Name.parse()` is tested independently, and
`Display.Resolver` has deterministic unit tests for target resolution and
candidate construction. The resolver's real DNS ordering, native Termux `TMPDIR` path selection, and
PRoot-visible socket behavior still require environment-specific validation.
`Client.open()` now coordinates candidate ordering, Xauthority policy,
transport retry, setup, and default-screen validation. The ordinary Linux
Xvfb integration target does not prove native Termux:X11/PRoot compatibility.

### X11 integration test

`tests/integration.zig` is an executable scenario, not a Zig `test` block. It
connects to Xvfb and exercises:

- X11 connection setup through `Client.open()`.
- `GetGeometry` and `GetInputFocus`, including waiting in reverse request order.
- Window creation and mapping.
- `QueryTree` on the created window, verifying its root, parent, and empty
  child list through the public typed Cookie/response lifecycle.
- Receipt and decoding of a live `Expose` event.
- Completion of a no-reply `MapWindow` request using the synchronization
  barrier.

The integration executable accepts the optional
`X11_ZIG_INTEGRATION_AUTHORIZATION` environment variable. Its values are
`automatic` (the default), `required`, `none`, `explicit`, `reject-automatic`,
and `reject-explicit`. Explicit modes also require
`X11_ZIG_INTEGRATION_COOKIE_HEX`, a 32-character hexadecimal fixture decoded
to the 16-byte `MIT-MAGIC-COOKIE-1` value. The decoded bytes are owned only
until `Client.open()` returns.

CI runs the public opening path against an access-control-disabled Xvfb server
in automatic and none modes, then against an Xauthority-protected Xvfb server
in automatic, required, and explicit modes. It also supplies an incorrect but
matching automatic cookie and an incorrect explicit cookie, and requires both
attempts to fail with `HandshakeFailed`. These negative cases verify that a
rejected credential is not followed by an unauthenticated endpoint retry.
The explicit success case points `XAUTHORITY` at a nonexistent path, verifying
that explicit credentials bypass authority-file loading. All authority files
and cookies are temporary; credential values are not committed or printed.

The two rejected-credential scenarios run through a cleanup probe that
checks `std.heap.SafeAllocator` for leaked allocations and compares
`/proc/self/fd` counts before and after the failed open. A separate
`cleanup-invalid-screen` run repeats `Client.open()` against `:99.1` when Xvfb
has only screen 0. That forces a successful transport and handshake followed
by `InvalidScreenNumber`, then checks that setup allocations and the connected
socket are released on every attempt. These Linux integration probes exercise
the post-connect error paths without adding test-only hooks to production code.

It complements unit tests; it does not replace deterministic tests for
malformed packets, allocation failures, byte-order handling, or all state
transitions.

## What is not measured

The repository does not currently produce a line-, function-, or branch-
coverage report. Test discovery counts only establish that test blocks were
found and executed. They do not establish how many statements, branches, or
protocol fields were exercised.

Do not publish a coverage percentage until an instrumented test binary has
been run and its profiling data has been processed by a compatible coverage
toolchain. Record the exact Zig version, compiler flags, test command, profile
collection command, and report command so the result is reproducible.

## Known gaps to consider

These are review observations, not a requirement to add a test mechanically
for every declaration:

- `Connection` needs deterministic tests for stream setup, buffer ownership,
  and cleanup failures where the current `std.Io` interfaces permit them.
- The live integration scenario covers local Unix sockets and both
  unauthenticated and Xauthority-protected Xvfb servers. It does not cover TCP
  connections or every server-specific authentication behavior.
- Add big-endian fixtures for every byte-order-sensitive request/reply/event
  encoder or decoder.
- Add malformed and truncated packet tests, especially for server-controlled
  length fields and arithmetic boundaries.
- Ownership tests should cover transferred values that outlive their Client
  and allocation-failure cleanup.
- There is no checked-in fuzz target or repeatable fuzzing workflow yet.

## Test design rules

1. Test externally observable behavior and important invariants, not private
   implementation details solely for line coverage.
2. Keep packet fixtures exact in size; annotate non-obvious wire fields.
3. Exercise both byte orders wherever the wire format depends on byte order.
4. Test malformed/truncated input, length arithmetic, and allocation failure
   paths where relevant.
5. Test ownership transfer and cleanup, including values that outlive the
   Client or Inbox that created them.
6. Use a live X server only for behavior that cannot be tested reliably with
   deterministic reader/writer fixtures.
7. Request declarations own complete X11 packet encoding. Test their wire
   encoders at the protocol layer; do not add Client-side tests that inspect
   encoder output at runtime.
8. For a regression, add the smallest test that would have failed before the
   fix.

## Protocol generator validation

The maintainer-only generator uses Python 3's standard library and has no
runtime or normal-build dependency. Run its checks from the repository root:

```sh
python3 tools/protocolgen/generate.py --check
python3 -m unittest discover -s tools/protocolgen -p 'test_*.py' -v
```

The generator input is a pinned, checked-in excerpt of upstream xcbproto XML.
The generated Zig declarations are compiled and their byte-order fixtures run
as part of `zig build test`. Regeneration is explicit; the build does not
rewrite generated files.

## Native Termux:X11 and PRoot validation

Linux/Xvfb CI does not prove that the socket path visible to native Termux or a
PRoot distribution is correct. Validate those environments separately with
Termux:X11 running and record the Zig version plus the values of `DISPLAY` and
`TMPDIR` (do not record authorization data).

On native Termux, run from the environment where `zig` and the X11 socket are
visible:

```sh
printf 'DISPLAY=%s\nTMPDIR=%s\n' "$DISPLAY" "$TMPDIR"
zig build integration
```

For PRoot, make the Termux shared temporary directory visible to the
container (for example, start the distribution with its shared-tmp option),
then run the same command inside that distribution. Confirm that the socket
path selected by `DISPLAY` is visible in that namespace. The resolver checks
`$TMPDIR/.X11-unix/X<N>` before `/tmp/.X11-unix/X<N>`; it does not create
socket directories or alter permissions. A successful native Termux run and a
successful PRoot run should be recorded separately from Linux CI results.
