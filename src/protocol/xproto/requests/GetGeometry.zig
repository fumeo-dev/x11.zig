//! X11 GetGeometry request (opcode 14).

const std = @import("std");
const protocol = @import("../../../protocol.zig");
const types = @import("../types.zig");

const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

/// Returns geometry information for a drawable.
pub const GetGeometry = struct {
    drawable: types.Drawable,

    pub const opcode: u8 = 14;
    pub const response_kind: protocol.ResponseKind = .single;

    pub const Reply = struct {
        root: types.Window,
        x: i16,
        y: i16,
        width: u16,
        height: u16,
        border_width: u16,
        depth: u8,
    };

    pub fn encode(self: GetGeometry, writer: *Writer, byte_order: Endian) !void {
        try writer.writeByte(opcode);
        try writer.writeByte(0);
        try writer.writeInt(u16, 2, byte_order);
        try writer.writeInt(u32, self.drawable, byte_order);
    }

    /// Decodes one complete GetGeometry reply packet.
    pub fn decode(_: Allocator, bytes: []const u8, byte_order: Endian) !Reply {
        if (bytes.len != 32) return error.InvalidPacket;

        var reader: Reader = .fixed(bytes);

        if (try reader.takeByte() != 1) return error.InvalidPacket;
        const depth = try reader.takeByte();

        _ = try reader.takeInt(u16, byte_order); // Wire sequence; Inbox owns sequence tracking.
        if (try reader.takeInt(u32, byte_order) != 0) return error.InvalidPacket;

        const root = try reader.takeInt(u32, byte_order);
        const x = try reader.takeInt(i16, byte_order);
        const y = try reader.takeInt(i16, byte_order);
        const width = try reader.takeInt(u16, byte_order);
        const height = try reader.takeInt(u16, byte_order);
        const border_width = try reader.takeInt(u16, byte_order);
        try reader.discardAll(10);

        return .{
            .root = root,
            .x = x,
            .y = y,
            .width = width,
            .height = height,
            .border_width = border_width,
            .depth = depth,
        };
    }
};

/// Response type associated with this request declaration.
pub const Response = protocol.ResponseFor(GetGeometry);

test "encodes GetGeometry in both byte orders" {
    var little_bytes: [8]u8 = undefined;
    var little_writer = Writer.fixed(&little_bytes);
    try GetGeometry.encode(.{ .drawable = 0x11223344 }, &little_writer, .little);

    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 14, 0, 2, 0, 0x44, 0x33, 0x22, 0x11 },
        little_writer.buffered(),
    );

    var big_bytes: [8]u8 = undefined;
    var big_writer = Writer.fixed(&big_bytes);
    try GetGeometry.encode(.{ .drawable = 0x11223344 }, &big_writer, .big);

    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 14, 0, 0, 2, 0x11, 0x22, 0x33, 0x44 },
        big_writer.buffered(),
    );
}

test "decodes GetGeometry reply" {
    const bytes = [_]u8{
        1,    24,   0x34, 0x12,
        0,    0,    0,    0,
        0x78, 0x56, 0x34, 0x12,
        0xfe, 0xff, 0x02, 0x00,
        0x80, 0x02, 0xe0, 0x01,
        2,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
    };

    const reply = try GetGeometry.decode(std.testing.allocator, &bytes, .little);
    try std.testing.expectEqual(@as(u32, 0x12345678), reply.root);
    try std.testing.expectEqual(@as(i16, -2), reply.x);
    try std.testing.expectEqual(@as(i16, 2), reply.y);
    try std.testing.expectEqual(@as(u16, 640), reply.width);
    try std.testing.expectEqual(@as(u16, 480), reply.height);
    try std.testing.expectEqual(@as(u16, 2), reply.border_width);
    try std.testing.expectEqual(@as(u8, 24), reply.depth);
}
