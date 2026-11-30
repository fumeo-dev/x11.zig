//! X11 MapWindow request (opcode 8).

const std = @import("std");
const protocol = @import("../../../protocol.zig");
const types = @import("../types.zig");

const Endian = std.builtin.Endian;
const Writer = std.Io.Writer;

/// Maps a window.
pub const MapWindow = struct {
    window: types.Window,

    pub const opcode: u8 = 8;
    pub const response_kind: protocol.ResponseKind = .no_reply;
    pub const Reply = void;

    pub fn encode(self: MapWindow, writer: *Writer, byte_order: Endian) !void {
        try writer.writeByte(opcode);
        try writer.writeByte(0);
        try writer.writeInt(u16, 2, byte_order);
        try writer.writeInt(u32, self.window, byte_order);
    }
};

/// Response type associated with this request declaration.
pub const Response = protocol.ResponseFor(MapWindow);

test "encodes MapWindow" {
    var bytes: [8]u8 = undefined;
    var writer = Writer.fixed(&bytes);

    try MapWindow.encode(.{ .window = 0x11223344 }, &writer, .big);

    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 8, 0, 0, 2, 0x11, 0x22, 0x33, 0x44 },
        writer.buffered(),
    );
}
