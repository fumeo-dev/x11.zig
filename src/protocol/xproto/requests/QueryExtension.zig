//! X11 QueryExtension request (opcode 98).

const std = @import("std");
const protocol = @import("../../../protocol.zig");

const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

/// Queries whether a case-sensitive X11 extension name is present.
pub const QueryExtension = struct {
    name: []const u8,

    pub const opcode: u8 = 98;
    pub const response_kind: protocol.ResponseKind = .single;

    pub const Reply = struct {
        present: bool,
        major_opcode: u8,
        first_event: u8,
        first_error: u8,
    };

    /// Encodes the name bytes and four-byte request padding.
    pub fn encode(self: QueryExtension, writer: *Writer, byte_order: Endian) !void {
        if (self.name.len > @as(usize, std.math.maxInt(u16))) return error.ExtensionNameTooLong;

        const name_len: u16 = @intCast(self.name.len);
        const padded_len = self.name.len + padding(self.name.len);
        const request_length: u16 = @intCast(2 + padded_len / 4);

        try writer.writeByte(opcode);
        try writer.writeByte(0);
        try writer.writeInt(u16, request_length, byte_order);
        try writer.writeInt(u16, name_len, byte_order);
        try writer.writeInt(u16, 0, byte_order);
        try writer.writeAll(self.name);
        try writer.splatByteAll(0, padding(self.name.len));
    }

    /// Decodes one fixed-size QueryExtension reply.
    pub fn decode(_: Allocator, bytes: []const u8, byte_order: Endian) !Reply {
        if (bytes.len != 32) return error.InvalidPacket;

        var reader: Reader = .fixed(bytes);
        if (try reader.takeByte() != 1) return error.InvalidPacket;
        try reader.discardAll(1);
        _ = try reader.takeInt(u16, byte_order); // Inbox owns sequence tracking.
        if (try reader.takeInt(u32, byte_order) != 0) return error.InvalidPacket;

        const present_byte = try reader.takeByte();
        if (present_byte > 1) return error.InvalidPacket;
        const major_opcode = try reader.takeByte();
        const first_event = try reader.takeByte();
        const first_error = try reader.takeByte();
        try reader.discardAll(20);

        return .{
            .present = present_byte == 1,
            .major_opcode = major_opcode,
            .first_event = first_event,
            .first_error = first_error,
        };
    }
};

/// Response type associated with this request declaration.
pub const Response = protocol.ResponseFor(QueryExtension);

fn padding(length: usize) usize {
    return (4 - (length & 3)) & 3;
}

test "encodes QueryExtension name and padding in both byte orders" {
    const name = "RANDR";
    const expected_little = [_]u8{
        98,  0,   4,   0,   5,   0, 0, 0,
        'R', 'A', 'N', 'D', 'R', 0, 0, 0,
    };
    const expected_big = [_]u8{
        98,  0,   0,   4,   0,   5, 0, 0,
        'R', 'A', 'N', 'D', 'R', 0, 0, 0,
    };

    var little_bytes: [16]u8 = undefined;
    var little_writer = Writer.fixed(&little_bytes);
    try QueryExtension.encode(.{ .name = name }, &little_writer, .little);
    try std.testing.expectEqualSlices(u8, &expected_little, little_writer.buffered());

    var big_bytes: [16]u8 = undefined;
    var big_writer = Writer.fixed(&big_bytes);
    try QueryExtension.encode(.{ .name = name }, &big_writer, .big);
    try std.testing.expectEqualSlices(u8, &expected_big, big_writer.buffered());
}

test "decodes present and absent QueryExtension replies in both byte orders" {
    for ([_]Endian{ .little, .big }) |endian| {
        var present_bytes: [32]u8 = @splat(0);
        present_bytes[0] = 1;
        present_bytes[8] = 1;
        present_bytes[9] = 201;
        present_bytes[10] = 70;
        present_bytes[11] = 150;
        const present = try QueryExtension.decode(std.testing.allocator, &present_bytes, endian);
        try std.testing.expect(present.present);
        try std.testing.expectEqual(@as(u8, 201), present.major_opcode);
        try std.testing.expectEqual(@as(u8, 70), present.first_event);
        try std.testing.expectEqual(@as(u8, 150), present.first_error);

        var absent_bytes: [32]u8 = @splat(0);
        absent_bytes[0] = 1;
        const absent = try QueryExtension.decode(std.testing.allocator, &absent_bytes, endian);
        try std.testing.expect(!absent.present);
        try std.testing.expectEqual(@as(u8, 0), absent.major_opcode);
    }
}

test "rejects malformed QueryExtension replies" {
    const short_bytes: [31]u8 = @splat(0);
    try std.testing.expectError(
        error.InvalidPacket,
        QueryExtension.decode(std.testing.allocator, &short_bytes, .little),
    );

    var bytes: [32]u8 = @splat(0);
    bytes[0] = 2;
    try std.testing.expectError(error.InvalidPacket, QueryExtension.decode(std.testing.allocator, &bytes, .little));

    bytes[0] = 1;
    bytes[8] = 2;
    try std.testing.expectError(error.InvalidPacket, QueryExtension.decode(std.testing.allocator, &bytes, .little));

    bytes[8] = 0;
    bytes[4] = 1;
    try std.testing.expectError(error.InvalidPacket, QueryExtension.decode(std.testing.allocator, &bytes, .little));
}
