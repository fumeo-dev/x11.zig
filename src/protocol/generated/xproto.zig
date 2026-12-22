//! Generated from the pinned xcbproto XML subset. Do not edit by hand.
//! Regenerate with: python3 tools/protocolgen/generate.py
//! Standard X11 request/reply/event prefixes are supplied by protocol framing.

const std = @import("std");
const request = @import("../request.zig");
const Endian = std.builtin.Endian;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

fn readIntAt(
    comptime T: type,
    bytes: []const u8,
    offset: usize,
    byte_order: Endian,
) !T {
    var reader: Reader = .fixed(bytes[offset..]);
    return try reader.takeInt(T, byte_order);
}

pub const QueryTreeReply = struct {
    root: u32,
    parent: u32,
    children: []u32,

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        allocator.free(self.children);
        self.* = undefined;
    }
};

pub const QueryTree = struct {
    window: u32,

    pub const opcode: u8 = 15;
    pub const response_kind: request.ResponseKind = .single;
    pub const Reply = QueryTreeReply;

    pub fn encode(self: @This(), writer: *Writer, byte_order: Endian) !void {
        try writer.writeByte(opcode);
        try writer.writeByte(0);
        try writer.writeInt(u16, 2, byte_order);
        try writer.writeInt(u32, self.window, byte_order);
    }

    pub fn decode(
        allocator: std.mem.Allocator,
        bytes: []const u8,
        byte_order: Endian,
    ) !Reply {
        if (bytes.len < 32) return error.InvalidPacket;
        if (bytes[0] != 1) return error.InvalidPacket;
        const children_len = try readIntAt(
            u16,
            bytes,
            16,
            byte_order,
        );
        const extra_bytes = @as(usize, children_len) * 4;
        const declared_words = try readIntAt(u32, bytes, 4, byte_order);
        if (@as(usize, declared_words) != extra_bytes / 4) return error.InvalidPacket;
        if (bytes.len != 32 + extra_bytes) return error.InvalidPacket;
        const root = try readIntAt(u32, bytes, 8, byte_order);
        const parent = try readIntAt(u32, bytes, 12, byte_order);
        const children = try allocator.alloc(u32, children_len);
        errdefer allocator.free(children);
        var list_offset: usize = 32;
        for (children) |*item| {
            item.* = try readIntAt(u32, bytes, list_offset, byte_order);
            list_offset += 4;
        }
        return .{
            .root = root,
            .parent = parent,
            .children = children,
        };
    }

    comptime {
        request.validateRequest(@This());
    }
};

pub const Expose = struct {
    sequence: u16,
    send_event: bool,
    window: u32,
    x: u16,
    y: u16,
    width: u16,
    height: u16,
    count: u16,

    pub const event_code: u8 = 12;

    pub fn decode(bytes: []const u8, byte_order: Endian) !@This() {
        if (bytes.len != 32) return error.InvalidPacket;
        if ((bytes[0] & 0x7f) != event_code) return error.InvalidPacket;
        const response_type = bytes[0];
        return .{
            .sequence = try readIntAt(u16, bytes, 2, byte_order),
            .send_event = (response_type & 0x80) != 0,
            .window = try readIntAt(u32, bytes, 4, byte_order),
            .x = try readIntAt(u16, bytes, 8, byte_order),
            .y = try readIntAt(u16, bytes, 10, byte_order),
            .width = try readIntAt(u16, bytes, 12, byte_order),
            .height = try readIntAt(u16, bytes, 14, byte_order),
            .count = try readIntAt(u16, bytes, 16, byte_order),
        };
    }
};

test "generated QueryTree request has exact byte-order fixtures" {
    const expected_little = [_]u8{ 15, 0, 2, 0, 0x44, 0x33, 0x22, 0x11 };
    const expected_big = [_]u8{ 15, 0, 0, 2, 0x11, 0x22, 0x33, 0x44 };
    var little_bytes: [8]u8 = undefined;
    var little_writer = Writer.fixed(&little_bytes);
    try QueryTree.encode(.{ .window = 0x11223344 }, &little_writer, .little);
    try std.testing.expectEqualSlices(u8, &expected_little, little_writer.buffered());
    var big_bytes: [8]u8 = undefined;
    var big_writer = Writer.fixed(&big_bytes);
    try QueryTree.encode(.{ .window = 0x11223344 }, &big_writer, .big);
    try std.testing.expectEqualSlices(u8, &expected_big, big_writer.buffered());
}

test "generated QueryTree reply decodes its counted variable list in both byte orders" {
    for ([_]Endian{ .little, .big }) |endian| {
        var bytes: [40]u8 = @splat(0);
        bytes[0] = 1;
        if (endian == .little) {
            bytes[4] = 2;
            bytes[16] = 2;
            bytes[8] = 0x04;
            bytes[9] = 0x03;
            bytes[10] = 0x02;
            bytes[11] = 0x01;
            bytes[12] = 0xdd;
            bytes[13] = 0xcc;
            bytes[14] = 0xbb;
            bytes[15] = 0xaa;
            bytes[32] = 1;
            bytes[36] = 2;
        } else {
            bytes[7] = 2;
            bytes[16] = 0;
            bytes[17] = 2;
            bytes[8] = 0x01;
            bytes[9] = 0x02;
            bytes[10] = 0x03;
            bytes[11] = 0x04;
            bytes[12] = 0xaa;
            bytes[13] = 0xbb;
            bytes[14] = 0xcc;
            bytes[15] = 0xdd;
            bytes[35] = 1;
            bytes[39] = 2;
        }
        var reply = try QueryTree.decode(std.testing.allocator, &bytes, endian);
        defer reply.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(u32, 0x01020304), reply.root);
        try std.testing.expectEqual(@as(u32, 0xaabbccdd), reply.parent);
        try std.testing.expectEqualSlices(u32, &[_]u32{ 1, 2 }, reply.children);
        bytes[4] = 0;
        bytes[7] = 0;
        try std.testing.expectError(
            error.InvalidPacket,
            QueryTree.decode(std.testing.allocator, &bytes, endian),
        );
    }
}

test "generated QueryTree reply accepts an empty child list in both byte orders" {
    for ([_]Endian{ .little, .big }) |endian| {
        var bytes: [32]u8 = @splat(0);
        bytes[0] = 1;
        var reply = try QueryTree.decode(std.testing.allocator, &bytes, endian);
        try std.testing.expectEqual(@as(usize, 0), reply.children.len);
        reply.deinit(std.testing.allocator);
    }
}

test "generated QueryTree reply rejects truncated and inconsistent child lists" {
    var short_header: [31]u8 = @splat(0);
    short_header[0] = 1;
    try std.testing.expectError(
        error.InvalidPacket,
        QueryTree.decode(std.testing.allocator, &short_header, .little),
    );

    var truncated_children: [35]u8 = @splat(0);
    truncated_children[0] = 1;
    truncated_children[4] = 1;
    truncated_children[16] = 1;
    try std.testing.expectError(
        error.InvalidPacket,
        QueryTree.decode(std.testing.allocator, &truncated_children, .little),
    );

    var inconsistent_length: [36]u8 = @splat(0);
    inconsistent_length[0] = 1;
    inconsistent_length[4] = 2;
    inconsistent_length[16] = 1;
    try std.testing.expectError(
        error.InvalidPacket,
        QueryTree.decode(std.testing.allocator, &inconsistent_length, .little),
    );

    var trailing_bytes: [37]u8 = @splat(0);
    trailing_bytes[0] = 1;
    trailing_bytes[4] = 1;
    trailing_bytes[16] = 1;
    try std.testing.expectError(
        error.InvalidPacket,
        QueryTree.decode(std.testing.allocator, &trailing_bytes, .little),
    );
}

test "generated QueryTree reply reports child allocation failure" {
    var bytes: [36]u8 = @splat(0);
    bytes[0] = 1;
    bytes[4] = 1;
    bytes[16] = 1;
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        QueryTree.decode(failing_allocator.allocator(), &bytes, .little),
    );
}

test "generated Expose decoder reads the fixed event fields in both byte orders" {
    for ([_]Endian{ .little, .big }) |endian| {
        var bytes: [32]u8 = @splat(0);
        bytes[0] = 0x8c;
        if (endian == .little) {
            bytes[2] = 0x34;
            bytes[3] = 0x12;
            bytes[4] = 0x78;
            bytes[5] = 0x56;
            bytes[6] = 0x34;
            bytes[7] = 0x12;
            bytes[8] = 10;
            bytes[10] = 20;
            bytes[12] = 30;
            bytes[14] = 40;
            bytes[16] = 2;
        } else {
            bytes[2] = 0x12;
            bytes[3] = 0x34;
            bytes[4] = 0x12;
            bytes[5] = 0x34;
            bytes[6] = 0x56;
            bytes[7] = 0x78;
            bytes[9] = 10;
            bytes[11] = 20;
            bytes[13] = 30;
            bytes[15] = 40;
            bytes[17] = 2;
        }
        const event = try Expose.decode(&bytes, endian);
        try std.testing.expectEqual(@as(u16, 0x1234), event.sequence);
        try std.testing.expect(event.send_event);
        try std.testing.expectEqual(@as(u32, 0x12345678), event.window);
        try std.testing.expectEqual(@as(u16, 10), event.x);
        try std.testing.expectEqual(@as(u16, 20), event.y);
        try std.testing.expectEqual(@as(u16, 30), event.width);
        try std.testing.expectEqual(@as(u16, 40), event.height);
        try std.testing.expectEqual(@as(u16, 2), event.count);
    }
}

test {
    std.testing.refAllDecls(@This());
}
