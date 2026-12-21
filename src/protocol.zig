//! Shared X11 protocol response types and request-contract validation.

const std = @import("std");

/// Core X11 protocol declarations, exported from one flat namespace.
pub const xproto = @import("protocol/xproto.zig");

/// Extension protocol declarations, grouped by extension name.
pub const extensions = @import("protocol/extensions.zig");

/// Describes how many successful responses a request produces.
pub const ResponseKind = enum {
    /// The request produces no reply; completion is established by sequence progress.
    no_reply,

    /// The request produces exactly one reply.
    single,

    /// The request may produce multiple replies before it completes.
    multiple,
};

/// Writes the common four-byte extension request header.
///
/// Use this only for extensions whose protocol specifies the conventional
/// major-opcode, minor-opcode, CARD16-length header. Unusual extensions retain
/// full control through their request-owned encoder.
pub fn writeExtensionRequestHeader(
    writer: *std.Io.Writer,
    major_opcode: u8,
    minor_opcode: u8,
    request_length: u16,
    byte_order: std.builtin.Endian,
) !void {
    try writer.writeByte(major_opcode);
    try writer.writeByte(minor_opcode);
    try writer.writeInt(u16, request_length, byte_order);
}

test "writes the common extension request header in both byte orders" {
    var little_bytes: [4]u8 = undefined;
    var little_writer = std.Io.Writer.fixed(&little_bytes);
    try writeExtensionRequestHeader(&little_writer, 201, 7, 2, .little);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 201, 7, 2, 0 }, little_writer.buffered());

    var big_bytes: [4]u8 = undefined;
    var big_writer = std.Io.Writer.fixed(&big_bytes);
    try writeExtensionRequestHeader(&big_writer, 201, 7, 2, .big);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 201, 7, 0, 2 }, big_writer.buffered());
}

/// A decoded X11 protocol error.
///
/// The sequence is the 16-bit value from the wire. Inbox is responsible for
/// extending it to the full client-side request sequence.
pub const X11Error = struct {
    code: xproto.ErrorCode,
    sequence: u16,
    bad_value: u32,
    minor_opcode: u16,
    major_opcode: u8,

    /// Decodes one complete 32-byte X11 error packet.
    pub fn decode(bytes: []const u8, byte_order: std.builtin.Endian) !X11Error {
        if (bytes.len != 32) return error.InvalidPacket;

        var reader: std.Io.Reader = .fixed(bytes);

        if (try reader.takeByte() != 0) return error.InvalidPacket;

        const code: xproto.ErrorCode = @fromBackingInt(@intCast(try reader.takeByte()));
        const sequence = try reader.takeInt(u16, byte_order);
        const bad_value = try reader.takeInt(u32, byte_order);
        const minor_opcode = try reader.takeInt(u16, byte_order);
        const major_opcode = try reader.takeByte();

        try reader.discardAll(21);

        return .{
            .code = code,
            .sequence = sequence,
            .bad_value = bad_value,
            .minor_opcode = minor_opcode,
            .major_opcode = major_opcode,
        };
    }
};

fn replyHasDeinit(comptime Reply: type) bool {
    return switch (@typeInfo(Reply)) {
        .@"struct", .@"union" => @hasDecl(Reply, "deinit"),
        else => false,
    };
}

/// Produces an owning response type specialized for a request's response kind.
///
/// Reply types that own allocations may expose
/// `pub fn deinit(self: *Reply, allocator: std.mem.Allocator) void`.
/// Fixed-size reply types do not need a deinitializer.
pub fn Response(comptime Reply: type, comptime kind: ResponseKind) type {
    if (kind == .no_reply and Reply != void) {
        @compileError("no-reply requests must declare Reply = void");
    }
    if (kind != .no_reply and Reply == void) {
        @compileError("reply-bearing requests must declare a non-void Reply");
    }

    return struct {
        const Self = @This();

        /// Only variants valid for this response kind are present.
        pub const Result = switch (kind) {
            .no_reply => union(enum) {
                success: void,
                x11_error: X11Error,
            },
            .single => union(enum) {
                reply: Reply,
                x11_error: X11Error,
            },
            .multiple => union(enum) {
                reply: Reply,
                done: void,
                x11_error: X11Error,
            },
        };

        allocator: std.mem.Allocator,
        result: Result,

        /// Releases any memory owned by the decoded reply.
        pub fn deinit(self: *Self) void {
            if (comptime kind != .no_reply) {
                if (comptime replyHasDeinit(Reply)) {
                    switch (self.result) {
                        .reply => |*reply| reply.deinit(self.allocator),
                        else => {},
                    }
                }
            }

            self.* = undefined;
        }
    };
}

/// Returns the response type associated with a request declaration.
pub fn ResponseFor(comptime Request: type) type {
    if (@hasDecl(Request, "Extension")) {
        validateExtensionRequest(Request);
    } else {
        validateRequest(Request);
    }
    return Response(Request.Reply, Request.response_kind);
}

/// Checks the compile-time shape of a request declaration.
pub fn validateRequest(comptime Request: type) void {
    if (!@hasDecl(Request, "opcode")) {
        @compileError("request is missing `opcode`");
    }
    if (@TypeOf(Request.opcode) != u8) {
        @compileError("request `opcode` must be declared as u8");
    }
    if (!@hasDecl(Request, "response_kind")) {
        @compileError("request is missing `response_kind`");
    }
    if (@TypeOf(Request.response_kind) != ResponseKind) {
        @compileError("request `response_kind` must be protocol.ResponseKind");
    }
    if (!@hasDecl(Request, "Reply")) {
        @compileError("request is missing its nested `Reply` type");
    }
    if (!@hasDecl(Request, "encode")) {
        @compileError("request is missing `encode`");
    }

    if (Request.response_kind == .no_reply) {
        if (Request.Reply != void) {
            @compileError("no-reply requests must declare Reply = void");
        }
        if (@hasDecl(Request, "decode")) {
            @compileError("no-reply requests must not declare `decode`");
        }
    } else {
        if (Request.Reply == void) {
            @compileError("reply-bearing requests must declare a non-void Reply");
        }
        if (!@hasDecl(Request, "decode")) {
            @compileError("reply-bearing requests must declare `decode`");
        }
    }

    if (@hasDecl(Request, "isFinalReply") and Request.response_kind != .multiple) {
        @compileError("`isFinalReply` is only valid for multiple-response requests");
    }
}

/// Validates a static, case-sensitive X11 extension descriptor.
pub fn validateExtension(comptime Extension: type) void {
    if (@typeInfo(Extension) != .@"struct") {
        @compileError("extension descriptor must be a struct type");
    }
    if (!@hasDecl(Extension, "name")) {
        @compileError("extension descriptor is missing its static `name`");
    }

    const name: []const u8 = Extension.name;
    if (name.len == 0) @compileError("extension name must not be empty");
    if (name.len > @as(usize, std.math.maxInt(u16))) {
        @compileError("extension name must fit the QueryExtension CARD16 length");
    }
}

/// Checks the compile-time shape of an extension request declaration.
///
/// Extension request encoders receive the negotiated major opcode before the
/// writer and byte order, and remain responsible for the complete packet.
pub fn validateExtensionRequest(comptime Request: type) void {
    if (!@hasDecl(Request, "Extension")) {
        @compileError("extension request is missing its `Extension` descriptor");
    }
    validateExtension(Request.Extension);

    if (!@hasDecl(Request, "response_kind")) {
        @compileError("extension request is missing `response_kind`");
    }
    if (@TypeOf(Request.response_kind) != ResponseKind) {
        @compileError("extension request `response_kind` must be protocol.ResponseKind");
    }
    if (!@hasDecl(Request, "Reply")) {
        @compileError("extension request is missing its nested `Reply` type");
    }
    if (!@hasDecl(Request, "encode")) {
        @compileError("extension request is missing `encode`");
    }

    if (Request.response_kind == .no_reply) {
        if (Request.Reply != void) {
            @compileError("no-reply extension requests must declare Reply = void");
        }
        if (@hasDecl(Request, "decode")) {
            @compileError("no-reply extension requests must not declare `decode`");
        }
    } else {
        if (Request.Reply == void) {
            @compileError("reply-bearing extension requests must declare a non-void Reply");
        }
        if (!@hasDecl(Request, "decode")) {
            @compileError("reply-bearing extension requests must declare `decode`");
        }
    }

    if (@hasDecl(Request, "isFinalReply") and Request.response_kind != .multiple) {
        @compileError("`isFinalReply` is only valid for multiple-response extension requests");
    }
}

test "extension request contract specializes typed responses" {
    const TestExtension = struct {
        pub const name = "TEST";
    };
    const TestRequest = struct {
        pub const Extension = TestExtension;
        pub const response_kind: ResponseKind = .single;
        pub const Reply = u8;

        pub fn encode(_: @This(), _: u8, _: *std.Io.Writer, _: std.builtin.Endian) !void {}
        pub fn decode(_: std.mem.Allocator, _: []const u8, _: std.builtin.Endian) !Reply {
            return 1;
        }
    };

    validateExtensionRequest(TestRequest);
    const TestResponse = ResponseFor(TestRequest);
    var response: TestResponse = .{
        .allocator = std.testing.allocator,
        .result = .{ .reply = 7 },
    };
    defer response.deinit();
    try std.testing.expectEqual(@as(u8, 7), response.result.reply);
}

test "response result variants specialize by response kind" {
    const NoReplyResponse = Response(void, .no_reply);
    const SingleResponse = Response(u32, .single);
    const MultipleResponse = Response(u32, .multiple);

    var no_reply: NoReplyResponse = .{
        .allocator = std.testing.allocator,
        .result = .success,
    };
    defer no_reply.deinit();
    try std.testing.expect(no_reply.result == .success);

    var single: SingleResponse = .{
        .allocator = std.testing.allocator,
        .result = .{ .reply = 42 },
    };
    defer single.deinit();
    try std.testing.expectEqual(@as(u32, 42), single.result.reply);

    var multiple: MultipleResponse = .{
        .allocator = std.testing.allocator,
        .result = .done,
    };
    defer multiple.deinit();
    try std.testing.expect(multiple.result == .done);
}

test "request validation covers multiple-response requests" {
    const MultipleRequest = struct {
        pub const opcode: u8 = 200;
        pub const response_kind: ResponseKind = .multiple;
        pub const Reply = struct {
            value: u8,
        };

        pub fn encode(_: @This(), _: *std.Io.Writer, _: std.builtin.Endian) !void {}

        pub fn decode(
            _: std.mem.Allocator,
            _: []const u8,
            _: std.builtin.Endian,
        ) !Reply {
            return .{ .value = 1 };
        }

        pub fn isFinalReply(_: Reply) bool {
            return false;
        }
    };

    const MultipleResponse = ResponseFor(MultipleRequest);
    var response: MultipleResponse = .{
        .allocator = std.testing.allocator,
        .result = .{ .reply = .{ .value = 7 } },
    };
    defer response.deinit();

    try std.testing.expectEqual(@as(u8, 7), response.result.reply.value);
}

test "response deinitializes allocator-owned reply values" {
    const OwnedReply = struct {
        bytes: []u8,

        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            allocator.free(self.bytes);
        }
    };

    const OwnedResponse = Response(OwnedReply, .single);
    var response: OwnedResponse = .{
        .allocator = std.testing.allocator,
        .result = .{
            .reply = .{
                .bytes = try std.testing.allocator.dupe(u8, "reply"),
            },
        },
    };
    response.deinit();
}

test {
    std.testing.refAllDecls(@This());
}

test "decodes a shared X11 error packet" {
    const bytes = [_]u8{
        0,    3,    0x12, 0x34,
        0x01, 0x02, 0x03, 0x04,
        0x00, 0x05, 6,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,    0,    0,
    };

    const decoded = try X11Error.decode(&bytes, .big);
    try std.testing.expectEqual(xproto.ErrorCode.bad_window, decoded.code);
    try std.testing.expectEqual(@as(u16, 0x1234), decoded.sequence);
    try std.testing.expectEqual(@as(u32, 0x01020304), decoded.bad_value);
    try std.testing.expectEqual(@as(u16, 5), decoded.minor_opcode);
    try std.testing.expectEqual(@as(u8, 6), decoded.major_opcode);

    var unknown_bytes = bytes;
    unknown_bytes[1] = 0xe7;
    const unknown = try X11Error.decode(&unknown_bytes, .big);
    try std.testing.expectEqual(@as(u8, 0xe7), @backingInt(unknown.code));
}

test "core X11 error codes match their wire values" {
    const codes = [_]xproto.ErrorCode{
        .bad_request,
        .bad_value,
        .bad_window,
        .bad_pixmap,
        .bad_atom,
        .bad_cursor,
        .bad_font,
        .bad_match,
        .bad_drawable,
        .bad_access,
        .bad_alloc,
        .bad_color,
        .bad_gc,
        .bad_id_choice,
        .bad_name,
        .bad_length,
        .bad_implementation,
    };

    for (codes, 0..) |code, index| {
        try std.testing.expectEqual(@as(u8, @intCast(index + 1)), @backingInt(code));
    }
}

test "rejects malformed X11 error packets" {
    const short_bytes: [31]u8 = @splat(0);

    try std.testing.expectError(
        error.InvalidPacket,
        X11Error.decode(&short_bytes, .little),
    );

    var bytes: [32]u8 = @splat(0);
    bytes[0] = 1;

    try std.testing.expectError(
        error.InvalidPacket,
        X11Error.decode(&bytes, .little),
    );
}
