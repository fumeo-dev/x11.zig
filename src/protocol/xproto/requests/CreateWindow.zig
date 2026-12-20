//! X11 CreateWindow request (opcode 1).

const std = @import("std");
const protocol = @import("../../../protocol.zig");
const types = @import("../types.zig");
const WindowAttributes = @import("../WindowAttributes.zig").WindowAttributes;

const Endian = std.builtin.Endian;
const Writer = std.Io.Writer;

/// Creates an InputOutput window.
///
/// `attributes` contains the optional X11 window attributes to set. An absent
/// field is omitted from the value mask; an explicitly supplied zero is sent.
pub const CreateWindow = struct {
    window: types.Window,
    parent: types.Window,
    x: i16 = 0,
    y: i16 = 0,
    width: u16,
    height: u16,
    border_width: u16 = 0,
    attributes: WindowAttributes = .{},

    pub const opcode: u8 = 1;
    pub const response_kind: protocol.ResponseKind = .no_reply;
    pub const Reply = void;

    /// X11 ExposureMask, selecting Expose events for this window.
    pub const exposure_mask: types.EventMask = 1 << 15;

    /// Encodes a CreateWindow request using CopyFromParent depth and visual.
    pub fn encode(self: CreateWindow, writer: *Writer, byte_order: Endian) !void {
        const attributes = WindowAttributes.Encoder.init(self.attributes);
        const request_length: u16 = @intCast(8 + attributes.count());

        try writer.writeByte(opcode);
        try writer.writeByte(0); // CopyFromParent depth.
        try writer.writeInt(u16, request_length, byte_order);
        try writer.writeInt(u32, self.window, byte_order);
        try writer.writeInt(u32, self.parent, byte_order);
        try writer.writeInt(i16, self.x, byte_order);
        try writer.writeInt(i16, self.y, byte_order);
        try writer.writeInt(u16, self.width, byte_order);
        try writer.writeInt(u16, self.height, byte_order);
        try writer.writeInt(u16, self.border_width, byte_order);
        try writer.writeInt(u16, 1, byte_order); // InputOutput class.
        try writer.writeInt(u32, 0, byte_order); // CopyFromParent visual.
        try attributes.encode(writer, byte_order);
    }
};

/// Response type associated with this request declaration.
pub const Response = protocol.ResponseFor(CreateWindow);

test "encodes CreateWindow with an exposure event mask" {
    var bytes: [36]u8 = undefined;
    var writer = Writer.fixed(&bytes);

    try CreateWindow.encode(.{
        .window = 0x11223344,
        .parent = 0x55667788,
        .x = -2,
        .y = 2,
        .width = 64,
        .height = 48,
        .attributes = .{
            .event_mask = CreateWindow.exposure_mask,
        },
    }, &writer, .little);

    const expected = [_]u8{
        1,    0,    9,    0,
        0x44, 0x33, 0x22, 0x11,
        0x88, 0x77, 0x66, 0x55,
        0xfe, 0xff, 0x02, 0x00,
        0x40, 0x00, 0x30, 0x00,
        0x00, 0x00, 0x01, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x08, 0x00, 0x00,
        0x00, 0x80, 0x00, 0x00,
    };
    try std.testing.expectEqualSlices(
        u8,
        &expected,
        writer.buffered(),
    );
}

test "encodes CreateWindow without optional attributes" {
    var bytes: [32]u8 = undefined;
    var writer = Writer.fixed(&bytes);

    try CreateWindow.encode(.{
        .window = 0x11223344,
        .parent = 0x55667788,
        .width = 64,
        .height = 48,
    }, &writer, .big);

    const expected = [_]u8{
        1,    0,    0,    8,
        0x11, 0x22, 0x33, 0x44,
        0x55, 0x66, 0x77, 0x88,
        0,    0,    0,    0,
        0,    64,   0,    48,
        0,    0,    0,    1,
        0,    0,    0,    0,
        0,    0,    0,    0,
    };
    try std.testing.expectEqualSlices(u8, &expected, writer.buffered());
}
