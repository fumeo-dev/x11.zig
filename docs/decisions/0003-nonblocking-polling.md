# ADR 0003: Non-blocking request and event polling

- Status: Accepted
- Issue: [#36](https://github.com/fumeo-dev/x11.zig/issues/36)
- Accepted via: [PR #65](https://github.com/fumeo-dev/x11.zig/pull/65), merge commit `2529d187791206b2633f54a9cfe7899232c78c97`
- Date: 2026-12-21

## Context

`Client.wait(cookie)` and `Client.waitEvent()` currently block when they need
more server input. An application that already owns an event loop needs to
inspect completed request results and events without blocking that loop.

Replies, X11 errors, and events arrive on one ordered byte stream. The current
`Inbox.receive(reader)` reads a complete 32-byte header and then the complete
payload with `readSliceAll()`. That is appropriate for the blocking path, but a
polling path must preserve the header and payload across calls when only part
of a packet is available.

The `Connection` already owns the stream and its `Stream.Reader`. That reader
may contain bytes read ahead during the handshake or a previous blocking
operation. A readiness path that reads directly from the socket without first
consuming those buffered bytes would skip or reorder input.

## Decision

Keep the public blocking API and add a separate non-blocking input path. The
polling path never writes requests, never flushes the writer, and never queues
a synchronization request implicitly.

### Public API contract

Add the following `Client` operations:

- `poll(cookie)` checks the Cookie's queued state first. When the result is
  already available, it returns and consumes the same owned typed response
  that `wait(cookie)` would return. If the request is still pending, it
  performs at most one non-blocking input read, routes all complete
  packets in that read, checks the Cookie again, and returns `null` if the
  result is still pending. A partially received packet also leaves the result
  pending and returns `null`.
- `pollEvent() !?Event` transfers the oldest queued event immediately. If the
  event queue is empty, it performs at most one non-blocking input read, routes
  every complete packet from that read (including replies and errors), then
  returns the oldest newly queued event or `null`.
- `pollInput() !bool` performs one non-blocking input read and feeds any bytes
  into the Inbox. It returns `true` when bytes were consumed and `false` when
  no bytes were available. It does not decode typed responses or transfer
  events. Calling it repeatedly until it returns `false` drains the input
  currently available to the process and supports edge-triggered readiness
  loops; an application may impose its own work budget and resume draining
  without waiting for another edge notification.
- `socketHandle() !std.Io.net.Socket.Handle` returns the borrowed socket handle
  for readiness registration by an external event loop. The handle remains
  valid only while the Client is open. It is not transferred to the caller.

`poll()` and `pollEvent()` do not call `flush()` and do not queue the ordinary
`GetInputFocus` synchronization request used by `wait()` for no-reply and
multiple-response requests. Applications must explicitly call `flush()` to
send queued requests. A no-reply or multiple-response request whose completion
requires a later progress packet can therefore remain pending under polling
until the server sends more input; callers that want the blocking synchronization
behavior can use `wait()`.

The response ownership and decode rules remain identical to `wait()`:
allocation failure while decoding leaves the raw packet queued for retry,
request-local decode errors abandon only that Cookie, X11 errors are returned
with their Cookie, and fatal stream/framing failures transition the Client to
its existing failed state. No-data and incomplete-packet results do not fail
the Client. A timed-read capability failure is reported as `PollUnavailable`
and does not poison the connection; the existing blocking methods remain
available.

### Transport readiness stays in Connection

`Connection` remains the owner of the stream and socket handle. Add a
`readAvailable(destination)` operation that:

1. Copies unread bytes from `stream_reader.interface.buffered()` into the
   caller's destination and consumes exactly those bytes with `Reader.toss()`.
2. Only when the reader has no buffered bytes, performs a zero-deadline
   `Io.Operation.NetRead` through `Io.operateTimeout()` using the owned socket
   handle.
3. Reports no data for the timeout result, returns the bytes read when the
   operation succeeds, and reports end-of-stream or transport errors normally.

This uses the supplied `Io` interface rather than changing descriptor flags or
calling platform syscalls directly. `Io.operateTimeout()` can report
`ConcurrencyUnavailable` when an `Io` implementation cannot perform a timed
operation; `Connection` maps that capability limitation to `PollUnavailable`
for the polling API. The precise timed-read behavior must be covered by tests
against `std.testing.io` (the threaded backend) and documented for custom `Io`
implementations.

`Client.socketHandle()` exists only so an application event loop can register
read readiness. Callers must not read from, write to, close, duplicate, or
change flags on that handle. `Connection` remains the only owner that performs
stream I/O. The handle is target-defined through `std.Io.net.Socket.Handle`,
not hard-coded as `std.posix.fd_t` in the public signature.

The first documented integration path uses a readiness source configured for
read events. On notification, call `pollInput()` until it returns `false`, then
consume queued events with `pollEvent()` and request results with `poll(cookie)`.
Call `pollInput()` once after registering the handle as well, so bytes already
buffered by an earlier blocking read are not dependent on a future kernel
readiness notification. `flush()` remains the existing potentially blocking
write operation; non-blocking output is outside Issue #36.

### Incremental framing remains part of Inbox

Do not add a second packet router or make Inbox own a socket. Extend Inbox's
existing framing path with one in-progress packet state:

- A fixed 32-byte header buffer and a count of header bytes received.
- After a complete header is available, validate packet length against
  `max_packet_size` before advancing sequence state or allocating payload
  storage.
- For retained replies, errors, and events, allocate the complete packet once
  and copy payload fragments into that owned buffer until complete.
- For a response belonging to a discarded request, retain only the remaining
  byte count and drain fragments without allocating a packet payload.
- Once a packet is complete, route it through the existing response entry or
  event queue, then continue parsing any remaining bytes from the same read.

The existing blocking `Inbox.receive(reader)` must use this same framing state
and parser. It reads only the number of bytes needed to complete the current
packet, so `wait()` and `waitEvent()` retain their blocking behavior without a
second parser implementation. This also allows a blocking wait to finish a
packet that an earlier poll left incomplete.

If a caller discards a Cookie while its response payload is being accumulated,
Inbox must release the partial payload buffer and switch that in-progress
response to drain-only mode. A header that has not completed yet is handled by
the ordinary discarded-entry routing once its sequence becomes known. Events
are unaffected by Cookie discard. EOF during a partial header or payload is a
fatal truncated stream, consistent with the current sticky transport-failure
contract.

The parser continues to reconstruct each packet's sequence exactly once,
validate the total packet size before allocation, and preserve the order of all
replies, errors, and events. The existing `std.Deque` queues and request map
remain the only routing stores.

## External event-loop usage

The API is independent of a particular loop library. An application obtains
the borrowed handle while the Client is open, registers it for readability,
and uses the polling methods in the event callback. It should drain
`pollInput()` until `false` before waiting for another readiness notification;
then it can retrieve all queued events and any request responses it cares
about. It must unregister the handle before `Client.close()` and must not
perform socket I/O through the handle itself.

Request submission remains explicit: call `send()`, then `flush()` when the
application is ready to transmit buffered requests. Because `flush()` can
block, this ADR does not claim that the entire Client API is safe to call from
a strictly non-blocking callback under arbitrary backpressure. Non-blocking
output would require its own design for partial writes and writer-buffer
ownership.

## Alternatives considered

### Set the socket descriptor to non-blocking mode

Rejected. Descriptor flags are transport state shared with the stream reader
and any duplicated handle. Changing them would alter the behavior of existing
blocking operations and introduce restoration and ownership questions.

### Call `recv` or `poll` directly from Connection

Rejected. It would bypass the caller-supplied `Io` implementation and duplicate
platform-specific syscall behavior already represented by Zig's `std.Io`
network operations.

### Leave `Inbox.receive(reader)` as the only parser

Rejected. `readSliceAll()` cannot preserve partial headers or payloads when a
poll call returns. Retrying it on a later call would lose track of bytes already
consumed from the stream.

### Add a separate Framer that routes packets into Inbox

Rejected. The current Inbox already owns sequence reconstruction, packet
length validation, response queues, event queues, and discarded-request
routing. A second framing component would duplicate state and require another
ownership boundary. Incremental input state belongs inside Inbox and feeds its
existing routing path.

### Make Inbox own the socket

Rejected. This would couple raw packet routing to transport lifecycle and break
the established Connection/Inbox boundary.

## Consequences

- The blocking `wait()` and `waitEvent()` APIs remain available and retain their
  synchronization and flushing behavior.
- Polling is non-blocking for input only. Request submission still requires an
  explicit flush, which can block.
- Custom `Io` implementations that cannot perform a timed `NetRead` report
  `PollUnavailable`; callers can continue using the blocking API.
- The public borrowed socket handle introduces a deliberate event-loop
  integration point while preserving Connection ownership of all I/O.
- Inbox gains bounded partial-header and partial-payload state, including the
  discard-while-in-flight case. Tests must exercise allocation cleanup and
  fragmented input as well as ordinary complete packets.

## Validation plan

Tests must cover:

- A queued response and queued event being returned without any transport read.
- No data available, a partial header split across calls, and a payload split
  across calls at multiple boundaries.
- Several complete packets in one input chunk, including interleaved replies,
  X11 errors, and events for different request sequences.
- Both byte orders for sequence reconstruction and length decoding.
- Discard before a header completes and discard while a retained response
  payload is partially accumulated; both must drain the remainder without
  leaking or retaining abandoned packet storage.
- Oversized and malformed packet headers, EOF in a partial packet, and
  allocation failures after input has been consumed.
- Blocking `wait()`/`waitEvent()` completing a packet previously left partial
  by polling, and polling after a blocking reader has buffered bytes.
- Timed-read no-data behavior and socket readiness integration using
  `std.testing.io` and a local loopback stream.
