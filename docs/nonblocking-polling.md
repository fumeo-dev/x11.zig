# Non-blocking input and event loops

`Client` supports non-blocking input polling while retaining its existing
blocking `wait()` and `waitEvent()` methods. The feature is input-only: the
library does not change socket descriptor flags, and `flush()` can still block
while writing queued requests.

## Basic request polling

`send()` queues a request but does not flush it. Explicitly call `flush()` when
the request should be transmitted. `poll(cookie)` then checks the Inbox first
and returns the next completed typed result, or `null` while the request is
still pending. It performs at most one non-blocking read when more input is
needed. Multiple-response requests return one reply per call and eventually
return `.done`, following the same response ownership rules as `wait()`.

```zig
const cookie = try client.send(request);
try client.flush();

if (try client.poll(cookie)) |response| {
    defer response.deinit();
    // Inspect response.result.
}
```

## Event-loop integration

Use `socketHandle()` to register the connection for read readiness with the
application's event loop. The returned handle is borrowed; the Client's
Connection remains its sole I/O owner. Do not read, write, close, duplicate,
or change flags on the handle. Unregister it before calling `Client.close()`.

After a readability notification, repeatedly call `pollInput()` until it
returns `false`. Each `true` means one available input chunk was consumed and
all complete packets in that chunk were routed. `pollInput()` does not decode
replies or transfer events. Then drain events with `pollEvent()` and check the
Cookies whose results the application is interested in with `poll(cookie)`.

Call `pollInput()` once immediately after registering the handle as well. This
also processes bytes that may already be buffered in `Stream.Reader`, including
bytes read ahead by the handshake or an earlier blocking operation. With an
edge-triggered readiness source, drain until `false` before waiting for another
readability notification; when imposing a work budget, schedule the remaining
drain yourself rather than waiting for a new edge.

`pollEvent()` first transfers an already queued event. If none is queued, it
performs one non-blocking input read and returns the oldest newly queued event
or `null`. Polling an event never bypasses replies or X11 errors: all packet
kinds share the same ordered stream and are routed through Inbox.

## Blocking behavior and limits

`poll()`, `pollEvent()`, and `pollInput()` never flush output or queue the
`GetInputFocus` synchronization request used by some blocking waits. Callers
must explicitly flush requests. A no-reply request or a multiple-response
request without a final-reply discriminator may remain pending until later
input establishes completion; use `wait()` when its automatic synchronization
behavior is needed.

A zero-deadline read can be unavailable for a custom `std.Io` implementation.
In that case polling reports `PollUnavailable` without failing the Client, and
the blocking API remains available. Allocation failure while retaining a
packet preserves the staged input for retry. Other transport, EOF, and framing
errors follow the Client's normal sticky-failure behavior.

Non-blocking output and full backpressure-safe use of `flush()` are outside the
current API contract.
