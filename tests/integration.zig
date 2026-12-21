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

    // Resource IDs share one Client-owned sequence across all resource types.
    const window = try client.allocateResourceId();

    // Create an unmapped window and select Exposure events on it.
    const create_cookie = try client.send(x11.protocol.xproto.CreateWindow{
        .window = window,
        .parent = root,
        .width = 64,
        .height = 48,
        .attributes = .{
            .event_mask = x11.protocol.xproto.CreateWindow.exposure_mask,
        },
    });
    var created = try client.wait(create_cookie);
    defer created.deinit();
    if (created.result != .success) return error.CreateWindowFailed;

    const tree_cookie = try client.send(x11.protocol.xproto.QueryTree{
        .window = window,
    });
    var tree = try client.wait(tree_cookie);
    defer tree.deinit();
    if (tree.result != .reply) return error.QueryTreeFailed;
    if (tree.result.reply.root != root) return error.QueryTreeRootMismatch;
    if (tree.result.reply.parent != root) return error.QueryTreeParentMismatch;
    if (tree.result.reply.children.len != 0) return error.QueryTreeUnexpectedChildren;

    // Mapping the new window must produce a real Expose event.
    const map_cookie = try client.send(x11.protocol.xproto.MapWindow{
        .window = window,
    });
    try client.flush();

    var event = try client.waitEvent();
    defer event.deinit();

    const expose = try x11.protocol.xproto.Expose.decode(
        init.gpa,
        event.bytes,
        event.byte_order,
    );
    if (expose.window != window) return error.UnexpectedExposeWindow;
    if (expose.width == 0 or expose.height == 0) return error.InvalidExposeRegion;

    // The event is delivered while the no-reply MapWindow request is pending.
    // A subsequent wait verifies its completion through the sync barrier.
    var mapped = try client.wait(map_cookie);
    defer mapped.deinit();
    if (mapped.result != .success) return error.MapWindowFailed;
}
