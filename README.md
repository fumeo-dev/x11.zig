# x11.zig

A modern Zig-native X11 client library.

## Status

Early development.

## Goals

- Provide a modern, Zig-native interface to X11.
- Provide direct access to the X11 protocol without requiring Xlib or XCB.
- Offer useful abstractions and quality-of-life improvements without hiding X11 concepts and semantics.

## Quick Start

The following example opens a connection, sends a typed `GetInputFocus`
request, and waits for its reply. Replace the socket path with the endpoint
used by your X server.

```zig
const std = @import("std");
const x11 = @import("x11");

pub fn main(init: std.process.Init) !void {
    var client = try x11.Client.open(
        init.gpa,
        init.io,
        .{ .unix = "/tmp/.X11-unix/X0" },
    );
    defer client.close();

    const cookie = try client.send(x11.protocol.xproto.GetInputFocus{});
    var response = try client.wait(cookie);
    defer response.deinit();

    switch (response.result) {
        .reply => |reply| std.debug.print(
            "Input focus window: {d}\n",
            .{reply.focus},
        ),
        .x11_error => |err| {
            std.debug.print("X11 error: {d}\n", .{@intFromEnum(err.code)});
            return error.X11RequestFailed;
        },
    }
}
```

`Client.send()` queues a request and returns a request-specific `Cookie`.
`Client.wait()` uses that Cookie to return the matching typed reply or X11
error. A response owns any decoded memory and must be deinitialized.

Use `Client.openWithOptions()` to select the wire byte order or provide an
authorization protocol name and its data. `Client.waitEvent()` returns owned
raw event packets; decode them with the corresponding `protocol.xproto` event
type.

For environment-based setup, `DisplayDiscovery` resolves `DISPLAY` and the
matching Xauthority record, then supplies the same explicit endpoint and
handshake options:

```zig
var discovered = try x11.DisplayDiscovery.discover(
    init.gpa,
    init.io,
    init.environ_map,
);
defer discovered.deinit();

var client = try x11.Client.openWithOptions(
    init.gpa,
    init.io,
    discovered.display,
    .{
        .authorization_protocol_name = discovered.authorization_protocol_name,
        .authorization_protocol_data = discovered.authorization_protocol_data,
    },
);
defer client.close();
```

The discovery result owns its strings and authorization bytes. It may be
deinitialized after `Client.openWithOptions()` returns.

## Ownership and threading

An initialized `Client` owns its connection, setup response, and internal
Inbox. A `Client` is single-threaded and must not be copied while it is open.
`close()` is idempotent and does not flush queued output.

`Client.send()` queues a request without explicitly flushing it. Call
`Client.flush()` when you need to send buffered requests before waiting.
Cookies are lightweight and copyable, but all copies share the same request
lifecycle. A Cookie becomes invalid after its terminal result or after it is
discarded; `Client.discard()` does not cancel the request on the X server.

Responses and events own their decoded or raw data and must be deinitialized
with `deinit()`. They may outlive the `Client`, provided the allocator used to
create them remains alive. `Client.waitEvent()` returns an owned raw event
packet; decode its bytes with the matching `protocol.xproto` event type and
its recorded byte order, then deinitialize the event when finished.

## Documentation

- [Protocol definition strategy](docs/decisions/0001-protocol-definitions.md):
  the selected source-of-truth and generation model for protocol declarations.
- [Extension protocol architecture](docs/decisions/0002-extension-protocol.md):
  extension discovery, typed requests, event/error decoding, and BIG-REQUESTS scope.
- [Non-blocking polling](docs/decisions/0003-nonblocking-polling.md):
  poll semantics, transport readiness, and incremental input framing.
- [Non-blocking polling guide](docs/nonblocking-polling.md):
  request polling and external event-loop integration.
- [Architecture](docs/architecture.md): module responsibilities, request
  lifecycle, sequence tracking, and ownership invariants.
- [Testing](docs/testing.md): test discovery, unit and integration checks,
  known gaps, and validation practices.
- [Contributing](CONTRIBUTING.md): project principles and contribution workflow.

## License

x11.zig is licensed under the MIT License. See [LICENSE.txt](LICENSE.txt) for details.
