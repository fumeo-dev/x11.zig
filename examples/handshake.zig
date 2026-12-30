const std = @import("std");
const x11 = @import("x11");

pub fn main(init: std.process.Init) !void {
    var connection = try x11.Connection.connect(
        init.gpa,
        init.io,
        .{ .unix = "/tmp/.X11-unix/X0" },
    );
    defer connection.close();

    var response = try x11.Handshake.perform(
        init.gpa,
        .{},
        &connection,
    );
    defer response.deinit();

    switch (response.status) {
        .success => std.debug.print(
            "Connected to X server (protocol {}.{}).\n",
            .{
                response.protocol_major.?,
                response.protocol_minor.?,
            },
        ),
        .failed, .authenticate => std.debug.print(
            "X11 connection setup failed: {s}\n",
            .{response.reason orelse "unknown reason"},
        ),
    }
}
