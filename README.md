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
            std.debug.print("X11 error: {d}\n", .{err.code});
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

## License

x11.zig is licensed under the MIT License. See [LICENSE.txt](LICENSE.txt) for details.
