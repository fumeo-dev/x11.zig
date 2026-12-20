//! X11 ChangeWindowAttributes request (opcode 2).

const std = @import("std");
const protocol = @import("../../../protocol.zig");
const types = @import("../types.zig");
const WindowAttributes = @import("../WindowAttributes.zig").WindowAttributes;

const Endian = std.builtin.Endian;
const Writer = std.Io.Writer;

/// Changes the selected attributes of an existing window.
pub const ChangeWindowAttributes = struct {
    window: types.Window,
    attributes: WindowAttributes = .{},

    pub const opcode: u8 = 2;
    pub const response_kind: protocol.ResponseKind = .no_reply;
    pub const Reply = void;

    pub fn encode(
        self: ChangeWindowAttributes,
        writer: *Writer,
        byte_order: Endian,
    ) !void {
        const attributes = WindowAttributes.Encoder.init(self.attributes);
        const request_length: u16 = @intCast(3 + attributes.count());

        try writer.writeByte(opcode);
        try writer.writeByte(0);
        try writer.writeInt(u16, request_length, byte_order);
        try writer.writeInt(u32, self.window, byte_order);
        try attributes.encode(writer, byte_order);
    }
};

/// Response type associated with this request declaration.
pub const Response = protocol.ResponseFor(ChangeWindowAttributes);

test "encodes all ChangeWindowAttributes fields in mask-bit order" {
    var bytes: [72]u8 = undefined;
    var writer = Writer.fixed(&bytes);

    try ChangeWindowAttributes.encode(.{
        .window = 0x11223344,
        .attributes = .{
            .background_pixmap = 0x00000010,
            .background_pixel = 0x00000020,
            .border_pixmap = 0x00000030,
            .border_pixel = 0x00000040,
            .bit_gravity = .north,
            .win_gravity = .south,
            .backing_store = .always,
            .backing_planes = 0x01020304,
            .backing_pixel = 0x05060708,
            .override_redirect = true,
            .save_under = false,
            .event_mask = 0x00008000,
            .do_not_propagate_mask = 0x00000003,
            .colormap = 0x11223344,
            .cursor = 0x55667788,
        },
    }, &writer, .big);

    const expected = [_]u8{
        2,    0,    0,    18,
        0x11, 0x22, 0x33, 0x44,
        0,    0,    0x7f, 0xff,
        0,    0,    0,    0x10,
        0,    0,    0,    0x20,
        0,    0,    0,    0x30,
        0,    0,    0,    0x40,
        0,    0,    0,    2,
        0,    0,    0,    8,
        0,    0,    0,    2,
        1,    2,    3,    4,
        5,    6,    7,    8,
        0,    0,    0,    1,
        0,    0,    0,    0,
        0,    0,    0x80, 0,
        0,    0,    0,    3,
        0x11, 0x22, 0x33, 0x44,
        0x55, 0x66, 0x77, 0x88,
    };
    try std.testing.expectEqualSlices(u8, &expected, writer.buffered());
}

test "omits absent window attributes but preserves explicit zero values" {
    var empty_bytes: [12]u8 = undefined;
    var empty_writer = Writer.fixed(&empty_bytes);
    try ChangeWindowAttributes.encode(.{
        .window = 0x12345678,
    }, &empty_writer, .little);

    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{
            2,    0,    3,    0,
            0x78, 0x56, 0x34, 0x12,
            0,    0,    0,    0,
        },
        empty_writer.buffered(),
    );

    var zero_bytes: [16]u8 = undefined;
    var zero_writer = Writer.fixed(&zero_bytes);
    try ChangeWindowAttributes.encode(.{
        .window = 0x12345678,
        .attributes = .{ .event_mask = 0 },
    }, &zero_writer, .little);

    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{
            2,    0,    4,    0,
            0x78, 0x56, 0x34, 0x12,
            0,    8,    0,    0,
            0,    0,    0,    0,
        },
        zero_writer.buffered(),
    );
}
