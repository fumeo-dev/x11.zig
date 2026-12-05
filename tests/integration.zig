const std = @import("std");
const x11 = @import("x11");

pub fn main(init: std.process.Init) !void {
    var client = try x11.Client.open(
        init.gpa,
        init.io,
        .{ .unix = "/tmp/.X11-unix/X99" },
    );
    defer client.close();

    const roots = client.setup.roots orelse return error.NoScreens;
    if (roots.len == 0) return error.NoScreens;
    const root = roots[0].root;

    const geometry_cookie = try client.send(x11.protocol.xproto.GetGeometry{
        .drawable = root,
    });
    const focus_cookie = try client.send(x11.protocol.xproto.GetInputFocus{});

    try client.flush();

    // Wait in reverse order to exercise sequence association over a real stream.
    var focus = try client.wait(focus_cookie);
    defer focus.deinit();
    if (focus.result != .reply) return error.GetInputFocusFailed;

    var geometry = try client.wait(geometry_cookie);
    defer geometry.deinit();
    if (geometry.result != .reply) return error.GetGeometryFailed;
    if (geometry.result.reply.width == 0 or geometry.result.reply.height == 0) {
        return error.InvalidRootGeometry;
    }

    // Send after earlier replies have been consumed so wait() must queue
    // GetInputFocus to establish completion of this no-reply request.
    const map_cookie = try client.send(x11.protocol.xproto.MapWindow{
        .window = root,
    });
    var mapped = try client.wait(map_cookie);
    defer mapped.deinit();
    if (mapped.result != .success) return error.MapWindowFailed;
}
