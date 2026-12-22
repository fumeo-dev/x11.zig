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

/// Allocates resource IDs from the range assigned to one X11 client.
///
/// The server's resource-id-mask is a contiguous run of bits. The base itself
/// is a valid ID; subsequent IDs advance by the mask's least significant bit.
const ResourceIdAllocator = struct {
    next_id: ?u32,
    max_id: u32,
    increment: u32,

    fn init(base: u32, mask: u32) ResourceIdAllocator {
        const increment = if (mask == 0) 0 else mask & (~mask + 1);
        return .{
            .next_id = if (mask == 0) null else base,
            .max_id = base | mask,
            .increment = increment,
        };
    }

    fn allocate(self: *ResourceIdAllocator) error{ResourceIdsExhausted}!u32 {
        const id = self.next_id orelse return error.ResourceIdsExhausted;

        // The empty subset is valid, so the base itself is the first ID.
        // Mark exhaustion before incrementing the final value.
        if (id == self.max_id) {
            self.next_id = null;
        } else {
            self.next_id = id + self.increment;
        }
        return id;
    }
};

var next_client_id: std.atomic.Value(u64) = .init(1);

const Lifecycle = union(enum) {
    ready,
    failed: anyerror,
    closed,
};

const ExtensionMetadata = struct {
    major_opcode: u8,
    first_event: u8,
    first_error: u8,
};

const ExtensionResolution = union(enum) {
    absent,
    present: ExtensionMetadata,
};

const ExtensionLookup = union(enum) {
    pending: Cookie(xproto.QueryExtension),
    resolved: ExtensionResolution,
};

const ExtensionLookupEntry = struct {
    /// Borrowed from the static extension descriptor.
    name: []const u8,
    lookup: ExtensionLookup,
};

/// A request-specific, copyable handle to one request sent by a Client.
///
/// The upper 64 bits identify the originating Client and the lower 64 bits
/// contain the full request sequence assigned by the Inbox.
pub fn Cookie(comptime RequestType: type) type {
    if (@hasDecl(RequestType, "Extension")) {
        protocol.validateExtensionRequest(RequestType);
    } else {
        protocol.validateRequest(RequestType);
    }

    return enum(u128) {
        _,

        pub const Request = RequestType;
        pub const Response = protocol.ResponseFor(RequestType);
    };
}

/// Copyable negotiated metadata for one extension on one Client.
///
/// The value is opaque. Its descriptor type prevents mixing extension
/// declarations, while its embedded Client identity prevents accidental
/// cross-connection use. It is not a security capability.
pub fn ExtensionInfo(comptime Extension: type) type {
    protocol.validateExtension(Extension);

    return enum(u128) {
        _,

        pub const Descriptor = Extension;

        pub fn majorOpcode(self: @This()) u8 {
            return @truncate(@as(u128, @backingInt(self)) >> 16);
        }

        pub fn firstEvent(self: @This()) u8 {
            return @truncate(@as(u128, @backingInt(self)) >> 8);
        }

        pub fn firstError(self: @This()) u8 {
            return @truncate(@as(u128, @backingInt(self)));
        }

        /// Converts an extension event offset to its wire response code.
        /// Returns null when the extension has no event base or the code
        /// would collide with GenericEvent / the send-event flag bit.
        pub fn eventCode(self: @This(), offset: u8) ?u8 {
            const base = self.firstEvent();
            if (base == 0) return null;
            const code = @as(u16, base) + offset;
            if (code > 0x7f or code == 35) return null;
            return @as(u8, @intCast(code));
        }

        /// Returns the extension-relative offset of an ordinary event code.
        /// `response_type` may include the high send-event flag bit.
        pub fn eventOffset(self: @This(), response_type: u8) ?u8 {
            const code = response_type & 0x7f;
            const base = self.firstEvent();
            if (base == 0 or code == 35 or code < base) return null;
            return code - base;
        }

        /// Converts an extension error offset to its wire error code.
        pub fn errorCode(self: @This(), offset: u8) ?u8 {
            const base = self.firstError();
            if (base == 0) return null;
            const code = @as(u16, base) + offset;
            if (code > @as(u16, std.math.maxInt(u8))) return null;
            return @as(u8, @intCast(code));
        }

        /// Returns a candidate extension-relative error offset. Callers still
        /// decide whether that offset is a known error; unknown raw codes are
        /// retained by `protocol.X11Error`.
        pub fn errorOffset(self: @This(), code: u8) ?u8 {
            const base = self.firstError();
            if (base == 0 or code < base) return null;
            return code - base;
        }

        /// Identifies a GenericEvent packet belonging to this extension and
        /// returns its 16-bit extension event type. Inbox owns packet framing.
        pub fn genericEventType(
            self: @This(),
            bytes: []const u8,
            byte_order: Endian,
        ) !?u16 {
            if (bytes.len < 32) return error.InvalidPacket;
            if ((bytes[0] & 0x7f) != 35 or bytes[1] != self.majorOpcode()) return null;
            var reader: Io.Reader = .fixed(bytes[8..10]);
            return try reader.takeInt(u16, byte_order);
        }
    };
}

/// An owned raw event packet transferred from the Client to its caller.
pub const Event = Inbox.Event;

/// The result of opening a Client while retaining a non-success setup response.
///
/// The `.client` variant owns an initialized Client. The `.handshake` variant
/// owns the server's failed or authentication-required Handshake.Response.
pub const OpenResult = union(enum) {
    client: Client,
    handshake: Handshake.Response,

    /// Releases the resource owned by the active result variant.
    pub fn deinit(self: *OpenResult) void {
        switch (self.*) {
            .client => |*client| client.close(),
            .handshake => |*response| response.deinit(),
        }
    }
};

/// Options used when opening a Client.
pub const OpenOptions = struct {
    /// Byte order used by the X11 connection and all subsequent requests.
    byte_order: Endian = .native,
    /// Optional X11 authorization protocol name.
    authorization_protocol_name: []const u8 = "",
    /// Data associated with the selected authorization protocol.
    authorization_protocol_data: []const u8 = "",
    /// Maximum complete server packet size in bytes, including its 32-byte header.
    /// Defaults to 64 MiB, enough for a raw 3840x2160 32-bit pixel payload.
    /// Raise it when larger legitimate replies are required.
    max_packet_size: usize = Inbox.default_max_packet_size,
};

allocator: Allocator,
client_id: u64,
byte_order: Endian,
connection: Connection,
resource_ids: ResourceIdAllocator,
setup: Handshake.Response,
inbox: Inbox,
extension_lookups: std.ArrayList(ExtensionLookupEntry) = .empty,
lifecycle: Lifecycle = .ready,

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
    var result = try openWithDiagnostics(allocator, io, display, options);

    switch (result) {
        .client => |*client| return client.*,
        .handshake => |*response| {
            const status = response.status;
            response.deinit();
            try ensureHandshakeSuccess(status);
            unreachable;
        },
    }
}

/// Opens a Client and preserves a valid non-success setup response.
///
/// On success, `.client` owns the initialized Client. If the server returns
/// `.failed` or `.authenticate`, `.handshake` owns that response, including
/// its allocated `reason`; the transport is closed before the result returns.
/// Transport, I/O, and malformed-response failures remain ordinary errors.
/// Call `OpenResult.deinit()` exactly once to release the active result.
pub fn openWithDiagnostics(
    allocator: Allocator,
    io: Io,
    display: Display,
    options: OpenOptions,
) !OpenResult {
    try validateOpenOptions(options);
    const client_id = try newClientId();

    var connection = try Connection.open(allocator, io, display);
    errdefer connection.close();

    const setup = try Handshake.perform(
        allocator,
        .{
            .byte_order = options.byte_order,
            .authorization_protocol_name = options.authorization_protocol_name,
            .authorization_protocol_data = options.authorization_protocol_data,
        },
        &connection,
    );

    switch (setup.status) {
        .success => return .{
            .client = .{
                .allocator = allocator,
                .client_id = client_id,
                .byte_order = options.byte_order,
                .connection = connection,
                .resource_ids = ResourceIdAllocator.init(
                    setup.resource_id_base orelse unreachable,
                    setup.resource_id_mask orelse unreachable,
                ),
                .setup = setup,
                .inbox = Inbox.initWithMaxPacketSize(
                    allocator,
                    options.byte_order,
                    options.max_packet_size,
                ),
            },
        },
        .failed, .authenticate => {
            connection.close();
            return handshakeOpenResult(setup);
        },
    }
}

fn validateOpenOptions(options: OpenOptions) error{InvalidMaxPacketSize}!void {
    if (options.max_packet_size < 32) return error.InvalidMaxPacketSize;
}

fn handshakeOpenResult(response: Handshake.Response) OpenResult {
    std.debug.assert(response.status != .success);
    return .{ .handshake = response };
}

fn ensureHandshakeSuccess(status: Handshake.Response.Status) error{ HandshakeFailed, AuthenticationRequired }!void {
    switch (status) {
        .success => {},
        .failed => return error.HandshakeFailed,
        .authenticate => return error.AuthenticationRequired,
    }
}

/// Closes the client session and releases all resources it owns.
///
/// Closing is idempotent. Outstanding Cookies become invalid.
pub fn close(self: *Client) void {
    if (!self.transitionToClosed()) return;

    self.deinitOwnedState();
    self.connection.close();
}

fn transitionToClosed(self: *Client) bool {
    switch (self.lifecycle) {
        .closed => return false,
        .ready, .failed => self.lifecycle = .closed,
    }
    return true;
}

fn fail(self: *Client, err: anyerror) void {
    switch (self.lifecycle) {
        .ready => self.lifecycle = .{ .failed = err },
        .failed, .closed => {},
    }
}

/// Releases Client-owned state without closing the transport.
///
/// Kept separate so ownership tests can verify that transferred Events and
/// Responses no longer depend on the Inbox or setup data.
fn deinitOwnedState(self: *Client) void {
    self.inbox.deinit();
    self.extension_lookups.deinit(self.allocator);
    self.setup.deinit();
}

/// Allocates the next unique resource ID assigned to this Client.
///
/// The same sequence is shared by all resource types. IDs are not reused
/// after allocation, even when the corresponding server resource is freed.
/// Returns `error.ResourceIdsExhausted` when the assigned range is consumed.
pub fn allocateResourceId(self: *Client) !u32 {
    try self.checkReady();
    return self.resource_ids.allocate();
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
    try self.validateRequestSize(bytes);

    const sequence = try self.registerRequest(RequestType);
    self.writeBytes(bytes) catch |err| return err;

    return makeCookie(RequestType, self.client_id, sequence);
}

/// Queues QueryExtension without waiting. Repeated prefetches of the same
/// case-sensitive name share the existing pending or resolved lookup.
pub fn prefetchExtension(self: *Client, comptime Extension: type) !void {
    protocol.validateExtension(Extension);
    try self.checkReady();
    if (self.findExtensionLookup(Extension.name) != null) return;

    // Reserve before send(): after the request is registered and queued, the
    // pending Cookie must have a cache entry that Client.close() can release.
    try self.extension_lookups.ensureUnusedCapacity(self.allocator, 1);
    const cookie = try self.send(xproto.QueryExtension{ .name = Extension.name });
    self.extension_lookups.appendAssumeCapacity(.{
        .name = Extension.name,
        .lookup = .{ .pending = cookie },
    });
}

/// Resolves a cached or newly queried extension. Returns null when the
/// server reports that the extension is absent; pending prefetches are waited.
pub fn extensionInfo(
    self: *Client,
    comptime Extension: type,
) !?ExtensionInfo(Extension) {
    protocol.validateExtension(Extension);
    try self.checkReady();
    try self.prefetchExtension(Extension);

    const index = self.findExtensionLookup(Extension.name) orelse unreachable;
    switch (self.extension_lookups.items[index].lookup) {
        .resolved => |resolution| return switch (resolution) {
            .absent => null,
            .present => |metadata| makeExtensionInfo(Extension, self.client_id, metadata),
        },
        .pending => |cookie| {
            var response = self.wait(cookie) catch |err| {
                if (err != error.OutOfMemory) self.removeExtensionLookup(index);
                return err;
            };
            defer response.deinit();

            const resolution: ExtensionResolution = switch (response.result) {
                .reply => |reply| if (reply.present)
                    .{ .present = .{
                        .major_opcode = reply.major_opcode,
                        .first_event = reply.first_event,
                        .first_error = reply.first_error,
                    } }
                else
                    .absent,
                .x11_error => {
                    self.removeExtensionLookup(index);
                    return error.ExtensionQueryFailed;
                },
            };

            self.extension_lookups.items[index].lookup = .{ .resolved = resolution };
            return switch (resolution) {
                .absent => null,
                .present => |metadata| makeExtensionInfo(Extension, self.client_id, metadata),
            };
        },
    }
}

/// Encodes and queues a typed extension request using the server-assigned
/// major opcode. The extension declaration still owns the complete packet.
pub fn sendExtension(
    self: *Client,
    info: anytype,
    request: anytype,
) !Cookie(@TypeOf(request)) {
    try self.checkReady();

    const RequestType = @TypeOf(request);
    protocol.validateExtensionRequest(RequestType);
    if (comptime @TypeOf(info) != ExtensionInfo(RequestType.Extension)) {
        return error.ExtensionMismatch;
    }

    const info_raw: u128 = @backingInt(info);
    const info_client_id: u64 = @truncate(info_raw >> 64);
    if (info_client_id != self.client_id) return error.ForeignExtensionInfo;

    const index = self.findExtensionLookup(RequestType.Extension.name) orelse {
        return error.InvalidExtensionInfo;
    };
    const metadata = switch (self.extension_lookups.items[index].lookup) {
        .pending => return error.ExtensionNotReady,
        .resolved => |resolution| switch (resolution) {
            .absent => return error.ExtensionNotPresent,
            .present => |cached| cached,
        },
    };
    const supplied = extensionMetadataFromInfo(info);
    if (!std.meta.eql(metadata, supplied)) return error.InvalidExtensionInfo;

    var encoded: Writer.Allocating = .init(self.allocator);
    defer encoded.deinit();
    try RequestType.encode(request, metadata.major_opcode, &encoded.writer, self.byte_order);
    const bytes = encoded.written();
    try self.validateRequestSize(bytes);

    const sequence = try self.registerRequest(RequestType);
    self.writeBytes(bytes) catch |err| return err;
    return makeCookie(RequestType, self.client_id, sequence);
}

/// Checks the complete request buffer without interpreting its header.
/// X11's setup maximum is expressed in four-byte words.
fn validateRequestSize(self: *const Client, bytes: []const u8) !void {
    if (bytes.len < 4 or bytes.len % 4 != 0) return error.InvalidRequestLength;
    const maximum_words = self.setup.maximum_request_length orelse {
        return error.MissingMaximumRequestLength;
    };
    if (bytes.len / 4 > maximum_words) return error.RequestTooLarge;
}

/// Flushes all queued requests to the X server.
pub fn flush(self: *Client) !void {
    try self.checkReady();

    self.connection.writer().flush() catch |err| {
        self.fail(err);
        return err;
    };
}

/// Reads and routes one currently available input chunk without blocking.
///
/// `true` means bytes were read from the transport; `false` means no new
/// transport bytes were ready. Allocation failures preserve staged Inbox input
/// for a later retry. `PollUnavailable` does not fail the Client; other
/// transport or framing errors retain the ordinary sticky-failure behavior.
pub fn pollInput(self: *Client) !bool {
    try self.checkReady();

    const buffer = self.inbox.readBuffer() catch |err| {
        if (err != error.OutOfMemory) self.fail(err);
        return err;
    };

    const count = self.connection.readAvailable(buffer) catch |err| {
        if (err != error.PollUnavailable) self.fail(err);
        return err;
    };
    const available = count orelse return false;

    self.inbox.receiveAvailable(available) catch |err| {
        if (err != error.OutOfMemory) self.fail(err);
        return err;
    };
    return true;
}

/// Returns the borrowed socket handle for external read-readiness registration.
/// The Connection retains ownership; callers must not perform I/O or close it.
pub fn socketHandle(self: *const Client) !Io.net.Socket.Handle {
    try self.checkReady();
    return self.connection.socketHandle();
}

/// Returns a completed Cookie response without waiting for future input.
///
/// A pending request causes at most one non-blocking input read. This method
/// never flushes requests or queues the synchronization barrier used by `wait`.
pub fn poll(self: *Client, cookie: anytype) !?responseOf(@TypeOf(cookie)) {
    try self.checkReady();
    const sequence = try self.cookieSeq(cookie);

    const state = self.inbox.status(sequence) catch |err| {
        if (err == error.InvalidSequence) return error.InvalidCookie;
        return err;
    };
    if (std.meta.activeTag(state) == .pending) {
        _ = try self.pollInput();
        const updated = self.inbox.status(sequence) catch |err| {
            if (err == error.InvalidSequence) return error.InvalidCookie;
            return err;
        };
        if (std.meta.activeTag(updated) == .pending) return null;
    }

    // wait() sees an already completed state here, so it only performs the
    // established decoding/ownership transition and cannot block or flush.
    return try self.wait(cookie);
}

/// Transfers the oldest queued event, reading input once only when necessary.
pub fn pollEvent(self: *Client) !?Event {
    try self.checkReady();
    if (self.inbox.popEvent()) |event| return event;
    _ = try self.pollInput();
    return self.inbox.popEvent();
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
                if (self.needsWaitSync(RequestType, sequence)) {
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
                        return err;
                    };

                    try self.inbox.consume(sequence);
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
                        return err;
                    };
                    errdefer deinitReply(RequestType.Reply, self.allocator, &reply);

                    if (comptime RequestType.response_kind == .multiple) {
                        if (comptime @hasDecl(RequestType, "isFinalReply")) {
                            if (RequestType.isFinalReply(reply)) {
                                self.inbox.markFinal(sequence) catch |err| {
                                    if (err == error.RepliesAfterFinalReply) {
                                        self.fail(err);
                                    }
                                    return err;
                                };
                            }
                        }
                    }

                    try self.inbox.consume(sequence);
                    return .{
                        .allocator = self.allocator,
                        .result = .{ .reply = reply },
                    };
                }
            },
            .success => {
                if (comptime RequestType.response_kind == .no_reply) {
                    try self.inbox.finishResult(sequence);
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
                return error.MissingReply;
            },
            .done => {
                if (comptime RequestType.response_kind == .multiple) {
                    try self.inbox.finish(sequence);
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

fn findExtensionLookup(self: *const Client, name: []const u8) ?usize {
    for (self.extension_lookups.items, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.name, name)) return index;
    }
    return null;
}

fn removeExtensionLookup(self: *Client, index: usize) void {
    const last_index = self.extension_lookups.items.len - 1;
    if (index != last_index) {
        self.extension_lookups.items[index] = self.extension_lookups.items[last_index];
    }
    self.extension_lookups.items.len = last_index;
}

fn makeExtensionInfo(
    comptime Extension: type,
    client_id: u64,
    metadata: ExtensionMetadata,
) ExtensionInfo(Extension) {
    const value = (@as(u128, client_id) << 64) |
        (@as(u128, metadata.major_opcode) << 16) |
        (@as(u128, metadata.first_event) << 8) |
        metadata.first_error;
    return @fromBackingInt(value);
}

fn extensionMetadataFromInfo(info: anytype) ExtensionMetadata {
    const value: u128 = @backingInt(info);
    return .{
        .major_opcode = @truncate(value >> 16),
        .first_event = @truncate(value >> 8),
        .first_error = @truncate(value),
    };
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
    sequence: u64,
) Cookie(RequestType) {
    const value = (@as(u128, client_id) << 64) | sequence;
    return @fromBackingInt(@intCast(value));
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
    const sequence: u64 = @truncate(value);

    if (client_id != self.client_id or sequence == 0) {
        return error.InvalidCookie;
    }

    if (!self.inbox.matchesRequestIdentity(sequence, @typeName(RequestType))) {
        return error.InvalidCookie;
    }
    return sequence;
}

fn needsWaitSync(
    self: *const Client,
    comptime RequestType: type,
    sequence: u64,
) bool {
    return switch (RequestType.response_kind) {
        .no_reply => self.inbox.last_sequence_expected <= sequence,
        .multiple => if (comptime @hasDecl(RequestType, "isFinalReply"))
            false
        else
            self.inbox.last_sequence_expected <= sequence,
        .single => false,
    };
}

fn registerRequest(self: *Client, comptime RequestType: type) !u64 {
    const needs_sync = RequestType.response_kind == .no_reply and self.inbox.needsSync();
    const additional_entries: usize = 1 + @as(usize, @intFromBool(needs_sync));
    try self.inbox.reserveRequestEntries(additional_entries);

    if (needs_sync) try self.queueSync();

    const inbox_kind: Inbox.RequestKind = switch (RequestType.response_kind) {
        .no_reply => .no_reply,
        .single => .single,
        .multiple => .multiple,
    };

    return self.inbox.registerRequestWithIdentity(
        inbox_kind,
        @typeName(RequestType),
    );
}

fn queueSync(self: *Client) !void {
    // A synchronization request is an ordinary single-reply request. Discard
    // it immediately so Inbox drains its reply without a separate sync state.
    try self.inbox.reserveRequestEntries(1);
    try self.inbox.reserveDiscardCapacity(1);
    const sequence = try self.inbox.registerRequest(.single);
    try self.inbox.discard(sequence);

    var bytes: [4]u8 = undefined;
    var writer = Writer.fixed(&bytes);
    xproto.GetInputFocus.encode(.{}, &writer, self.byte_order) catch |err| {
        self.fail(err);
        return err;
    };

    self.writeBytes(writer.buffered()) catch |err| return err;
}

fn writeBytes(self: *Client, bytes: []const u8) !void {
    self.connection.writer().writeAll(bytes) catch |err| {
        self.fail(err);
        return err;
    };
}

fn receive(self: *Client) !void {
    self.inbox.receive(self.connection.reader()) catch |err| {
        self.fail(err);
        return err;
    };
}

fn checkReady(self: *const Client) !void {
    switch (self.lifecycle) {
        .ready => {},
        .failed => |err| return err,
        .closed => return error.ClientClosed,
    }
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
    const query_tree_cookie = makeCookie(xproto.QueryTree, 1, 4);

    try std.testing.expect(@TypeOf(geometry_cookie) == Cookie(xproto.GetGeometry));
    try std.testing.expect(@TypeOf(map_window_cookie) == Cookie(xproto.MapWindow));
    try std.testing.expect(@TypeOf(multiple_cookie) == Cookie(MultipleRequest));
    try std.testing.expect(@TypeOf(query_tree_cookie) == Cookie(xproto.QueryTree));

    _ = @TypeOf(client.send(xproto.GetGeometry{ .drawable = 1 }));
    _ = @TypeOf(client.send(xproto.MapWindow{ .window = 1 }));
    _ = @TypeOf(client.send(xproto.QueryTree{ .window = 1 }));
    _ = @TypeOf(client.wait(geometry_cookie));
    _ = @TypeOf(client.wait(map_window_cookie));
    _ = @TypeOf(client.wait(multiple_cookie));
    _ = @TypeOf(client.wait(query_tree_cookie));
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

fn initTestConnection(allocator: Allocator) !struct {
    connection: Connection,
    peer: Io.net.Socket,
} {
    const listen_address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_address.listen(std.testing.io, .{});
    defer server.deinit(std.testing.io);

    const client_stream = try server.socket.address.connect(std.testing.io, .{ .mode = .stream });
    errdefer client_stream.close(std.testing.io);
    const peer_stream = try server.accept(std.testing.io);
    errdefer peer_stream.close(std.testing.io);

    const reader_buffer = try allocator.alloc(u8, 4096);
    errdefer allocator.free(reader_buffer);
    const writer_buffer = try allocator.alloc(u8, 4096);
    errdefer allocator.free(writer_buffer);

    return .{
        .connection = .{
            .allocator = allocator,
            .io = std.testing.io,
            .reader_buffer = reader_buffer,
            .writer_buffer = writer_buffer,
            .stream_reader = client_stream.reader(std.testing.io, reader_buffer),
            .stream_writer = client_stream.writer(std.testing.io, writer_buffer),
        },
        .peer = peer_stream.socket,
    };
}

fn initTestClient(allocator: Allocator) Client {
    return .{
        .allocator = allocator,
        .client_id = 1,
        .byte_order = .little,
        .connection = undefined,
        .setup = .{
            .allocator = allocator,
            .status = .success,
            .maximum_request_length = std.math.maxInt(u16),
            .resource_id_base = 0x1000,
            .resource_id_mask = 0x0000000c,
        },
        .inbox = Inbox.init(allocator, .little),
        .resource_ids = ResourceIdAllocator.init(0x1000, 0x0000000c),
    };
}

test "Client allocates unique resource IDs until its assigned range is exhausted" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    try std.testing.expectEqual(@as(u32, 0x1000), try client.allocateResourceId());
    try std.testing.expectEqual(@as(u32, 0x1004), try client.allocateResourceId());
    try std.testing.expectEqual(@as(u32, 0x1008), try client.allocateResourceId());
    try std.testing.expectEqual(@as(u32, 0x100c), try client.allocateResourceId());
    try std.testing.expectError(error.ResourceIdsExhausted, client.allocateResourceId());
    try std.testing.expectError(error.ResourceIdsExhausted, client.allocateResourceId());
}

test "resource ID allocator advances through an unshifted mask" {
    var resource_ids = ResourceIdAllocator.init(0x20000000, 0x00000003);
    try std.testing.expectEqual(@as(u32, 0x20000000), try resource_ids.allocate());
    try std.testing.expectEqual(@as(u32, 0x20000001), try resource_ids.allocate());
    try std.testing.expectEqual(@as(u32, 0x20000002), try resource_ids.allocate());
    try std.testing.expectEqual(@as(u32, 0x20000003), try resource_ids.allocate());
    try std.testing.expectError(error.ResourceIdsExhausted, resource_ids.allocate());
}

test "resource ID allocator reports an empty assigned range as exhausted" {
    var resource_ids = ResourceIdAllocator.init(0x2000, 0);
    try std.testing.expectError(error.ResourceIdsExhausted, resource_ids.allocate());
}

fn deinitTestClient(client: *Client) void {
    client.deinitOwnedState();
}

fn registerClientTestRequest(
    client: *Client,
    comptime RequestType: type,
    kind: Inbox.RequestKind,
) !struct {
    sequence: u64,
    cookie: Cookie(RequestType),
} {
    const sequence = try client.inbox.registerRequestWithIdentity(kind, @typeName(RequestType));
    const cookie = makeCookie(RequestType, client.client_id, sequence);
    return .{ .sequence = sequence, .cookie = cookie };
}

test "OpenOptions reject packet limits smaller than a fixed header" {
    const defaults = OpenOptions{};
    try std.testing.expectError(
        error.InvalidMaxPacketSize,
        validateOpenOptions(.{ .max_packet_size = 31 }),
    );
    try validateOpenOptions(.{ .max_packet_size = 32 });
    try std.testing.expectEqual(@as(usize, 64 * 1024 * 1024), defaults.max_packet_size);
}

test "diagnostic open result preserves a failed setup response" {
    var result = handshakeOpenResult(.{
        .allocator = std.testing.allocator,
        .status = .failed,
        .protocol_major = 11,
        .protocol_minor = 0,
        .reason = try std.testing.allocator.dupe(u8, "denied"),
    });
    defer result.deinit();

    switch (result) {
        .client => return error.ExpectedHandshakeResponse,
        .handshake => |*response| {
            try std.testing.expectEqual(Handshake.Response.Status.failed, response.status);
            try std.testing.expectEqualSlices(u8, "denied", response.reason.?);
        },
    }
}

test "diagnostic open result preserves an authentication-required response" {
    var result = handshakeOpenResult(.{
        .allocator = std.testing.allocator,
        .status = .authenticate,
        .reason = try std.testing.allocator.dupe(u8, "need auth!"),
    });
    defer result.deinit();

    switch (result) {
        .client => return error.ExpectedHandshakeResponse,
        .handshake => |*response| {
            try std.testing.expectEqual(Handshake.Response.Status.authenticate, response.status);
            try std.testing.expectEqualSlices(u8, "need auth!", response.reason.?);
        },
    }
}

test "legacy Client open errors remain specific to setup status" {
    try std.testing.expectError(
        error.HandshakeFailed,
        ensureHandshakeSuccess(.failed),
    );
    try std.testing.expectError(
        error.AuthenticationRequired,
        ensureHandshakeSuccess(.authenticate),
    );
    try ensureHandshakeSuccess(.success);
}

test "request registration reserves entries before queueing a discarded barrier" {
    var failing_allocator = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    var client = initTestClient(failing_allocator.allocator());
    defer deinitTestClient(&client);

    client.inbox.last_sequence_sent = 0xfffd;
    client.inbox.last_sequence_read = 0;
    client.inbox.last_sequence_expected = 0;

    try std.testing.expectError(
        error.OutOfMemory,
        client.registerRequest(xproto.MapWindow),
    );
    try std.testing.expectEqual(@as(u64, 0xfffd), client.inbox.last_sequence_sent);
    try std.testing.expectEqual(@as(u64, 0), client.inbox.last_sequence_expected);
    try std.testing.expectEqual(@as(usize, 0), client.inbox.entries.count());
}

test "no-reply and multiple waits need a later response reference" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const no_reply = try client.inbox.registerRequest(.no_reply);
    try std.testing.expect(client.needsWaitSync(xproto.MapWindow, no_reply));
    try std.testing.expect(!client.needsWaitSync(TestSingleRequest, no_reply));

    _ = try client.inbox.registerRequest(.single);
    try std.testing.expect(!client.needsWaitSync(xproto.MapWindow, no_reply));

    const multiple = try client.inbox.registerRequest(.multiple);
    try std.testing.expect(client.needsWaitSync(TestMultipleRequest, multiple));
    _ = try client.inbox.registerRequest(.single);
    try std.testing.expect(!client.needsWaitSync(TestMultipleRequest, multiple));

    const final_multiple = try client.inbox.registerRequest(.multiple);
    try std.testing.expect(!client.needsWaitSync(TestFinalMultipleRequest, final_multiple));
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

test "QueryTree Client response retries allocation and owns its child list" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, xproto.QueryTree, .single);
    var bytes: [36]u8 = @splat(0);
    bytes[0] = 1;
    bytes[2] = @truncate(registration.sequence);
    bytes[3] = @truncate(registration.sequence >> 8);
    bytes[4] = 1;
    bytes[8] = 0x44;
    bytes[9] = 0x33;
    bytes[10] = 0x22;
    bytes[11] = 0x11;
    bytes[12] = 0xdd;
    bytes[13] = 0xcc;
    bytes[14] = 0xbb;
    bytes[15] = 0xaa;
    bytes[16] = 1;
    bytes[32] = 0x78;
    bytes[33] = 0x56;
    bytes[34] = 0x34;
    bytes[35] = 0x12;
    var reader = Io.Reader.fixed(&bytes);
    try client.inbox.receive(&reader);

    var failing_allocator = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    client.allocator = failing_allocator.allocator();
    try std.testing.expectError(error.OutOfMemory, client.wait(registration.cookie));
    try client.checkReady();

    client.allocator = std.testing.allocator;
    var response = try client.wait(registration.cookie);
    defer response.deinit();

    try std.testing.expectEqual(@as(u32, 0x11223344), response.result.reply.root);
    try std.testing.expectEqual(@as(u32, 0xaabbccdd), response.result.reply.parent);
    try std.testing.expectEqualSlices(u32, &[_]u32{0x12345678}, response.result.reply.children);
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
    try client.checkReady();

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

test "Client poll returns a queued response without reading the connection" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestSingleRequest, .single);
    const bytes = makeClientTestPacket(1, @truncate(registration.sequence), 0x6b);
    var reader = Io.Reader.fixed(&bytes);
    try client.inbox.receive(&reader);

    var response = (try client.poll(registration.cookie)) orelse return error.MissingResponse;
    defer response.deinit();
    try std.testing.expectEqual(@as(u8, 0x6b), response.result.reply);
}

test "Client poll returns null for a pending request when no input is ready" {
    var pair = try initTestConnection(std.testing.allocator);
    defer pair.peer.close(std.testing.io);

    var client = initTestClient(std.testing.allocator);
    client.connection = pair.connection;
    defer client.close();

    const registration = try registerClientTestRequest(&client, TestSingleRequest, .single);
    const sent_before_poll = client.inbox.last_sequence_sent;
    try std.testing.expect((try client.poll(registration.cookie)) == null);
    try std.testing.expectEqual(sent_before_poll, client.inbox.last_sequence_sent);
    try client.checkReady();
}

test "Client pollEvent transfers an already queued event without reading" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const sequence = try client.inbox.registerRequest(.no_reply);
    const bytes = makeClientTestPacket(2, @truncate(sequence), 0);
    var reader = Io.Reader.fixed(&bytes);
    try client.inbox.receive(&reader);

    var event = (try client.pollEvent()) orelse return error.MissingEvent;
    defer event.deinit();
    try std.testing.expectEqual(@as(u8, 2), event.bytes[0] & 0x7f);
}

test "Client pollInput returns false when no transport bytes are ready" {
    var pair = try initTestConnection(std.testing.allocator);
    defer pair.peer.close(std.testing.io);

    var client = initTestClient(std.testing.allocator);
    client.connection = pair.connection;
    defer client.close();

    try std.testing.expect(!try client.pollInput());
    try client.checkReady();
}

test "Client poll returns successive multiple replies and then done" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestFinalMultipleRequest, .multiple);
    const ordinary_packet = makeClientTestPacket(1, @truncate(registration.sequence), 0x31);
    const final_packet = makeClientTestPacket(1, @truncate(registration.sequence), 0xff);
    var ordinary_reader = Io.Reader.fixed(&ordinary_packet);
    var final_reader = Io.Reader.fixed(&final_packet);
    try client.inbox.receive(&ordinary_reader);
    try client.inbox.receive(&final_reader);

    var ordinary = (try client.poll(registration.cookie)) orelse return error.MissingResponse;
    defer ordinary.deinit();
    try std.testing.expectEqual(@as(u8, 0x31), ordinary.result.reply);

    var final = (try client.poll(registration.cookie)) orelse return error.MissingFinalResponse;
    defer final.deinit();
    try std.testing.expectEqual(@as(u8, 0xff), final.result.reply);

    var done = (try client.poll(registration.cookie)) orelse return error.MissingCompletion;
    defer done.deinit();
    try std.testing.expect(done.result == .done);
}

test "Client socketHandle returns the borrowed Connection handle" {
    var pair = try initTestConnection(std.testing.allocator);
    defer pair.peer.close(std.testing.io);

    var client = initTestClient(std.testing.allocator);
    client.connection = pair.connection;
    defer client.close();

    try std.testing.expectEqual(client.connection.socketHandle(), try client.socketHandle());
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
    try std.testing.expectEqual(protocol.xproto.ErrorCode.bad_window, response.result.x11_error.code);
    try client.checkReady();
}

test "Client retains its first fatal failure" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    client.fail(error.ConnectionLost);
    client.fail(error.SecondFailure);

    switch (client.lifecycle) {
        .failed => |err| try std.testing.expect(err == error.ConnectionLost),
        else => return error.ExpectedFailedClient,
    }

    try std.testing.expectError(error.ConnectionLost, client.checkReady());
    try std.testing.expectError(error.ConnectionLost, client.flush());
    try std.testing.expectError(error.ConnectionLost, client.waitEvent());
}

test "failed Client close releases resources and is idempotent" {
    var pair = try initTestConnection(std.testing.allocator);
    defer pair.peer.close(std.testing.io);

    var client = initTestClient(std.testing.allocator);
    client.connection = pair.connection;
    defer client.close();

    client.setup.reason = try std.testing.allocator.dupe(u8, "setup diagnostic");
    const event_bytes = makeClientTestPacket(2, 0, 0);
    var reader = Io.Reader.fixed(&event_bytes);
    try client.inbox.receive(&reader);

    client.fail(error.ConnectionLost);
    client.close();
    try std.testing.expectError(error.ClientClosed, client.checkReady());
    client.close();

    const peer_stream = Io.net.Stream{ .socket = pair.peer };
    var peer_buffer: [1]u8 = undefined;
    var peer_reader = peer_stream.reader(std.testing.io, &peer_buffer);
    var byte: [1]u8 = undefined;
    try std.testing.expectError(error.EndOfStream, peer_reader.interface.readSliceAll(&byte));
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
    try std.testing.expectEqual(protocol.xproto.ErrorCode.bad_atom, response.result.x11_error.code);
    try std.testing.expectError(error.InvalidCookie, client.wait(cookie));
}

test "Client rejects foreign Cookies and repeated discard" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const registration = try registerClientTestRequest(&client, TestSingleRequest, .single);
    var other_client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&other_client);
    other_client.client_id = 2;
    const other_registration = try registerClientTestRequest(&other_client, TestSingleRequest, .single);
    const cookie = registration.cookie;

    try std.testing.expectEqual(registration.sequence, other_registration.sequence);
    try std.testing.expectError(error.InvalidCookie, other_client.wait(cookie));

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
    const retyped_cookie = makeCookie(OtherSingleRequest, client.client_id, registration.sequence);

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

test "Cookies encode the full request sequence" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    client.inbox.last_sequence_sent = 0x1_0000_0000;
    client.inbox.last_sequence_read = client.inbox.last_sequence_sent;
    client.inbox.last_sequence_expected = client.inbox.last_sequence_sent;
    client.inbox.last_sequence_done = client.inbox.last_sequence_sent;

    const registration = try registerClientTestRequest(&client, TestSingleRequest, .single);
    const value: u128 = @backingInt(registration.cookie);
    const encoded_client_id: u64 = @truncate(value >> 64);
    const encoded_sequence: u64 = @truncate(value);

    try std.testing.expect(registration.sequence > std.math.maxInt(u16));
    try std.testing.expectEqual(client.client_id, encoded_client_id);
    try std.testing.expectEqual(registration.sequence, encoded_sequence);
    try std.testing.expectEqual(registration.sequence, try client.cookieSeq(registration.cookie));

    const inactive_cookie = makeCookie(TestSingleRequest, client.client_id, registration.sequence + 1);
    try std.testing.expectError(error.InvalidCookie, client.cookieSeq(inactive_cookie));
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

const ClientTestExtension = struct {
    pub const name = "TEST";
};
const ClientTestMissingExtension = struct {
    pub const name = "MISSING";
};
const ClientTestOtherExtension = struct {
    pub const name = "OTHER";
};

const ClientTestExtensionRequest = struct {
    value: u32,

    pub const Extension = ClientTestExtension;
    pub const response_kind: protocol.ResponseKind = .single;
    pub const Reply = u8;

    pub fn encode(self: @This(), major_opcode: u8, writer: *Writer, byte_order: Endian) !void {
        try protocol.writeExtensionRequestHeader(writer, major_opcode, 7, 2, byte_order);
        try writer.writeInt(u32, self.value, byte_order);
    }

    pub const decode = decodeTestReply;
};

const ClientTestShortExtensionRequest = struct {
    pub const Extension = ClientTestExtension;
    pub const response_kind: protocol.ResponseKind = .no_reply;
    pub const Reply = void;

    pub fn encode(_: @This(), _: u8, writer: *Writer, _: Endian) !void {
        try writer.writeAll(&[_]u8{ 201, 7, 2, 0, 0 });
    }
};

const ClientTestShortRequest = struct {
    pub const opcode: u8 = 210;
    pub const response_kind: protocol.ResponseKind = .no_reply;
    pub const Reply = void;

    pub fn encode(_: @This(), writer: *Writer, _: Endian) !void {
        try writer.writeAll(&[_]u8{ 210, 0, 0 });
    }
};

const ClientTestOversizedRequest = struct {
    pub const opcode: u8 = 211;
    pub const response_kind: protocol.ResponseKind = .no_reply;
    pub const Reply = void;

    pub fn encode(_: @This(), writer: *Writer, _: Endian) !void {
        try writer.splatByteAll(0, 8);
    }
};

fn makeQueryExtensionReply(
    sequence: u16,
    present: bool,
    major_opcode: u8,
    first_event: u8,
    first_error: u8,
    byte_order: Endian,
) [32]u8 {
    var bytes: [32]u8 = @splat(0);
    bytes[0] = 1;
    switch (byte_order) {
        .little => {
            bytes[2] = @truncate(sequence);
            bytes[3] = @truncate(sequence >> 8);
        },
        .big => {
            bytes[2] = @truncate(sequence >> 8);
            bytes[3] = @truncate(sequence);
        },
    }
    bytes[8] = @intFromBool(present);
    bytes[9] = major_opcode;
    bytes[10] = first_event;
    bytes[11] = first_error;
    return bytes;
}

test "ExtensionInfo maps dynamic event/error bases and identifies GenericEvent" {
    const metadata = ExtensionMetadata{
        .major_opcode = 201,
        .first_event = 70,
        .first_error = 150,
    };
    const info = makeExtensionInfo(ClientTestExtension, 7, metadata);

    try std.testing.expectEqual(@as(u8, 201), info.majorOpcode());
    try std.testing.expectEqual(@as(u8, 70), info.firstEvent());
    try std.testing.expectEqual(@as(u8, 150), info.firstError());
    try std.testing.expectEqual(@as(?u8, 70), info.eventCode(0));
    try std.testing.expectEqual(@as(?u8, 0), info.eventOffset(70));
    try std.testing.expectEqual(@as(?u8, 0), info.eventOffset(0x80 | 70));
    try std.testing.expectEqual(@as(?u8, null), info.eventOffset(35));
    try std.testing.expectEqual(@as(?u8, null), info.eventCode(58));
    try std.testing.expectEqual(@as(?u8, 151), info.errorCode(1));
    try std.testing.expectEqual(@as(?u8, 1), info.errorOffset(151));
    try std.testing.expectEqual(@as(?u8, null), info.errorOffset(149));

    var generic: [32]u8 = @splat(0);
    generic[0] = 35;
    generic[1] = 201;
    generic[8] = 0x34;
    generic[9] = 0x12;
    try std.testing.expectEqual(@as(?u16, 0x1234), try info.genericEventType(&generic, .little));
    generic[8] = 0x12;
    generic[9] = 0x34;
    try std.testing.expectEqual(@as(?u16, 0x1234), try info.genericEventType(&generic, .big));
    generic[1] = 200;
    try std.testing.expectEqual(@as(?u16, null), try info.genericEventType(&generic, .little));
    generic[1] = 201;
    generic[0] = 2;
    try std.testing.expectEqual(@as(?u16, null), try info.genericEventType(&generic, .little));

    var unknown_error: [32]u8 = @splat(0);
    unknown_error[1] = 250;
    const decoded = try protocol.X11Error.decode(&unknown_error, .little);
    try std.testing.expectEqual(@as(u8, 250), @backingInt(decoded.code));
}

test "extension prefetch caches present and absent results and sendExtension uses negotiated opcode" {
    var pair = try initTestConnection(std.testing.allocator);
    defer pair.peer.close(std.testing.io);

    var client = initTestClient(std.testing.allocator);
    client.connection = pair.connection;
    defer client.close();

    const peer_stream = Io.net.Stream{ .socket = pair.peer };
    var peer_read_buffer: [64]u8 = undefined;
    var peer_reader = peer_stream.reader(std.testing.io, &peer_read_buffer);
    var peer_write_buffer: [64]u8 = undefined;
    var peer_writer = peer_stream.writer(std.testing.io, &peer_write_buffer);

    try client.prefetchExtension(ClientTestExtension);
    try client.prefetchExtension(ClientTestExtension);
    try client.prefetchExtension(ClientTestMissingExtension);
    try client.flush();

    var query_bytes: [28]u8 = undefined;
    try peer_reader.interface.readSliceAll(&query_bytes);
    const expected_queries = [_]u8{
        98,  0,   3,   0, 4, 0, 0, 0, 'T', 'E', 'S', 'T',
        98,  0,   4,   0, 7, 0, 0, 0, 'M', 'I', 'S', 'S',
        'I', 'N', 'G', 0,
    };
    try std.testing.expectEqualSlices(u8, &expected_queries, &query_bytes);

    const first_reply = makeQueryExtensionReply(1, true, 201, 70, 150, .little);
    const second_reply = makeQueryExtensionReply(2, false, 0, 0, 0, .little);
    try peer_writer.interface.writeAll(&first_reply);
    try peer_writer.interface.writeAll(&second_reply);
    try peer_writer.interface.flush();

    const info = (try client.extensionInfo(ClientTestExtension)) orelse return error.ExtensionUnexpectedlyAbsent;
    try std.testing.expectEqual(@as(u8, 201), info.majorOpcode());
    const cached_info = (try client.extensionInfo(ClientTestExtension)) orelse return error.ExtensionUnexpectedlyAbsent;
    try std.testing.expectEqual(info.majorOpcode(), cached_info.majorOpcode());
    try std.testing.expect(client.findExtensionLookup("test") == null);
    try std.testing.expect((try client.extensionInfo(ClientTestMissingExtension)) == null);
    try std.testing.expect((try client.extensionInfo(ClientTestMissingExtension)) == null);

    const cookie = try client.sendExtension(info, ClientTestExtensionRequest{ .value = 0x11223344 });
    try client.flush();

    var extension_request: [8]u8 = undefined;
    try peer_reader.interface.readSliceAll(&extension_request);
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 201, 7, 2, 0, 0x44, 0x33, 0x22, 0x11 },
        &extension_request,
    );

    const extension_reply = makeClientTestPacket(1, 3, 0x5a);
    try peer_writer.interface.writeAll(&extension_reply);
    try peer_writer.interface.flush();

    var response = try client.wait(cookie);
    defer response.deinit();
    try std.testing.expectEqual(@as(u8, 0x5a), response.result.reply);
}

test "extension lookup reserves cache capacity before registering its query" {
    var failing_allocator = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    var client = initTestClient(failing_allocator.allocator());
    defer deinitTestClient(&client);

    try std.testing.expectError(error.OutOfMemory, client.prefetchExtension(ClientTestExtension));
    try std.testing.expectEqual(@as(usize, 0), client.inbox.entries.count());
    try std.testing.expectEqual(@as(usize, 0), client.extension_lookups.items.len);
}

test "sendExtension rejects foreign, mismatched, absent, and unresolved metadata before registration" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);

    const metadata = ExtensionMetadata{
        .major_opcode = 201,
        .first_event = 70,
        .first_error = 150,
    };
    const foreign = makeExtensionInfo(ClientTestExtension, 2, metadata);
    try std.testing.expectError(
        error.ForeignExtensionInfo,
        client.sendExtension(foreign, ClientTestExtensionRequest{ .value = 1 }),
    );

    const wrong_descriptor = makeExtensionInfo(ClientTestOtherExtension, 1, metadata);
    try std.testing.expectError(
        error.ExtensionMismatch,
        client.sendExtension(wrong_descriptor, ClientTestExtensionRequest{ .value = 1 }),
    );

    try client.extension_lookups.ensureUnusedCapacity(client.allocator, 1);
    client.extension_lookups.appendAssumeCapacity(.{
        .name = ClientTestExtension.name,
        .lookup = .{ .pending = makeCookie(xproto.QueryExtension, client.client_id, 1) },
    });
    const info = makeExtensionInfo(ClientTestExtension, client.client_id, metadata);
    try std.testing.expectError(error.ExtensionNotReady, client.sendExtension(info, ClientTestExtensionRequest{ .value = 1 }));

    client.extension_lookups.items[0].lookup = .{ .resolved = .absent };
    try std.testing.expectError(error.ExtensionNotPresent, client.sendExtension(info, ClientTestExtensionRequest{ .value = 1 }));
    try std.testing.expectEqual(@as(usize, 0), client.inbox.entries.count());
}

test "core and extension requests reject invalid and oversized packets before registration" {
    var client = initTestClient(std.testing.allocator);
    defer deinitTestClient(&client);
    client.setup.maximum_request_length = 1;

    try std.testing.expectError(error.InvalidRequestLength, client.send(ClientTestShortRequest{}));
    try std.testing.expectError(error.RequestTooLarge, client.send(ClientTestOversizedRequest{}));
    try std.testing.expectEqual(@as(usize, 0), client.inbox.entries.count());

    const metadata = ExtensionMetadata{
        .major_opcode = 201,
        .first_event = 70,
        .first_error = 150,
    };
    try client.extension_lookups.ensureUnusedCapacity(client.allocator, 1);
    client.extension_lookups.appendAssumeCapacity(.{
        .name = ClientTestExtension.name,
        .lookup = .{ .resolved = .{ .present = metadata } },
    });
    const info = makeExtensionInfo(ClientTestExtension, client.client_id, metadata);
    try std.testing.expectError(error.InvalidRequestLength, client.sendExtension(info, ClientTestShortExtensionRequest{}));
    try std.testing.expectError(error.RequestTooLarge, client.sendExtension(info, ClientTestExtensionRequest{ .value = 1 }));
    try std.testing.expectEqual(@as(usize, 0), client.inbox.entries.count());
}
