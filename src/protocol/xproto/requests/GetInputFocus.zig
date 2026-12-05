//! X11 GetInputFocus request (opcode 43).

const std = @import("std");
const protocol = @import("../../../protocol.zig");
const types = @import("../types.zig");

const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

/// Returns the current input focus and revert-to mode.
pub const GetInputFocus = struct {
    pub const opcode: u8 = 43;
    pub const response_kind: protocol.ResponseKind = .single;

    pub const RevertTo = enum(u8) {
        none = 0,
        pointer_root = 1,
        parent = 2,
        _,
    };

    pub const Reply = struct {
        revert_to: RevertTo,
        focus: types.Window,
    };

    pub fn encode(_: GetInputFocus, writer: *Writer, byte_order: Endian) !void {
        try writer.writeByte(opcode);
        try writer.writeByte(0);
        try writer.writeInt(u16, 1, byte_order);
    }

    /// Decodes one complete GetInputFocus reply packet.
    pub fn decode(_: Allocator, bytes: []const u8, byte_order: Endian) !Reply {
        if (bytes.len != 32) return error.InvalidPacket;

        var reader: Reader = .fixed(bytes);

        if (try reader.takeByte() != 1) return error.InvalidPacket;
        const revert_to: RevertTo = @fromBackingInt(@intCast(try reader.takeByte()));

        _ = try reader.takeInt(u16, byte_order); // Wire sequence; Inbox owns sequence tracking.
        if (try reader.takeInt(u32, byte_order) != 0) return error.InvalidPacket;

        const focus = try reader.takeInt(u32, byte_order);
        try reader.discardAll(20);

        return .{
            .revert_to = revert_to,
            .focus = focus,
        };
    }
};

/// Response type associated with this request declaration.
pub const Response = protocol.ResponseFor(GetInputFocus);

test "encodes GetInputFocus" {
    var bytes: [4]u8 = undefined;
    var writer = Writer.fixed(&bytes);

    try GetInputFocus.encode(.{}, &writer, .little);

    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 43, 0, 1, 0 },
        writer.buffered(),
    );
}

test "decodes GetInputFocus reply" {
    const bytes = [_]u8{
        1,    1,    0x34, 0x12,
        0,    0,    0,    0,
        0x78, 0x56, 0x34, 0x12,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
    };

    const reply = try GetInputFocus.decode(std.testing.allocator, &bytes, .little);
    try std.testing.expectEqual(GetInputFocus.RevertTo.pointer_root, reply.revert_to);
    try std.testing.expectEqual(@as(u32, 0x12345678), reply.focus);
}
