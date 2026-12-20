//! X11 KeyPress event (event code 2).

const std = @import("std");
const types = @import("../types.zig");

const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Reader = std.Io.Reader;
const ModifierState = types.ModifierState;

/// Reports a key press directed at a window.
pub const KeyPress = struct {
    sequence: u16,
    keycode: u8,
    time: u32,
    root: types.Window,
    event: types.Window,
    child: types.Window,
    root_x: i16,
    root_y: i16,
    event_x: i16,
    event_y: i16,
    state: ModifierState,
    same_screen: bool,
    send_event: bool,

    pub const event_code: u8 = 2;

    /// Decodes one complete KeyPress event packet.
    pub fn decode(_: Allocator, bytes: []const u8, byte_order: Endian) !KeyPress {
        if (bytes.len != 32) return error.InvalidPacket;

        var reader: Reader = .fixed(bytes);
        const response_type = try reader.takeByte();
        if ((response_type & 0x7f) != event_code) return error.InvalidPacket;

        const keycode = try reader.takeByte();
        const sequence = try reader.takeInt(u16, byte_order);
        const time = try reader.takeInt(u32, byte_order);
        const root = try reader.takeInt(u32, byte_order);
        const event = try reader.takeInt(u32, byte_order);
        const child = try reader.takeInt(u32, byte_order);
        const root_x = try reader.takeInt(i16, byte_order);
        const root_y = try reader.takeInt(i16, byte_order);
        const event_x = try reader.takeInt(i16, byte_order);
        const event_y = try reader.takeInt(i16, byte_order);
        const state = try reader.takeInt(u16, byte_order);
        const same_screen = (try reader.takeByte()) != 0;
        try reader.discardAll(1);

        return .{
            .sequence = sequence,
            .keycode = keycode,
            .time = time,
            .root = root,
            .event = event,
            .child = child,
            .root_x = root_x,
            .root_y = root_y,
            .event_x = event_x,
            .event_y = event_y,
            .state = @bitCast(state),
            .same_screen = same_screen,
            .send_event = (response_type & 0x80) != 0,
        };
    }
};

test "decodes a KeyPress event" {
    const bytes = [_]u8{
        2,    38,   0x34, 0x12,
        0x01, 0x00, 0x00, 0x00,
        0x02, 0x00, 0x00, 0x00,
        0x03, 0x00, 0x00, 0x00,
        0x04, 0x00, 0x00, 0x00,
        0xfe, 0xff, 0x02, 0x00,
        0xfc, 0xff, 0x04, 0x00,
        5,    0,    1,    0,
    };

    const event = try KeyPress.decode(std.testing.allocator, &bytes, .little);
    try std.testing.expectEqual(@as(u16, 0x1234), event.sequence);
    try std.testing.expectEqual(@as(u8, 38), event.keycode);
    try std.testing.expectEqual(@as(u32, 1), event.time);
    try std.testing.expectEqual(@as(u32, 2), event.root);
    try std.testing.expectEqual(@as(u32, 3), event.event);
    try std.testing.expectEqual(@as(u32, 4), event.child);
    try std.testing.expectEqual(@as(i16, -2), event.root_x);
    try std.testing.expectEqual(@as(i16, 2), event.root_y);
    try std.testing.expectEqual(@as(i16, -4), event.event_x);
    try std.testing.expectEqual(@as(i16, 4), event.event_y);
    try std.testing.expect(event.state.shift);
    try std.testing.expect(event.state.control);
    try std.testing.expectEqual(@as(u16, 5), event.state.raw());
    try std.testing.expect(event.same_screen);
    try std.testing.expect(!event.send_event);
}

test "decodes modifier, button, and reserved state bits in both byte orders" {
    const expected: u16 = 0xa125;

    for ([_]Endian{ .little, .big }) |endian| {
        var bytes: [32]u8 = @splat(0);
        bytes[0] = KeyPress.event_code;
        if (endian == .little) {
            bytes[28] = 0x25;
            bytes[29] = 0xa1;
        } else {
            bytes[28] = 0xa1;
            bytes[29] = 0x25;
        }

        const event = try KeyPress.decode(std.testing.allocator, &bytes, endian);
        try std.testing.expectEqual(expected, event.state.raw());
        try std.testing.expect(event.state.shift);
        try std.testing.expect(event.state.control);
        try std.testing.expect(event.state.mod3);
        try std.testing.expect(event.state.button1);
        try std.testing.expect(!event.state.lock);
        try std.testing.expect(!event.state.button2);
        try std.testing.expectEqual(@as(u3, 5), event.state.reserved);
    }
}
