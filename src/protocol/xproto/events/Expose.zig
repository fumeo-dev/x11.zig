//! X11 Expose event (event code 12).

const std = @import("std");
const types = @import("../types.zig");

const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Reader = std.Io.Reader;

/// Reports a region of a window that needs to be repainted.
pub const Expose = struct {
    sequence: u16,
    window: types.Window,
    x: u16,
    y: u16,
    width: u16,
    height: u16,
    count: u16,
    send_event: bool,

    pub const event_code: u8 = 12;

    /// Decodes one complete Expose event packet.
    pub fn decode(_: Allocator, bytes: []const u8, byte_order: Endian) !Expose {
        if (bytes.len != 32) return error.InvalidPacket;

        var reader: Reader = .fixed(bytes);
        const response_type = try reader.takeByte();
        if ((response_type & 0x7f) != event_code) return error.InvalidPacket;

        _ = try reader.takeByte();
        const sequence = try reader.takeInt(u16, byte_order);
        const window = try reader.takeInt(u32, byte_order);
        const x = try reader.takeInt(u16, byte_order);
        const y = try reader.takeInt(u16, byte_order);
        const width = try reader.takeInt(u16, byte_order);
        const height = try reader.takeInt(u16, byte_order);
        const count = try reader.takeInt(u16, byte_order);
        try reader.discardAll(14);

        return .{
            .sequence = sequence,
            .window = window,
            .x = x,
            .y = y,
            .width = width,
            .height = height,
            .count = count,
            .send_event = (response_type & 0x80) != 0,
        };
    }
};

test "decodes an Expose event" {
    const bytes = [_]u8{
        0x8c, 0,    0x34, 0x12,
        0x78, 0x56, 0x34, 0x12,
        10,   0,    20,   0,
        30,   0,    40,   0,
        2,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
    };

    const event = try Expose.decode(std.testing.allocator, &bytes, .little);
    try std.testing.expectEqual(@as(u16, 0x1234), event.sequence);
    try std.testing.expectEqual(@as(u32, 0x12345678), event.window);
    try std.testing.expectEqual(@as(u16, 10), event.x);
    try std.testing.expectEqual(@as(u16, 20), event.y);
    try std.testing.expectEqual(@as(u16, 30), event.width);
    try std.testing.expectEqual(@as(u16, 40), event.height);
    try std.testing.expectEqual(@as(u16, 2), event.count);
    try std.testing.expect(event.send_event);
}
