//! Represents an initialized, single-threaded X11 client session.
//!
//! A Client owns its connection, setup response, and Inbox. Do not copy an
//! initialized Client value. Cookies are copyable and remain valid until the
//! corresponding request is completed, consumed, or discarded.

const Client = @This();

const std = @import("std");
const Connection = @import("Connection.zig");
const Display = @import("Display.zig").Display;
const Handshake = @import("Handshake.zig");
const Inbox = @import("Inbox.zig");
const protocol = @import("protocol.zig");
const xproto = protocol.xproto;

const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Io = std.Io;
const Writer = Io.Writer;

var next_client_id: std.atomic.Value(u64) = .init(1);

/// A request-specific, copyable handle to one request sent by a Client.
///
/// The upper 64 bits identify the originating Client and the lower 64 bits
/// contain an opaque, unpredictable per-request token.
pub fn Cookie(comptime RequestType: type) type {
    protocol.validateRequest(RequestType);

    return enum(u128) {
        _,

        pub const Request = RequestType;
        pub const Response = protocol.ResponseFor(RequestType);
    };
}

/// An owned raw event packet transferred from the Client to its caller.
pub const Event = Inbox.Event;

/// Options used when opening a Client.
pub const OpenOptions = struct {
    /// Byte order used by the X11 connection and all subsequent requests.
    byte_order: Endian = .native,
    /// Optional X11 authorization protocol name.
    authorization_protocol_name: []const u8 = "",
    /// Data associated with the selected authorization protocol.
    authorization_protocol_data: []const u8 = "",
};

allocator: Allocator,
client_id: u64,
byte_order: Endian,
connection: Connection,
setup: Handshake.Response,
inbox: Inbox,
/// Active opaque Cookie token to internal request sequence mappings.
cookie_tokens: std.array_hash_map.Auto(u64, u64) = .empty,
/// Reverse mapping used to invalidate a Cookie when its request terminates.
request_tokens: std.array_hash_map.Auto(u64, u64) = .empty,
failure: ?anyerror = null,
closed: bool = false,

/// Opens and initializes an X11 client session using native byte order.
pub fn open(allocator: Allocator, io: Io, display: Display) !Client {
    return openWithOptions(allocator, io, display, .{});
}

/// Opens and initializes an X11 client session with explicit options.
pub fn openWithOptions(
    allocator: Allocator,
    io: Io,
    display: Display,
    options: OpenOptions,
) !Client {
    const client_id = try newClientId();

    var connection = try Connection.open(allocator, io, display);
    errdefer connection.close();

    var setup = try Handshake.perform(
        allocator,
        .{
            .byte_order = options.byte_order,
            .authorization_protocol_name = options.authorization_protocol_name,
            .authorization_protocol_data = options.authorization_protocol_data,
        },
        &connection,
    );
    errdefer setup.deinit();

    switch (setup.status) {
        .success => {},
        .failed => return error.HandshakeFailed,
        .authenticate => return error.AuthenticationRequired,
    }

    return .{
        .allocator = allocator,
        .client_id = client_id,
        .byte_order = options.byte_order,
        .connection = connection,
        .setup = setup,
        .inbox = Inbox.init(allocator, options.byte_order),
    };
}

/// Closes the client session and releases all resources it owns.
///
/// Closing is idempotent. Outstanding Cookies become invalid.
pub fn close(self: *Client) void {
    if (self.closed) return;
    self.closed = true;

    self.deinitOwnedState();
    self.connection.close();
}

/// Releases Client-owned state without closing the transport.
///
/// Kept separate so ownership tests can verify that transferred Events and
/// Responses no longer depend on the Inbox, Cookie registries, or setup data.
fn deinitOwnedState(self: *Client) void {
    self.inbox.deinit();
    self.cookie_tokens.deinit(self.allocator);
    self.request_tokens.deinit(self.allocator);
    self.setup.deinit();
}

/// Encodes and queues a request, returning its typed Cookie.
///
/// This does not explicitly flush the connection. A synchronization request
/// is inserted automatically before the 16-bit wire sequence can become
/// ambiguous.
pub fn send(self: *Client, request: anytype) !Cookie(@TypeOf(request)) {
    try self.checkReady();

    const RequestType = @TypeOf(request);
    protocol.validateRequest(RequestType);

    var encoded: Writer.Allocating = .init(self.allocator);
    defer encoded.deinit();

    try RequestType.encode(request, &encoded.writer, self.byte_order);
    const bytes = encoded.written();
    try self.validateBytes(RequestType, bytes);

    const cookie_token = try self.newCookieToken();
    _ = try self.registerRequest(RequestType, cookie_token);
    self.writeBytes(bytes) catch |err| return err;

    return makeCookie(RequestType, self.client_id, cookie_token);
}

/// Flushes all queued requests to the X server.
pub fn flush(self: *Client) !void {
    try self.checkReady();

    self.connection.writer().flush() catch |err| {
        self.failure = err;
        return err;
    };
}

/// Waits for the next response associated with a request Cookie.
///
/// For multiple-response requests, each call returns one reply. Once all
/// replies have arrived and been consumed, a subsequent call returns `.done`.
pub fn wait(self: *Client, cookie: anytype) !responseOf(@TypeOf(cookie)) {
    try self.checkReady();

    const CookieType = @TypeOf(cookie);
    const RequestType = CookieType.Request;
    const sequence = try self.cookieSeq(cookie);

    var flushed = false;
    while (true) {
        const state = self.inbox.status(sequence) catch |err| {
            if (err == error.InvalidSequence) return error.InvalidCookie;
            return err;
        };

        switch (state) {
            .pending => {
                if (self.needsWaitSync(RequestType)) {
                    // No-reply and multiple-response requests may need a barrier
                    // to establish completion when no further packet arrives.
                    try self.queueSync();
                    flushed = false;
                }

                if (!flushed) {
                    try self.flush();
                    flushed = true;
                }
                try self.receive();
            },
            .packet => |packet| {
                if (packet.kind == .x11_error) {
                    const x11_error = protocol.X11Error.decode(
                        packet.bytes,
                        self.byte_order,
                    ) catch |err| {
                        try self.inbox.discard(sequence);
                        self.releaseCookie(sequence);
                        return err;
                    };

                    try self.inbox.consume(sequence);
                    self.releaseCookie(sequence);
                    return .{
                        .allocator = self.allocator,
                        .result = .{ .x11_error = x11_error },
                    };
                }

                if (comptime RequestType.response_kind == .no_reply) {
                    return error.UnexpectedReply;
                } else {
                    var reply = RequestType.decode(
                        self.allocator,
                        packet.bytes,
                        self.byte_order,
                    ) catch |err| {
                        // An allocation failure leaves the packet available for
                        // retry. A malformed typed reply abandons only this Cookie;
                        // packet framing has already been consumed safely.
                        if (err == error.OutOfMemory) return err;
                        try self.inbox.discard(sequence);
                        self.releaseCookie(sequence);
                        return err;
                    };
                    errdefer deinitReply(RequestType.Reply, self.allocator, &reply);

                    if (comptime RequestType.response_kind == .multiple) {
                        if (comptime @hasDecl(RequestType, "isFinalReply")) {
                            if (RequestType.isFinalReply(reply)) {
                                self.inbox.markFinal(sequence) catch |err| {
                                    if (err == error.RepliesAfterFinalReply) {
                                        self.failure = err;
                                    }
                                    return err;
                                };
                            }
                        }
                    }

                    try self.inbox.consume(sequence);
                    if (comptime RequestType.response_kind == .single) {
                        self.releaseCookie(sequence);
                    }
                    return .{
                        .allocator = self.allocator,
                        .result = .{ .reply = reply },
                    };
                }
            },
            .success => {
                if (comptime RequestType.response_kind == .no_reply) {
                    try self.inbox.finishResult(sequence);
                    self.releaseCookie(sequence);
                    return .{
                        .allocator = self.allocator,
                        .result = .success,
                    };
                } else {
                    return error.UnexpectedCompletion;
                }
            },
            .missing_reply => {
                try self.inbox.finishResult(sequence);
                self.releaseCookie(sequence);
                return error.MissingReply;
            },
            .done => {
                if (comptime RequestType.response_kind == .multiple) {
                    try self.inbox.finish(sequence);
                    self.releaseCookie(sequence);
                    return .{
                        .allocator = self.allocator,
                        .result = .done,
                    };
                } else {
                    return error.UnexpectedCompletion;
                }
            },
        }
    }
}

/// Discards a request's buffered and future responses without cancelling it
/// on the X server. The Cookie becomes invalid immediately.
pub fn discard(self: *Client, cookie: anytype) !void {
    try self.checkReady();
    const sequence = try self.cookieSeq(cookie);
    self.inbox.discard(sequence) catch |err| {
        if (err == error.InvalidSequence) return error.InvalidCookie;
        return err;
    };
    self.releaseCookie(sequence);
}

/// Waits for and transfers the oldest queued raw event to the caller.
///
/// The returned Event owns its bytes and remains valid after Client.close().
pub fn waitEvent(self: *Client) !Event {
    try self.checkReady();

    if (self.inbox.popEvent()) |event| return event;

    try self.flush();
    while (true) {
        try self.receive();
        if (self.inbox.popEvent()) |event| return event;
    }
}

fn newClientId() !u64 {
    while (true) {
        const current = next_client_id.load(.monotonic);
        if (current == 0 or current == std.math.maxInt(u64)) {
            return error.ClientIdExhausted;
        }
        if (next_client_id.cmpxchgWeak(
            current,
            current + 1,
            .monotonic,
            .monotonic,
        ) == null) {
            return current;
        }
    }
}

fn makeCookie(
    comptime RequestType: type,
    client_id: u64,
    cookie_token: u64,
) Cookie(RequestType) {
    const value = (@as(u128, client_id) << 64) | cookie_token;
    return @fromBackingInt(@intCast(value));
}

fn newCookieToken(self: *const Client) !u64 {
    while (true) {
        var token: u64 = undefined;
        try self.connection.io.randomSecure(std.mem.asBytes(&token));
        if (token != 0 and !self.cookie_tokens.contains(token)) return token;
    }
}

fn responseOf(comptime CookieType: type) type {
    return CookieType.Response;
}

fn cookieSeq(self: *const Client, cookie: anytype) !u64 {
    const CookieType = @TypeOf(cookie);

    // A matching Request declaration is not sufficient: reject lookalike enum
    // types and other values reinterpreted as a Cookie.
    if (comptime @typeInfo(CookieType) != .@"enum") return error.InvalidCookie;
    if (comptime !@hasDecl(CookieType, "Request")) return error.InvalidCookie;

    const RequestType = CookieType.Request;
    if (comptime CookieType != Cookie(RequestType)) return error.InvalidCookie;

    const value: u128 = @backingInt(cookie);
    const client_id: u64 = @truncate(value >> 64);
    const cookie_token: u64 = @truncate(value);

    if (client_id != self.client_id or cookie_token == 0) {
        return error.InvalidCookie;
    }

    const sequence = self.cookie_tokens.get(cookie_token) orelse return error.InvalidCookie;
    if (!self.inbox.matchesRequestIdentity(sequence, @typeName(RequestType))) {
        return error.InvalidCookie;
    }
    return sequence;
}

fn needsWaitSync(
    self: *const Client,
    comptime RequestType: type,
) bool {
    return switch (RequestType.response_kind) {
        .no_reply, .multiple => self.inbox.synchronization_sequence == null,
        .single => false,
    };
}

fn validateBytes(
    self: *const Client,
    comptime RequestType: type,
    bytes: []const u8,
) !void {
    if (bytes.len < 4 or bytes.len % 4 != 0) return error.InvalidRequestEncoding;
    if (bytes[0] != RequestType.opcode) return error.InvalidRequestEncoding;

    const words = bytes.len / 4;
    if (words > std.math.maxInt(u16)) return error.BigRequestsUnsupported;

    var reader: Io.Reader = .fixed(bytes[2..4]);
    const encoded_words = try reader.takeInt(u16, self.byte_order);
    if (encoded_words == 0) return error.BigRequestsUnsupported;
    if (@as(usize, encoded_words) != words) return error.InvalidRequestEncoding;

    if (self.setup.maximum_request_length) |maximum| {
        if (words > @as(usize, maximum)) return error.RequestTooLarge;
    }
}

fn registerRequest(self: *Client, comptime RequestType: type, cookie_token: u64) !u64 {
    while (true) {
        const needs_sync = self.inbox.needsSync();

        // Reserve every Inbox entry this send may need before the sync request
        // or application request can be written. This also preflights sequence
        // exhaustion, so a barrier cannot be emitted without room for the send.
        const additional_entries: usize = 1 + @as(usize, @intFromBool(needs_sync));
        try self.inbox.reserveRequestEntries(additional_entries);
        if (self.cookie_tokens.contains(cookie_token)) return error.CookieTokenCollision;
        try self.cookie_tokens.ensureUnusedCapacity(self.allocator, 1);
        try self.request_tokens.ensureUnusedCapacity(self.allocator, 1);

        if (needs_sync) try self.queueSync();

        const inbox_kind: Inbox.RequestKind = switch (RequestType.response_kind) {
            .no_reply => .no_reply,
            .single => .single,
            .multiple => .multiple,
        };

        const sequence = self.inbox.registerRequestWithIdentity(
            inbox_kind,
            @typeName(RequestType),
        ) catch |err| {
            switch (err) {
                error.SynchronizationPending, error.SynchronizationRequired => {
                    try self.flush();
                    while (self.inbox.synchronization_sequence != null) {
                        try self.receive();
                    }
                    continue;
                },
                else => return err,
            }
        };

        self.cookie_tokens.putAssumeCapacityNoClobber(cookie_token, sequence);
        self.request_tokens.putAssumeCapacityNoClobber(sequence, cookie_token);
        return sequence;
    }
}

fn releaseCookie(self: *Client, sequence: u64) void {
    if (self.request_tokens.fetchSwapRemove(sequence)) |removed| {
        _ = self.cookie_tokens.swapRemove(removed.value);
    }
}

fn queueSync(self: *Client) !void {
    _ = try self.inbox.registerSync();

    var bytes: [4]u8 = undefined;
    var writer = Writer.fixed(&bytes);
    xproto.GetInputFocus.encode(.{}, &writer, self.byte_order) catch |err| {
        self.failure = err;
        return err;
    };

    self.writeBytes(writer.buffered()) catch |err| return err;
}

fn writeBytes(self: *Client, bytes: []const u8) !void {
    self.connection.writer().writeAll(bytes) catch |err| {
        self.failure = err;
        return err;
    };
}

fn receive(self: *Client) !void {
    self.inbox.receive(self.connection.reader()) catch |err| {
        self.failure = err;
        return err;
    };
}

fn checkReady(self: *const Client) !void {
    if (self.closed) return error.ClientClosed;
    if (self.failure) |err| return err;
}

fn deinitReply(
    comptime Reply: type,
    allocator: Allocator,
    reply: *Reply,
) void {
    if (comptime switch (@typeInfo(Reply)) {
        .@"struct", .@"union" => @hasDecl(Reply, "deinit"),
        else => false,
    }) {
        reply.deinit(allocator);
    }
}

test "typed Client API specializes no-reply, single, and multiple Cookies" {
    const MultipleRequest = struct {
        pub const opcode: u8 = 200;
        pub const response_kind: protocol.ResponseKind = .multiple;
        pub const Reply = u8;

        pub fn encode(_: @This(), _: *Writer, _: Endian) !void {}

        pub fn decode(_: Allocator, _: []const u8, _: Endian) !Reply {
            return 0;
        }

        pub fn isFinalReply(_: Reply) bool {
            return false;
        }
    };

    const client: *Client = undefined;
    const geometry_cookie = makeCookie(xproto.GetGeometry, 1, 1);
    const map_window_cookie = makeCookie(xproto.MapWindow, 1, 2);
    const multiple_cookie = makeCookie(MultipleRequest, 1, 3);

    try std.testing.expect(@TypeOf(geometry_cookie) == Cookie(xproto.GetGeometry));
    try std.testing.expect(@TypeOf(map_window_cookie) == Cookie(xproto.MapWindow));
    try std.testing.expect(@TypeOf(multiple_cookie) == Cookie(MultipleRequest));

    _ = @TypeOf(client.send(xproto.GetGeometry{ .drawable = 1 }));
    _ = @TypeOf(client.send(xproto.MapWindow{ .window = 1 }));
    _ = @TypeOf(client.wait(geometry_cookie));
    _ = @TypeOf(client.wait(map_window_cookie));
    _ = @TypeOf(client.wait(multiple_cookie));
    _ = @TypeOf(client.discard(multiple_cookie));
}

fn decodeTestReply(_: Allocator, bytes: []const u8, _: Endian) !u8 {
    if (bytes.len != 32 or bytes[0] != 1) return error.InvalidPacket;
    return bytes[8];
}

fn testReplyRequestType(
    comptime kind: protocol.ResponseKind,
    comptime request_opcode: u8,
) type {
    // Only multiple-response requests may declare isFinalReply.
    if (kind == .multiple) return struct {
        pub const opcode: u8 = request_opcode;
        pub const response_kind: protocol.ResponseKind = kind;
        pub const Reply = u8;

        pub fn encode(_: @This(), _: *Writer, _: Endian) !void {}

        pub const decode = decodeTestReply;

        pub fn isFinalReply(_: Reply) bool {
            return false;
        }
    };

    return struct {
        pub const opcode: u8 = request_opcode;
        pub const response_kind: protocol.ResponseKind = kind;
        pub const Reply = u8;

        pub fn encode(_: @This(), _: *Writer, _: Endian) !void {}

        pub const decode = decodeTestReply;
    };
}

const TestSingleRequest = testReplyRequestType(.single, 200);
const TestMultipleRequest = testReplyRequestType(.multiple, 201);
const OtherSingleRequest = testReplyRequestType(.single, 202);

const TestFinalMultipleRequest = struct {
    pub const opcode: u8 = 203;
    pub const response_kind: protocol.ResponseKind = .multiple;
    pub const Reply = u8;

    pub fn encode(_: @This(), _: *Writer, _: Endian) !void {}

    pub fn decode(_: Allocator, bytes: []const u8, _: Endian) !Reply {
        if (bytes.len != 32 or bytes[0] != 1) return error.InvalidPacket;
        return bytes[8];
    }

    pub fn isFinalReply(reply: Reply) bool {
        return reply == 0xff;
    }
};

const TestOwnedReplyRequest = struct {
    pub const opcode: u8 = 204;
    pub const response_kind: protocol.ResponseKind = .single;
    pub const Reply = struct {
        bytes: []u8,

        pub fn deinit(self: *@This(), allocator: Allocator) void {
            allocator.free(self.bytes);
        }
    };

    pub fn encode(_: @This(), _: *Writer, _: Endian) !void {}

    pub fn decode(allocator: Allocator, bytes: []const u8, _: Endian) !Reply {
        if (bytes.len != 32 or bytes[0] != 1) return error.InvalidPacket;
        const owned = try allocator.alloc(u8, 1);
        owned[0] = bytes[8];
        return .{ .bytes = owned };
    }
};

const TestMalformedReplyRequest = struct {
    pub const opcode: u8 = 205;
    pub const response_kind: protocol.ResponseKind = .single;
    pub const Reply = u8;

    pub fn encode(_: @This(), _: *Writer, _: Endian) !void {}

    pub fn decode(_: Allocator, _: []const u8, _: Endian) !Reply {
        return error.InvalidPacket;
    }
};

fn initTestClient(allocator: Allocator) Client {
    return .{
        .allocator = allocator,
        .client_id = 1,
        .byte_order = .little,
        .connection = undefined,
        .setup = .{
            .allocator = allocator,
            .status = .success,
        },
        .inbox = Inbox.init(allocator, .little),
    };
}

fn deinitTestClient(client: *Client) void {
    client.deinitOwnedState();
}

fn bindTestCookie(
    client: *Client,
    comptime RequestType: type,
    sequence: u64,
    token: u64,
) !Cookie(RequestType) {
    if (token == 0 or client.cookie_tokens.contains(token)) return error.InvalidCookieToken;
    try client.cookie_tokens.ensureUnusedCapacity(client.allocator, 1);
    try client.request_tokens.ensureUnusedCapacity(client.allocator, 1);
    client.cookie_tokens.putAssumeCapacityNoClobber(token, sequence);
    client.request_tokens.putAssumeCapacityNoClobber(sequence, token);
    return makeCookie(RequestType, client.client_id, token);
}

fn registerClientTestRequest(
    client: *Client,
    comptime RequestType: type,
    kind: Inbox.RequestKind,
) !struct {
    sequence: u64,
    token: u64,
    cookie: Cookie(RequestType),
} {
    const sequence = try client.inbox.registerRequestWithIdentity(kind, @typeName(RequestType));
    const token = sequence ^ 0x6a09_e667_f3bc_c909;
    const cookie = try bindTestCookie(client, RequestType, sequence, token);
    return .{ .sequence = sequence, .token = token, .cookie = cookie };
}

test "request registration reserves sync and application entries before queueing" {
    var failing_allocator = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    var client = initTestClient(failing_allocator.allocator());
    defer deinitTestClient(&client);

    client.inbox.requests_sent = 0xfffd;
    client.inbox.sequence_anchor = 0;

    try std.testing.expectError(
        error.OutOfMemory,
        client.registerRequest(TestSingleRequest, 0xabc0_0001),
    );
    try std.testing.expectEqual(@as(u64, 0xfffd), client.inbox.requests_sent);
    try std.testing.expect(client.inbox.synchronization_sequence == null);
    try std.testing.expectEqual(@as(usize, 0), client.inbox.entries.count());
}

test "outgoing request validation checks framing and negotiated limits" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const valid = [_]u8{ 200, 0, 1, 0 };
    try client.validateBytes(TestSingleRequest, &valid);

    var wrong_opcode = valid;
    wrong_opcode[0] = 201;
    try std.testing.expectError(
        error.InvalidRequestEncoding,
        client.validateBytes(TestSingleRequest, &wrong_opcode),
    );

    const unaligned = [_]u8{ 200, 0, 1, 0, 0 };
    try std.testing.expectError(
        error.InvalidRequestEncoding,
        client.validateBytes(TestSingleRequest, &unaligned),
    );

    var wrong_length = valid;
    wrong_length[2] = 2;
    try std.testing.expectError(
        error.InvalidRequestEncoding,
        client.validateBytes(TestSingleRequest, &wrong_length),
    );

    var extended_length = valid;
    extended_length[2] = 0;
    extended_length[3] = 0;
    try std.testing.expectError(
        error.BigRequestsUnsupported,
        client.validateBytes(TestSingleRequest, &extended_length),
    );

    client.setup.maximum_request_length = 1;
    const too_large = [_]u8{ 200, 0, 2, 0, 1, 2, 3, 4 };
    try std.testing.expectError(
        error.RequestTooLarge,
        client.validateBytes(TestSingleRequest, &too_large),
    );
}

test "no-reply and multiple waits request synchronization when needed" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    try std.testing.expect(client.needsWaitSync(xproto.MapWindow));
    try std.testing.expect(!client.needsWaitSync(TestSingleRequest));
    try std.testing.expect(client.needsWaitSync(TestMultipleRequest));

    const synchronization = try client.inbox.registerSync();
    try std.testing.expectEqual(@as(u64, 1), synchronization);
    try std.testing.expect(!client.needsWaitSync(xproto.MapWindow));
    try std.testing.expect(!client.needsWaitSync(TestMultipleRequest));
}

fn makeClientTestPacket(
    response_type: u8,
    sequence: u16,
    value: u8,
) [32]u8 {
    var bytes: [32]u8 = @splat(0);
    bytes[0] = response_type;
    bytes[2] = @truncate(sequence);
    bytes[3] = @truncate(sequence >> 8);

    if (response_type == 0) {
        bytes[1] = value;
    } else {
        bytes[8] = value;
    }

    return bytes;
}

test "out-of-order waits preserve replies and interleaved events" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const first_registration = try registerClientTestRequest(&client, TestSingleRequest, .single);
    const second_registration = try registerClientTestRequest(&client, TestSingleRequest, .single);
    const first_sequence = first_registration.sequence;
    const second_sequence = second_registration.sequence;
    const first_cookie = first_registration.cookie;
    const second_cookie = second_registration.cookie;

    const first_packet = makeClientTestPacket(1, @truncate(first_sequence), 0x11);
    var first_reader = Io.Reader.fixed(&first_packet);
    try client.inbox.receive(&first_reader);

    const event_packet = makeClientTestPacket(2, @truncate(second_sequence), 0);
    var event_reader = Io.Reader.fixed(&event_packet);
    try client.inbox.receive(&event_reader);

    const second_packet = makeClientTestPacket(1, @truncate(second_sequence), 0x22);
    var second_reader = Io.Reader.fixed(&second_packet);
    try client.inbox.receive(&second_reader);

    var second_response = try client.wait(second_cookie);
    defer second_response.deinit();
    try std.testing.expectEqual(@as(u8, 0x22), second_response.result.reply);

    var first_response = try client.wait(first_cookie);
    defer first_response.deinit();
    try std.testing.expectEqual(@as(u8, 0x11), first_response.result.reply);

    var event = client.inbox.popEvent().?;
    defer event.deinit();
    try std.testing.expectEqual(@as(u8, 2), event.bytes[0] & 0x7f);
}

test "transferred events survive Client-owned state cleanup" {
    var client = initTestClient(std.testing.allocator);
    var client_state_owned = true;
    defer {
        if (client_state_owned) deinitTestClient(&client);
    }

    const sequence = try client.inbox.registerRequest(.no_reply);
    const bytes = makeClientTestPacket(2, @truncate(sequence), 0);
    var reader = Io.Reader.fixed(&bytes);
    try client.inbox.receive(&reader);

    var event = client.inbox.popEvent() orelse return error.MissingEvent;
    deinitTestClient(&client);
    client_state_owned = false;

    defer event.deinit();
    try std.testing.expectEqual(@as(usize, 32), event.bytes.len);
    try std.testing.expectEqual(@as(u8, 2), event.bytes[0] & 0x7f);
}

test "owned responses survive Client-owned state cleanup" {
    var client = initTestClient(std.testing.allocator);
    var client_state_owned = true;
    defer {
        if (client_state_owned) deinitTestClient(&client);
    }

    const registration = try registerClientTestRequest(&client, TestOwnedReplyRequest, .single);
    const bytes = makeClientTestPacket(1, @truncate(registration.sequence), 0x7a);
    var reader = Io.Reader.fixed(&bytes);
    try client.inbox.receive(&reader);

    var response = try client.wait(registration.cookie);
    deinitTestClient(&client);
    client_state_owned = false;

    defer response.deinit();
    try std.testing.expectEqual(@as(u8, 0x7a), response.result.reply.bytes[0]);
}

test "decoder OutOfMemory preserves the packet for retry" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestOwnedReplyRequest, .single);
    const sequence = registration.sequence;
    const cookie = registration.cookie;

    const bytes = makeClientTestPacket(1, @truncate(sequence), 0x7a);
    var reader = Io.Reader.fixed(&bytes);
    try client.inbox.receive(&reader);

    var failing_allocator = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    client.allocator = failing_allocator.allocator();

    try std.testing.expectError(error.OutOfMemory, client.wait(cookie));

    client.allocator = std.testing.allocator;
    var response = try client.wait(cookie);
    defer response.deinit();

    try std.testing.expectEqual(@as(u8, 0x7a), response.result.reply.bytes[0]);
}

test "malformed typed replies are request-local failures" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const malformed_registration = try registerClientTestRequest(&client, TestMalformedReplyRequest, .single);
    const valid_registration = try registerClientTestRequest(&client, TestSingleRequest, .single);
    const malformed_sequence = malformed_registration.sequence;
    const valid_sequence = valid_registration.sequence;
    const malformed_cookie = malformed_registration.cookie;
    const valid_cookie = valid_registration.cookie;

    const malformed_packet = makeClientTestPacket(1, @truncate(malformed_sequence), 0);
    var malformed_reader = Io.Reader.fixed(&malformed_packet);
    try client.inbox.receive(&malformed_reader);

    const valid_packet = makeClientTestPacket(1, @truncate(valid_sequence), 0x4c);
    var valid_reader = Io.Reader.fixed(&valid_packet);
    try client.inbox.receive(&valid_reader);

    try std.testing.expectError(error.InvalidPacket, client.wait(malformed_cookie));
    try client.checkReady();

    var response = try client.wait(valid_cookie);
    defer response.deinit();
    try std.testing.expectEqual(@as(u8, 0x4c), response.result.reply);
}

test "Client wait decodes and consumes a single reply" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestSingleRequest, .single);
    const sequence = registration.sequence;
    const cookie = registration.cookie;

    const bytes = makeClientTestPacket(1, @truncate(sequence), 0x5a);
    var reader = Io.Reader.fixed(&bytes);
    try client.inbox.receive(&reader);

    var response = try client.wait(cookie);
    defer response.deinit();

    try std.testing.expect(std.meta.activeTag(response.result) == .reply);
    try std.testing.expectEqual(@as(u8, 0x5a), response.result.reply);
    try std.testing.expectError(error.InvalidCookie, client.wait(cookie));
}

test "Client wait reports completion of a no-reply request" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, xproto.MapWindow, .no_reply);
    const following = try client.inbox.registerRequest(.single);
    const cookie = registration.cookie;

    const bytes = makeClientTestPacket(2, @truncate(following), 0);
    var reader = Io.Reader.fixed(&bytes);
    try client.inbox.receive(&reader);

    var response = try client.wait(cookie);
    defer response.deinit();

    try std.testing.expect(std.meta.activeTag(response.result) == .success);
}

test "Client wait reports a missing reply after sequence progress" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestSingleRequest, .single);
    const following = try client.inbox.registerRequest(.no_reply);
    const cookie = registration.cookie;

    const event = makeClientTestPacket(2, @truncate(following), 0);
    var reader = Io.Reader.fixed(&event);
    try client.inbox.receive(&reader);

    try std.testing.expectError(error.MissingReply, client.wait(cookie));
    try std.testing.expectError(error.InvalidCookie, client.wait(cookie));
}

test "Client wait returns multiple replies before done" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestMultipleRequest, .multiple);
    const sequence = registration.sequence;
    const following = try client.inbox.registerRequest(.no_reply);
    const cookie = registration.cookie;

    const first_packet = makeClientTestPacket(1, @truncate(sequence), 0x11);
    var first_reader = Io.Reader.fixed(&first_packet);
    try client.inbox.receive(&first_reader);

    const second_packet = makeClientTestPacket(1, @truncate(sequence), 0x22);
    var second_reader = Io.Reader.fixed(&second_packet);
    try client.inbox.receive(&second_reader);

    const event = makeClientTestPacket(2, @truncate(following), 0);
    var event_reader = Io.Reader.fixed(&event);
    try client.inbox.receive(&event_reader);

    var first_response = try client.wait(cookie);
    defer first_response.deinit();
    try std.testing.expect(std.meta.activeTag(first_response.result) == .reply);
    try std.testing.expectEqual(@as(u8, 0x11), first_response.result.reply);

    var second_response = try client.wait(cookie);
    defer second_response.deinit();
    try std.testing.expect(std.meta.activeTag(second_response.result) == .reply);
    try std.testing.expectEqual(@as(u8, 0x22), second_response.result.reply);

    var done_response = try client.wait(cookie);
    defer done_response.deinit();
    try std.testing.expect(std.meta.activeTag(done_response.result) == .done);

    try std.testing.expectError(error.InvalidCookie, client.wait(cookie));
}

test "Client wait preserves the final multiple reply and then returns done" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestFinalMultipleRequest, .multiple);
    const sequence = registration.sequence;
    const cookie = registration.cookie;

    const ordinary_packet = makeClientTestPacket(1, @truncate(sequence), 0x31);
    var ordinary_reader = Io.Reader.fixed(&ordinary_packet);
    try client.inbox.receive(&ordinary_reader);

    const final_packet = makeClientTestPacket(1, @truncate(sequence), 0xff);
    var final_reader = Io.Reader.fixed(&final_packet);
    try client.inbox.receive(&final_reader);

    var ordinary_response = try client.wait(cookie);
    defer ordinary_response.deinit();
    try std.testing.expectEqual(@as(u8, 0x31), ordinary_response.result.reply);

    var final_response = try client.wait(cookie);
    defer final_response.deinit();
    try std.testing.expectEqual(@as(u8, 0xff), final_response.result.reply);

    var done_response = try client.wait(cookie);
    defer done_response.deinit();
    try std.testing.expect(done_response.result == .done);
    try std.testing.expectError(error.InvalidCookie, client.wait(cookie));
}

test "Client wait returns decoded X11 errors" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestSingleRequest, .single);
    const sequence = registration.sequence;
    const cookie = registration.cookie;

    const bytes = makeClientTestPacket(0, @truncate(sequence), 3);
    var reader = Io.Reader.fixed(&bytes);
    try client.inbox.receive(&reader);

    var response = try client.wait(cookie);
    defer response.deinit();

    try std.testing.expect(std.meta.activeTag(response.result) == .x11_error);
    try std.testing.expectEqual(@as(u8, 3), response.result.x11_error.code);
}

test "Client retains its first fatal failure" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    client.failure = error.ConnectionLost;

    try std.testing.expectError(error.ConnectionLost, client.checkReady());
    try std.testing.expectError(error.ConnectionLost, client.flush());
    try std.testing.expectError(error.ConnectionLost, client.waitEvent());
}

test "multiple-response requests terminate on an X11 error" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestMultipleRequest, .multiple);
    const sequence = registration.sequence;
    const cookie = registration.cookie;

    const bytes = makeClientTestPacket(0, @truncate(sequence), 5);
    var reader = Io.Reader.fixed(&bytes);
    try client.inbox.receive(&reader);

    var response = try client.wait(cookie);
    defer response.deinit();

    try std.testing.expect(response.result == .x11_error);
    try std.testing.expectEqual(@as(u8, 5), response.result.x11_error.code);
    try std.testing.expectError(error.InvalidCookie, client.wait(cookie));
}

test "Client rejects foreign Cookies and repeated discard" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestSingleRequest, .single);
    const cookie = registration.cookie;
    const foreign_cookie = makeCookie(TestSingleRequest, 2, registration.token);

    try std.testing.expectError(error.InvalidCookie, client.wait(foreign_cookie));

    const copied_cookie = cookie;
    try client.discard(cookie);
    try std.testing.expectError(error.InvalidCookie, client.discard(copied_cookie));
}

test "Client rejects Cookies retyped to another request type" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestSingleRequest, .single);
    const sequence = registration.sequence;
    const cookie = registration.cookie;
    const retyped_cookie = makeCookie(OtherSingleRequest, client.client_id, registration.token);

    const LookalikeCookie = enum(u128) {
        _,
        pub const Request = TestSingleRequest;
        pub const Response = protocol.ResponseFor(TestSingleRequest);
    };
    const lookalike_cookie: LookalikeCookie = @fromBackingInt(@backingInt(cookie));

    try std.testing.expectError(error.InvalidCookie, client.wait(lookalike_cookie));
    try std.testing.expectError(error.InvalidCookie, client.discard(lookalike_cookie));
    try std.testing.expectError(error.InvalidCookie, client.wait(retyped_cookie));
    try std.testing.expectError(error.InvalidCookie, client.discard(retyped_cookie));

    const bytes = makeClientTestPacket(1, @truncate(sequence), 0x6b);
    var reader = Io.Reader.fixed(&bytes);
    try client.inbox.receive(&reader);

    var response = try client.wait(cookie);
    defer response.deinit();
    try std.testing.expect(std.meta.activeTag(response.result) == .reply);
    try std.testing.expectEqual(@as(u8, 0x6b), response.result.reply);
}

test "Client rejects guessed tokens for another active request" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const first_sequence = try client.inbox.registerRequestWithIdentity(.single, @typeName(TestSingleRequest));
    const second_sequence = try client.inbox.registerRequestWithIdentity(.single, @typeName(TestSingleRequest));
    const first_token: u64 = 0x5a31_9cde_0011_2233;
    const second_token: u64 = 0xc482_6ef1_7788_9900;
    const first_cookie = try bindTestCookie(&client, TestSingleRequest, first_sequence, first_token);
    const second_cookie = try bindTestCookie(&client, TestSingleRequest, second_sequence, second_token);
    const guessed_cookie = makeCookie(TestSingleRequest, client.client_id, first_token + 1);

    try std.testing.expectEqual(@as(u64, 1), first_sequence);
    try std.testing.expectEqual(@as(u64, 2), second_sequence);
    try std.testing.expectError(error.InvalidCookie, client.wait(guessed_cookie));
    try std.testing.expectError(error.InvalidCookie, client.discard(guessed_cookie));

    try client.discard(first_cookie);
    try client.discard(second_cookie);
}

test "Client rejects already-buffered replies after a final multiple reply" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestFinalMultipleRequest, .multiple);
    const sequence = registration.sequence;
    const cookie = registration.cookie;

    const final_packet = makeClientTestPacket(1, @truncate(sequence), 0xff);
    var final_reader = Io.Reader.fixed(&final_packet);
    try client.inbox.receive(&final_reader);

    const trailing_packet = makeClientTestPacket(1, @truncate(sequence), 0x7f);
    var trailing_reader = Io.Reader.fixed(&trailing_packet);
    try client.inbox.receive(&trailing_reader);

    try std.testing.expectError(error.RepliesAfterFinalReply, client.wait(cookie));
    try std.testing.expectError(error.RepliesAfterFinalReply, client.checkReady());
}
