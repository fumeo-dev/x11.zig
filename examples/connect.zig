const std = @import("std");
const x11 = @import("x11");

pub fn main(init: std.process.Init) !void {
    const tmpdir = init.environ_map.get("TMPDIR") orelse
        return error.MissingTmpDir;

    var socket_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const socket_path = try std.fmt.bufPrint(
        &socket_path_buffer,
        "{s}/.X11-unix/X0",
        .{tmpdir},
    );

    var client = try x11.Client.open(
        init.gpa,
        init.io,
        .{ .unix = socket_path },
    );
    defer client.close();

    const first = try client.send(
        x11.protocol.xproto.GetInputFocus{},
    );

    const second = try client.send(
        x11.protocol.xproto.GetInputFocus{},
    );

    try client.flush();

    var second_response = try client.wait(second);
    defer second_response.deinit();

    switch (second_response.result) {
        .reply => |reply| std.debug.print(
            "Second request: focus window = {d}\n",
            .{reply.focus},
        ),
        .x11_error => |err| {
            std.debug.print("X11 error: {d}\n", .{err.code});
            return error.X11RequestFailed;
        },
    }

    var first_response = try client.wait(first);
    defer first_response.deinit();

    switch (first_response.result) {
        .reply => |reply| std.debug.print(
            "First request: focus window = {d}\n",
            .{reply.focus},
        ),
        .x11_error => |err| {
            std.debug.print("X11 error: {d}\n", .{err.code});
            return error.X11RequestFailed;
        },
    }

    std.debug.print("Client round-trip successful.\n", .{});
}
