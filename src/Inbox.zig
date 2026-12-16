//! Frames and routes packets received from an X11 server.
//!
//! Inbox deliberately knows nothing about request opcodes or typed protocol
//! decoders. It tracks request sequence numbers, owns raw replies/errors until
//! consumed, and queues raw events until transferred to the caller.

const Inbox = @This();

const std = @import("std");

const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Io = std.Io;
const Reader = Io.Reader;

/// The expected response cardinality for an application request.
pub const RequestKind = enum {
    no_reply,
    single,
    multiple,
};

/// Distinguishes an ordinary reply from an X11 error packet.
pub const PacketKind = enum {
    reply,
    x11_error,
};

/// An owned raw reply or error packet.
pub const Packet = struct {
    allocator: Allocator,
    kind: PacketKind,
    sequence: u64,
    bytes: []u8,

    /// Releases the packet bytes.
    pub fn deinit(self: *Packet) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// An owned raw event packet. The sequence is null for KeymapNotify, whose
/// wire representation has no sequence field.
pub const Event = struct {
    allocator: Allocator,
    byte_order: Endian,
    sequence: ?u64,
    bytes: []u8,

    /// Releases the event bytes.
    pub fn deinit(self: *Event) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// The current state of an application request.
///
/// A `.packet` pointer remains valid only until the Inbox is mutated. The
/// caller must decode it before calling `consume`, `receive`, or any
/// other operation that can mutate the Inbox.
pub const RequestState = union(enum) {
    pending,
    packet: *const Packet,
    success,
    missing_reply,
    done,
};

const Entry = struct {
    kind: RequestKind,
    /// Opaque identity supplied by the request owner.
    request_identity: []const u8 = "",
    synchronization: bool = false,
    discarded: bool = false,
    final_reply_received: bool = false,
    terminal_error_received: bool = false,
    responses: std.Deque(Packet) = .empty,

    fn deinit(self: *Entry, allocator: Allocator) void {
        while (self.responses.len != 0) {
            var packet = self.responses.popFront().?;
            packet.deinit();
        }
        self.responses.deinit(allocator);
        self.* = undefined;
    }

    fn hasResponses(self: *const Entry) bool {
        return self.responses.len != 0;
    }
};

allocator: Allocator,
byte_order: Endian,

/// Highest sequence assigned to an application or synchronization request.
requests_sent: u64 = 0,

/// Internal anchor used to reconstruct the full sequence from the 16-bit wire value.
sequence_anchor: u64 = 0,

/// Highest sequence known to have been fully processed by the server.
requests_done: u64 = 0,

entries: std.array_hash_map.Auto(u64, Entry) = .empty,

/// Min-heap of discarded request sequences. The request map remains the
/// authoritative store; this heap only makes tombstone retirement efficient.
discarded_sequences: std.ArrayList(u64) = .empty,

events: std.Deque(Event) = .empty,

synchronization_sequence: ?u64 = null,

/// A synchronization request is inserted before the outstanding sequence
/// window can become ambiguous. Once queued, the sequence window remains
/// bounded until its response advances the read watermark.
const synchronization_threshold: u64 = 0xfffd;
const maximum_unread_sequence_distance: u64 = 0xffff;

/// Creates an empty Inbox. The allocator is borrowed and must outlive it.
pub fn init(allocator: Allocator, byte_order: Endian) Inbox {
    return .{
        .allocator = allocator,
        .byte_order = byte_order,
    };
}

/// Releases all packets, events, map storage, and queue storage still owned by
/// the Inbox. Events already returned by `popEvent` belong to their callers.
pub fn deinit(self: *Inbox) void {
    var iterator = self.entries.iterator();
    while (iterator.next()) |item| {
        item.value_ptr.deinit(self.allocator);
    }
    self.entries.deinit(self.allocator);

    while (self.events.len != 0) {
        var event = self.events.popFront().?;
        event.deinit();
    }
    self.events.deinit(self.allocator);
    self.discarded_sequences.deinit(self.allocator);
    self.* = undefined;
}

/// Returns true when a GetInputFocus synchronization request must be queued
/// before another application request can safely be assigned.
pub fn needsSync(self: *const Inbox) bool {
    if (self.synchronization_sequence != null) return false;
    return self.requests_sent - self.sequence_anchor >= synchronization_threshold;
}

/// Reserves map capacity for upcoming application and synchronization entries.
///
/// Call this before writing any corresponding request bytes. Once the capacity
/// is reserved, registering up to `additional` entries cannot fail with OOM.
pub fn reserveRequestEntries(self: *Inbox, additional: usize) !void {
    if (additional > std.math.maxInt(u64) - self.requests_sent) {
        return error.SequenceExhausted;
    }
    try self.entries.ensureUnusedCapacity(self.allocator, additional);
}

/// Assigns and registers the next application request sequence.
///
/// The caller must first register a synchronization request when
/// `needsSync()` is true. The unread sequence distance is bounded
/// below 65,536 until the synchronization response establishes a new epoch.
pub fn registerRequest(self: *Inbox, kind: RequestKind) !u64 {
    return self.registerRequestWithIdentity(kind, "");
}

/// Registers an application request with an opaque identity retained for its
/// lifetime. The Inbox stores the identity but does not interpret it.
pub fn registerRequestWithIdentity(
    self: *Inbox,
    kind: RequestKind,
    request_identity: []const u8,
) !u64 {
    const distance = self.requests_sent - self.sequence_anchor;
    if (distance >= maximum_unread_sequence_distance) {
        if (self.synchronization_sequence != null) return error.SynchronizationPending;
        return error.SynchronizationRequired;
    }
    if (self.needsSync()) return error.SynchronizationRequired;

    const sequence = try self.nextSequence();
    try self.entries.putNoClobber(self.allocator, sequence, .{
        .kind = kind,
        .request_identity = request_identity,
    });
    self.requests_sent = sequence;
    return sequence;
}

/// Assigns an internal GetInputFocus synchronization request.
///
/// The Client uses this both for sequence-window maintenance and to establish
/// completion of requests that do not have replies. Only one barrier may be
/// outstanding. The reply or X11 error is consumed internally by `receive`.
pub fn registerSync(self: *Inbox) !u64 {
    if (self.synchronization_sequence != null) return error.SynchronizationPending;
    if (self.requests_sent - self.sequence_anchor >= maximum_unread_sequence_distance) {
        return error.SequenceWindowFull;
    }

    const sequence = try self.nextSequence();
    try self.entries.putNoClobber(self.allocator, sequence, .{
        .kind = .no_reply,
        .synchronization = true,
    });
    self.requests_sent = sequence;
    self.synchronization_sequence = sequence;
    return sequence;
}

fn nextSequence(self: *const Inbox) !u64 {
    if (self.requests_sent == std.math.maxInt(u64)) return error.SequenceExhausted;
    return self.requests_sent + 1;
}

/// Reads exactly one complete X11 packet and routes it to the appropriate
/// request entry or event queue. Any error is fatal to the current connection:
/// the header may already have been consumed when validation or I/O fails.
pub fn receive(self: *Inbox, reader: *Reader) !void {
    var header: [32]u8 = undefined;
    try reader.readSliceAll(&header);

    const response_type = header[0] & 0x7f;
    const is_error = header[0] == 0;
    const is_reply = header[0] == 1;
    const is_event = !is_error and !is_reply;
    const is_keymap = is_event and response_type == 11;
    const has_sequence = !is_keymap;

    const extra_len = try extraLength(
        &header,
        is_reply or (is_event and response_type == 35),
        self.byte_order,
    );

    const sequence: ?u64 = if (has_sequence)
        try self.reconstructSeq(readU16(&header, 2, self.byte_order))
    else
        null;

    if (is_event) {
        var event = try self.readEvent(reader, &header, sequence, extra_len);
        errdefer event.deinit();
        try self.events.pushBack(self.allocator, event);
        return;
    }

    const full_sequence = sequence.?;
    const entry = self.entries.getPtr(full_sequence) orelse return error.UnknownRequestSequence;

    if (entry.synchronization) {
        try reader.discardAll(extra_len);
        self.advanceDone(full_sequence);
        self.removeEntry(full_sequence);
        return;
    }

    if (entry.discarded) {
        if (entry.kind == .no_reply and is_reply) return error.UnexpectedReply;
        try reader.discardAll(extra_len);
        if (is_error or entry.kind == .single) {
            self.advanceDone(full_sequence);
        }
        return;
    }

    if (entry.final_reply_received) return error.PacketAfterFinalReply;
    if (entry.terminal_error_received) return error.PacketAfterTerminalError;
    if (full_sequence <= self.requests_done) return error.PacketAfterCompletion;
    if (entry.kind == .no_reply and is_reply) return error.UnexpectedReply;
    if (entry.kind == .single and entry.hasResponses()) return error.DuplicateReply;

    var packet = try self.readPacket(reader, &header, if (is_error) .x11_error else .reply, full_sequence, extra_len);
    errdefer packet.deinit();
    try entry.responses.pushBack(self.allocator, packet);

    if (is_error) entry.terminal_error_received = true;
    if (is_error or entry.kind == .single) {
        self.advanceDone(full_sequence);
    }
}

fn reconstructSeq(self: *Inbox, wire_sequence: u16) !u64 {
    const base = self.sequence_anchor & ~@as(u64, 0xffff);
    var sequence = base | wire_sequence;

    if (sequence < self.sequence_anchor) {
        if (sequence > std.math.maxInt(u64) - 0x1_0000) return error.SequenceExhausted;
        sequence += 0x1_0000;
    }

    if (sequence > self.requests_sent) return error.InvalidSequence;

    if (sequence > self.sequence_anchor) {
        self.advanceDone(sequence - 1);
        self.sequence_anchor = sequence;
    }

    return sequence;
}

fn readEvent(
    self: *Inbox,
    reader: *Reader,
    header: *const [32]u8,
    sequence: ?u64,
    extra_len: usize,
) !Event {
    const total_len = try totalLength(extra_len);
    const bytes = try self.allocator.alloc(u8, total_len);
    errdefer self.allocator.free(bytes);

    @memcpy(bytes[0..32], header);
    try reader.readSliceAll(bytes[32..]);

    return .{
        .allocator = self.allocator,
        .byte_order = self.byte_order,
        .sequence = sequence,
        .bytes = bytes,
    };
}

fn readPacket(
    self: *Inbox,
    reader: *Reader,
    header: *const [32]u8,
    kind: PacketKind,
    sequence: u64,
    extra_len: usize,
) !Packet {
    const total_len = try totalLength(extra_len);
    const bytes = try self.allocator.alloc(u8, total_len);
    errdefer self.allocator.free(bytes);

    @memcpy(bytes[0..32], header);
    try reader.readSliceAll(bytes[32..]);

    return .{
        .allocator = self.allocator,
        .kind = kind,
        .sequence = sequence,
        .bytes = bytes,
    };
}

fn extraLength(
    header: *const [32]u8,
    has_length: bool,
    byte_order: Endian,
) !usize {
    if (!has_length) return 0;

    const words = readU32(header, 4, byte_order);
    const extra_u64 = @as(u64, words) * 4;
    const extra_len = std.math.cast(usize, extra_u64) orelse return error.PacketTooLarge;
    if (extra_len > std.math.maxInt(usize) - 32) return error.PacketTooLarge;
    return extra_len;
}

fn totalLength(extra_len: usize) !usize {
    if (extra_len > std.math.maxInt(usize) - 32) return error.PacketTooLarge;
    return 32 + extra_len;
}

fn readU16(bytes: *const [32]u8, offset: usize, byte_order: Endian) u16 {
    return switch (byte_order) {
        .little => @as(u16, bytes[offset]) | (@as(u16, bytes[offset + 1]) << 8),
        .big => (@as(u16, bytes[offset]) << 8) | @as(u16, bytes[offset + 1]),
    };
}

fn readU32(bytes: *const [32]u8, offset: usize, byte_order: Endian) u32 {
    return switch (byte_order) {
        .little => @as(u32, bytes[offset]) |
            (@as(u32, bytes[offset + 1]) << 8) |
            (@as(u32, bytes[offset + 2]) << 16) |
            (@as(u32, bytes[offset + 3]) << 24),
        .big => (@as(u32, bytes[offset]) << 24) |
            (@as(u32, bytes[offset + 1]) << 16) |
            (@as(u32, bytes[offset + 2]) << 8) |
            @as(u32, bytes[offset + 3]),
    };
}

/// Returns the current state of an application request.
pub fn status(self: *const Inbox, sequence: u64) !RequestState {
    const entry = self.entries.getPtr(sequence) orelse return error.InvalidSequence;
    if (entry.discarded or entry.synchronization) return error.InvalidSequence;
    if (entry.responses.frontPtr()) |packet| return .{ .packet = packet };

    return switch (entry.kind) {
        .no_reply => if (sequence <= self.requests_done) .success else .pending,
        .single => if (sequence <= self.requests_done) .missing_reply else .pending,
        .multiple => if (sequence <= self.requests_done) .done else .pending,
    };
}

/// Checks whether a live application request has the supplied opaque identity.
pub fn matchesRequestIdentity(
    self: *const Inbox,
    sequence: u64,
    request_identity: []const u8,
) bool {
    const entry = self.entries.get(sequence) orelse return false;
    return !entry.discarded and
        !entry.synchronization and
        std.mem.eql(u8, entry.request_identity, request_identity);
}

/// Frees and consumes the first unread response packet.
///
/// Single-response requests are retired after their only packet is consumed.
/// Multiple-response requests remain registered until `finish` observes their
/// completed state. An X11 error is terminal for every request kind.
pub fn consume(self: *Inbox, sequence: u64) !void {
    const entry = self.entries.getPtr(sequence) orelse return error.InvalidSequence;
    if (entry.discarded or entry.synchronization or !entry.hasResponses()) {
        return error.NoResponseAvailable;
    }

    var packet = entry.responses.popFront().?;
    const packet_kind = packet.kind;
    packet.deinit();

    const has_more = entry.hasResponses();
    const should_remove = !has_more and (packet_kind == .x11_error or entry.kind == .single);

    if (should_remove) {
        self.removeEntry(sequence);
    }
}

/// Marks a decoded multiple-response packet as the final reply.
///
/// Call this after decoding and before consuming that packet. The final packet
/// is still returned as `.packet`; the next `status` returns `.done`.
pub fn markFinal(self: *Inbox, sequence: u64) !void {
    const entry = self.entries.getPtr(sequence) orelse return error.InvalidSequence;
    if (entry.discarded or entry.synchronization or entry.kind != .multiple) {
        return error.InvalidRequestKind;
    }
    if (!entry.hasResponses()) return error.NoResponseAvailable;
    if (entry.responses.frontPtr().?.kind != .reply) {
        return error.InvalidPacket;
    }

    if (entry.responses.len > 1) {
        return error.RepliesAfterFinalReply;
    }

    entry.final_reply_received = true;
    self.advanceDone(sequence);
}

/// Retires a completed multiple-response request after its `.done` state has
/// been observed and all queued packets have been consumed.
pub fn finish(self: *Inbox, sequence: u64) !void {
    const entry = self.entries.getPtr(sequence) orelse return error.InvalidSequence;
    if (entry.discarded or entry.synchronization or entry.kind != .multiple) {
        return error.InvalidRequestKind;
    }
    if (entry.hasResponses()) return error.ResponsesPending;
    if (sequence > self.requests_done) return error.RequestPending;
    self.removeEntry(sequence);
}

/// Consumes a terminal no-reply success or a single request's missing-reply
/// result. Packet results must instead be consumed with `consume`.
pub fn finishResult(self: *Inbox, sequence: u64) !void {
    const entry = self.entries.getPtr(sequence) orelse return error.InvalidSequence;
    if (entry.discarded or entry.synchronization or entry.hasResponses()) {
        return error.InvalidState;
    }
    if (sequence > self.requests_done) return error.RequestPending;
    if (entry.kind == .multiple) return error.InvalidRequestKind;
    self.removeEntry(sequence);
}

/// Discards buffered packets and suppresses future packets for a request.
/// This does not cancel or remove the request from the X server.
pub fn discard(self: *Inbox, sequence: u64) !void {
    const entry = self.entries.getPtr(sequence) orelse return error.InvalidSequence;
    if (entry.discarded or entry.synchronization) return error.InvalidSequence;

    if (sequence <= self.requests_done) {
        self.removeEntry(sequence);
        return;
    }

    try self.discarded_sequences.ensureUnusedCapacity(self.allocator, 1);

    while (entry.responses.len != 0) {
        var packet = entry.responses.popFront().?;
        packet.deinit();
    }
    entry.responses.deinit(self.allocator);
    entry.responses = .empty;
    entry.discarded = true;

    self.pushDiscarded(sequence);
}

/// Transfers the oldest queued event to the caller. The caller owns the
/// returned event and must call `deinit`.
pub fn popEvent(self: *Inbox) ?Event {
    return self.events.popFront();
}

fn advanceDone(self: *Inbox, sequence: u64) void {
    if (sequence > self.requests_done) self.requests_done = sequence;
    self.retireDiscarded();
}

fn retireDiscarded(self: *Inbox) void {
    while (self.discarded_sequences.items.len != 0) {
        if (self.discarded_sequences.items[0] > self.requests_done) break;
        const sequence = self.popDiscarded();
        self.removeEntry(sequence);
    }
}

fn pushDiscarded(self: *Inbox, sequence: u64) void {
    self.discarded_sequences.appendAssumeCapacity(sequence);

    var index = self.discarded_sequences.items.len - 1;
    while (index != 0) {
        const parent = (index - 1) / 2;
        if (self.discarded_sequences.items[parent] <= self.discarded_sequences.items[index]) break;
        std.mem.swap(u64, &self.discarded_sequences.items[parent], &self.discarded_sequences.items[index]);
        index = parent;
    }
}

fn popDiscarded(self: *Inbox) u64 {
    const minimum = self.discarded_sequences.items[0];
    const last_index = self.discarded_sequences.items.len - 1;
    const last = self.discarded_sequences.items[last_index];
    self.discarded_sequences.items.len = last_index;

    if (last_index == 0) return minimum;

    self.discarded_sequences.items[0] = last;
    var index: usize = 0;
    while (true) {
        const left = index * 2 + 1;
        if (left >= self.discarded_sequences.items.len) break;
        const right = left + 1;
        var smallest = left;
        if (right < self.discarded_sequences.items.len and
            self.discarded_sequences.items[right] < self.discarded_sequences.items[left])
        {
            smallest = right;
        }
        if (self.discarded_sequences.items[index] <= self.discarded_sequences.items[smallest]) break;
        std.mem.swap(u64, &self.discarded_sequences.items[index], &self.discarded_sequences.items[smallest]);
        index = smallest;
    }

    return minimum;
}

fn removeEntry(self: *Inbox, sequence: u64) void {
    if (self.entries.fetchSwapRemove(sequence)) |removed| {
        var entry = removed.value;
        entry.deinit(self.allocator);
    }
    if (self.synchronization_sequence == sequence) {
        self.synchronization_sequence = null;
    }
}

// -----------------------------------------------------------------------------
// Tests
// -----------------------------------------------------------------------------

fn makeReply(sequence: u16, byte_order: Endian) [32]u8 {
    var bytes: [32]u8 = @splat(0);
    bytes[0] = 1;
    writeU16(bytes[0..], 2, sequence, byte_order);
    return bytes;
}

fn makeError(sequence: u16, byte_order: Endian) [32]u8 {
    var bytes: [32]u8 = @splat(0);
    bytes[0] = 0;
    writeU16(bytes[0..], 2, sequence, byte_order);
    return bytes;
}

fn makeEvent(event_type: u8, sequence: u16, byte_order: Endian) [32]u8 {
    var bytes: [32]u8 = @splat(0);
    bytes[0] = event_type;
    writeU16(bytes[0..], 2, sequence, byte_order);
    return bytes;
}

fn writeU16(bytes: []u8, offset: usize, value: u16, byte_order: Endian) void {
    switch (byte_order) {
        .little => {
            bytes[offset] = @truncate(value);
            bytes[offset + 1] = @truncate(value >> 8);
        },
        .big => {
            bytes[offset] = @truncate(value >> 8);
            bytes[offset + 1] = @truncate(value);
        },
    }
}

fn enqueueEventWithAllocator(allocator: Allocator) !void {
    var inbox = Inbox.init(allocator, .little);
    defer inbox.deinit();

    const bytes = makeEvent(2, 0, .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);
}

fn enqueueReplyWithAllocator(allocator: Allocator) !void {
    var inbox = Inbox.init(allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    const bytes = makeReply(@truncate(sequence), .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);
}

test "event queue insertion cleans up on allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        enqueueEventWithAllocator,
        .{},
    );
}

test "response queue insertion cleans up on allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        enqueueReplyWithAllocator,
        .{},
    );
}

test "event queue growth failure preserves queued events and cleans up incoming event" {
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .resize_fail_index = 0,
    });
    // Force growth to fall back from remap to a fresh allocation.
    const allocator = failing_allocator.allocator();

    var inbox = Inbox.init(allocator, .little);
    defer inbox.deinit();

    try inbox.events.ensureTotalCapacityPrecise(allocator, 4);

    for (2..6) |event_type| {
        const bytes = makeEvent(@intCast(event_type), 0, .little);
        var reader = Reader.fixed(&bytes);
        try inbox.receive(&reader);
    }

    // Allow the incoming packet allocation; fail the Deque buffer allocation.
    failing_allocator.fail_index = failing_allocator.alloc_index + 1;

    const incoming_bytes = makeEvent(6, 0, .little);
    var incoming_reader = Reader.fixed(&incoming_bytes);
    try std.testing.expectError(error.OutOfMemory, inbox.receive(&incoming_reader));

    try std.testing.expectEqual(@as(usize, 4), inbox.events.len);
    for (0..4) |index| {
        const event = inbox.events.at(index);
        try std.testing.expectEqual(@as(u8, @intCast(index + 2)), event.bytes[0] & 0x7f);
    }
}

test "response queue growth failure preserves queued replies and cleans up incoming reply" {
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .resize_fail_index = 0,
    });
    // Force growth to fall back from remap to a fresh allocation.
    const allocator = failing_allocator.allocator();

    var inbox = Inbox.init(allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.multiple);
    try inbox.entries.getPtr(sequence).?.responses.ensureTotalCapacityPrecise(allocator, 4);

    for (1..5) |reply_number| {
        var bytes = makeReply(@truncate(sequence), .little);
        bytes[1] = @intCast(reply_number);
        var reader = Reader.fixed(&bytes);
        try inbox.receive(&reader);
    }

    // Allow the incoming packet allocation; fail the Deque buffer allocation.
    failing_allocator.fail_index = failing_allocator.alloc_index + 1;

    const incoming_bytes = makeReply(@truncate(sequence), .little);
    var incoming_reader = Reader.fixed(&incoming_bytes);
    try std.testing.expectError(error.OutOfMemory, inbox.receive(&incoming_reader));

    const entry = inbox.entries.getPtr(sequence).?;
    try std.testing.expectEqual(@as(usize, 4), entry.responses.len);
    for (1..5) |reply_number| {
        const packet = entry.responses.at(reply_number - 1);
        try std.testing.expectEqual(@as(u8, @intCast(reply_number)), packet.bytes[1]);
    }
}

test "reserveRequestEntries preflights sequence exhaustion" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    inbox.requests_sent = std.math.maxInt(u64) - 1;
    try std.testing.expectError(
        error.SequenceExhausted,
        inbox.reserveRequestEntries(2),
    );
    try std.testing.expectEqual(std.math.maxInt(u64) - 1, inbox.requests_sent);
    try std.testing.expectEqual(@as(usize, 0), inbox.entries.count());
}

test "transferred events survive Inbox deinitialization" {
    var inbox = Inbox.init(std.testing.allocator, .little);

    const bytes = makeEvent(2, 0, .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    var event = inbox.popEvent().?;
    inbox.deinit();

    defer event.deinit();
    try std.testing.expectEqual(@as(usize, 32), event.bytes.len);
    try std.testing.expectEqual(@as(u8, 2), event.bytes[0] & 0x7f);
}

test "Inbox deinitialization releases queued event and reply payloads" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.multiple);
    const event_bytes = makeEvent(2, 0, .little);
    var event_reader = Reader.fixed(&event_bytes);
    try inbox.receive(&event_reader);

    const first_reply = makeReply(@truncate(sequence), .little);
    var first_reader = Reader.fixed(&first_reply);
    try inbox.receive(&first_reader);
    const second_reply = makeReply(@truncate(sequence), .little);
    var second_reader = Reader.fixed(&second_reply);
    try inbox.receive(&second_reader);
    try std.testing.expectEqual(@as(usize, 1), inbox.events.len);
    try std.testing.expectEqual(@as(usize, 2), inbox.entries.getPtr(sequence).?.responses.len);
}

test "single reply is retained until consumed" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    const bytes = makeReply(@truncate(sequence), .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    const state = try inbox.status(sequence);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
    try std.testing.expectEqual(PacketKind.reply, state.packet.kind);
    try std.testing.expectEqual(sequence, state.packet.sequence);

    try inbox.consume(sequence);
    try std.testing.expectError(error.InvalidSequence, inbox.status(sequence));
}

test "single request completion without a reply is reported" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const first = try inbox.registerRequest(.single);
    _ = try inbox.registerRequest(.no_reply);
    const event_bytes = makeEvent(2, 2, .little);
    var reader = Reader.fixed(&event_bytes);
    try inbox.receive(&reader);

    try std.testing.expectEqual(@as(u64, first), inbox.requests_done);
    const state = try inbox.status(first);
    try std.testing.expect(std.meta.activeTag(state) == .missing_reply);
    try inbox.finishResult(first);
}

test "no-reply request completes only before the observed event sequence" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const first = try inbox.registerRequest(.no_reply);
    _ = try inbox.registerRequest(.no_reply);

    const event_bytes = makeEvent(2, 2, .little);
    var reader = Reader.fixed(&event_bytes);
    try inbox.receive(&reader);

    try std.testing.expectEqual(@as(u64, 1), inbox.requests_done);
    const first_state = try inbox.status(first);
    try std.testing.expect(std.meta.activeTag(first_state) == .success);
    try inbox.finishResult(first);

    const second_state = try inbox.status(2);
    try std.testing.expect(std.meta.activeTag(second_state) == .pending);
}

test "multiple replies preserve FIFO order and finish after completion" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.multiple);
    const first_bytes = makeReply(@truncate(sequence), .little);
    const second_bytes = makeReply(@truncate(sequence), .little);

    var first_reader = Reader.fixed(&first_bytes);
    try inbox.receive(&first_reader);
    var second_reader = Reader.fixed(&second_bytes);
    try inbox.receive(&second_reader);

    var state = try inbox.status(sequence);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
    try inbox.consume(sequence);

    state = try inbox.status(sequence);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
    try inbox.markFinal(sequence);
    try inbox.consume(sequence);

    state = try inbox.status(sequence);
    try std.testing.expect(std.meta.activeTag(state) == .done);
    try inbox.finish(sequence);
}

test "multiple reply queue preserves FIFO order through wraparound and growth" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.multiple);
    try inbox.entries.getPtr(sequence).?.responses.ensureTotalCapacityPrecise(
        inbox.allocator,
        4,
    );

    for (1..5) |reply_number| {
        var bytes = makeReply(@truncate(sequence), .little);
        bytes[1] = @intCast(reply_number);
        var reader = Reader.fixed(&bytes);
        try inbox.receive(&reader);
    }

    for (1..3) |reply_number| {
        const state = try inbox.status(sequence);
        try std.testing.expect(std.meta.activeTag(state) == .packet);
        try std.testing.expectEqual(@as(u8, @intCast(reply_number)), state.packet.bytes[1]);
        try inbox.consume(sequence);
    }

    for (5..8) |reply_number| {
        var bytes = makeReply(@truncate(sequence), .little);
        bytes[1] = @intCast(reply_number);
        var reader = Reader.fixed(&bytes);
        try inbox.receive(&reader);
    }

    for (3..8) |reply_number| {
        const state = try inbox.status(sequence);
        try std.testing.expect(std.meta.activeTag(state) == .packet);
        try std.testing.expectEqual(@as(u8, @intCast(reply_number)), state.packet.bytes[1]);
        if (reply_number == 7) try inbox.markFinal(sequence);
        try inbox.consume(sequence);
    }

    const state = try inbox.status(sequence);
    try std.testing.expect(std.meta.activeTag(state) == .done);
    try inbox.finish(sequence);
}

test "X11 errors are terminal for single requests" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    const bytes = makeError(@truncate(sequence), .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    const state = try inbox.status(sequence);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
    try std.testing.expectEqual(PacketKind.x11_error, state.packet.kind);
    try inbox.consume(sequence);
    try std.testing.expectError(error.InvalidSequence, inbox.status(sequence));
}

test "discard suppresses late replies and retires on later sequence progress" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.multiple);
    const first_queued_reply = makeReply(@truncate(sequence), .little);
    var first_queued_reader = Reader.fixed(&first_queued_reply);
    try inbox.receive(&first_queued_reader);
    const second_queued_reply = makeReply(@truncate(sequence), .little);
    var second_queued_reader = Reader.fixed(&second_queued_reply);
    try inbox.receive(&second_queued_reader);
    try inbox.discard(sequence);
    _ = try inbox.registerRequest(.no_reply);

    const reply_bytes = makeReply(@truncate(sequence), .little);
    var reply_reader = Reader.fixed(&reply_bytes);
    try inbox.receive(&reply_reader);
    try std.testing.expect(inbox.entries.contains(sequence));

    const event_bytes = makeEvent(2, 2, .little);
    var event_reader = Reader.fixed(&event_bytes);
    try inbox.receive(&event_reader);
    try std.testing.expect(!inbox.entries.contains(sequence));
}

test "events are FIFO and KeymapNotify has no sequence" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    _ = try inbox.registerRequest(.no_reply);
    const first_bytes = makeEvent(2, 0, .little);
    const keymap_bytes = makeEvent(11, 0, .little);

    var first_reader = Reader.fixed(&first_bytes);
    try inbox.receive(&first_reader);
    var keymap_reader = Reader.fixed(&keymap_bytes);
    try inbox.receive(&keymap_reader);

    var first = inbox.popEvent().?;
    defer first.deinit();
    try std.testing.expectEqual(@as(?u64, 0), first.sequence);

    var keymap = inbox.popEvent().?;
    defer keymap.deinit();
    try std.testing.expectEqual(@as(?u64, null), keymap.sequence);
    try std.testing.expectEqual(@as(u8, 11), keymap.bytes[0] & 0x7f);
    try std.testing.expect(inbox.popEvent() == null);
}

test "event queue preserves FIFO order through wraparound and growth" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    try inbox.events.ensureTotalCapacityPrecise(inbox.allocator, 4);

    for (2..6) |event_type| {
        const bytes = makeEvent(@intCast(event_type), 0, .little);
        var reader = Reader.fixed(&bytes);
        try inbox.receive(&reader);
    }

    for (2..4) |event_type| {
        var event = inbox.popEvent().?;
        try std.testing.expectEqual(@as(u8, @intCast(event_type)), event.bytes[0] & 0x7f);
        event.deinit();
    }

    for (6..9) |event_type| {
        const bytes = makeEvent(@intCast(event_type), 0, .little);
        var reader = Reader.fixed(&bytes);
        try inbox.receive(&reader);
    }

    for (4..9) |event_type| {
        var event = inbox.popEvent().?;
        try std.testing.expectEqual(@as(u8, @intCast(event_type)), event.bytes[0] & 0x7f);
        event.deinit();
    }

    try std.testing.expect(inbox.popEvent() == null);
}

test "GenericEvent reads its variable payload" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    _ = try inbox.registerRequest(.no_reply);

    var bytes: [36]u8 = @splat(0);
    bytes[0] = 35;
    writeU16(bytes[0..], 2, 1, .little);
    bytes[4] = 1; // One four-byte unit after the fixed 32-byte header.
    bytes[32] = 0xaa;
    bytes[33] = 0xbb;
    bytes[34] = 0xcc;
    bytes[35] = 0xdd;

    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    var event = inbox.popEvent().?;
    defer event.deinit();
    try std.testing.expectEqual(@as(usize, 36), event.bytes.len);
    try std.testing.expectEqual(Endian.little, event.byte_order);
    try std.testing.expectEqual(@as(u8, 0xdd), event.bytes[35]);
}

test "sequence reconstruction crosses the 16-bit boundary" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    inbox.requests_sent = 0xffff;
    inbox.sequence_anchor = 0xffff;
    inbox.requests_done = 0xffff;

    const sequence = try inbox.registerRequest(.single);
    try std.testing.expectEqual(@as(u64, 0x1_0000), sequence);

    const bytes = makeReply(0, .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    const state = try inbox.status(sequence);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
    try std.testing.expectEqual(sequence, state.packet.sequence);
}

test "an explicit synchronization completes earlier no-reply requests" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const request = try inbox.registerRequest(.no_reply);
    const synchronization = try inbox.registerSync();
    try std.testing.expectEqual(@as(u64, 2), synchronization);

    const following = try inbox.registerRequest(.single);
    try std.testing.expectEqual(@as(u64, 3), following);

    const bytes = makeReply(@truncate(synchronization), .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    try std.testing.expectEqual(synchronization, inbox.requests_done);
    const state = try inbox.status(request);
    try std.testing.expect(std.meta.activeTag(state) == .success);
    try inbox.finishResult(request);
}

test "synchronization is requested before a sequence wrap can become ambiguous" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    inbox.requests_sent = synchronization_threshold;
    inbox.sequence_anchor = 0;
    try std.testing.expect(inbox.needsSync());
    try std.testing.expectError(
        error.SynchronizationRequired,
        inbox.registerRequest(.single),
    );

    const synchronization = try inbox.registerSync();
    try std.testing.expectEqual(synchronization_threshold + 1, synchronization);
    try std.testing.expect(!inbox.needsSync());

    const application = try inbox.registerRequest(.single);
    try std.testing.expectEqual(synchronization_threshold + 2, application);
    try std.testing.expectError(
        error.SynchronizationPending,
        inbox.registerRequest(.single),
    );

    const sync_bytes = makeReply(@truncate(synchronization), .little);
    var reader = Reader.fixed(&sync_bytes);
    try inbox.receive(&reader);

    try std.testing.expectEqual(synchronization, inbox.requests_done);
    try std.testing.expect(inbox.synchronization_sequence == null);
    const next_application = try inbox.registerRequest(.no_reply);
    try std.testing.expectEqual(synchronization_threshold + 3, next_application);
}

test "synchronization reconstructs its reply across the 16-bit boundary" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const anchor: u64 = 0xffff;
    inbox.sequence_anchor = anchor;
    inbox.requests_sent = anchor + synchronization_threshold;
    try std.testing.expect(inbox.needsSync());

    const synchronization = try inbox.registerSync();
    try std.testing.expectEqual(anchor + synchronization_threshold + 1, synchronization);
    const following = try inbox.registerRequest(.single);
    try std.testing.expectEqual(synchronization + 1, following);

    const sync_bytes = makeReply(@truncate(synchronization), .little);
    var reader = Reader.fixed(&sync_bytes);
    try inbox.receive(&reader);

    try std.testing.expectEqual(synchronization, inbox.sequence_anchor);
    try std.testing.expectEqual(synchronization, inbox.requests_done);
    try std.testing.expect(inbox.synchronization_sequence == null);

    const following_state = try inbox.status(following);
    try std.testing.expect(std.meta.activeTag(following_state) == .pending);

    const next = try inbox.registerRequest(.no_reply);
    try std.testing.expectEqual(following + 1, next);
}

test "synchronization X11 errors clear the barrier and advance completion" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const earlier = try inbox.registerRequest(.no_reply);
    const synchronization = try inbox.registerSync();
    const following = try inbox.registerRequest(.single);

    const bytes = makeError(@truncate(synchronization), .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    try std.testing.expectEqual(synchronization, inbox.requests_done);
    try std.testing.expect(inbox.synchronization_sequence == null);

    const earlier_state = try inbox.status(earlier);
    try std.testing.expect(std.meta.activeTag(earlier_state) == .success);
    try inbox.finishResult(earlier);

    const following_state = try inbox.status(following);
    try std.testing.expect(std.meta.activeTag(following_state) == .pending);

    const next = try inbox.registerRequest(.no_reply);
    try std.testing.expectEqual(synchronization + 2, next);
}

test "only one synchronization barrier may be outstanding" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const first = try inbox.registerSync();
    try std.testing.expectError(error.SynchronizationPending, inbox.registerSync());

    const application = try inbox.registerRequest(.single);
    try std.testing.expectEqual(first + 1, application);

    const reply = makeReply(@truncate(first), .little);
    var reader = Reader.fixed(&reply);
    try inbox.receive(&reader);
    try std.testing.expect(inbox.synchronization_sequence == null);

    const second = try inbox.registerSync();
    try std.testing.expectEqual(application + 1, second);
}

test "synchronization completes a multiple request after its replies" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const request = try inbox.registerRequest(.multiple);
    const synchronization = try inbox.registerSync();

    const first = makeReply(@truncate(request), .little);
    var first_reader = Reader.fixed(&first);
    try inbox.receive(&first_reader);

    const second = makeReply(@truncate(request), .little);
    var second_reader = Reader.fixed(&second);
    try inbox.receive(&second_reader);

    const barrier = makeReply(@truncate(synchronization), .little);
    var barrier_reader = Reader.fixed(&barrier);
    try inbox.receive(&barrier_reader);

    var state = try inbox.status(request);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
    try inbox.consume(request);

    state = try inbox.status(request);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
    try inbox.consume(request);

    state = try inbox.status(request);
    try std.testing.expect(std.meta.activeTag(state) == .done);
    try inbox.finish(request);
}

test "multiple request rejects packets after a terminal X11 error" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.multiple);
    const error_bytes = makeError(@truncate(sequence), .little);
    var error_reader = Reader.fixed(&error_bytes);
    try inbox.receive(&error_reader);

    const trailing_reply = makeReply(@truncate(sequence), .little);
    var reply_reader = Reader.fixed(&trailing_reply);
    try std.testing.expectError(
        error.PacketAfterTerminalError,
        inbox.receive(&reply_reader),
    );
}

test "multiple request rejects packets after an observed final reply" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.multiple);
    const final_reply = makeReply(@truncate(sequence), .little);
    var final_reader = Reader.fixed(&final_reply);
    try inbox.receive(&final_reader);

    try inbox.markFinal(sequence);
    try inbox.consume(sequence);

    const trailing_reply = makeReply(@truncate(sequence), .little);
    var trailing_reader = Reader.fixed(&trailing_reply);
    try std.testing.expectError(
        error.PacketAfterFinalReply,
        inbox.receive(&trailing_reader),
    );
}

test "reply length and payload are retained exactly" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    var bytes: [36]u8 = @splat(0);
    bytes[0] = 1;
    writeU16(bytes[0..], 2, @truncate(sequence), .little);
    bytes[4] = 1;
    bytes[32] = 0xde;
    bytes[33] = 0xad;
    bytes[34] = 0xbe;
    bytes[35] = 0xef;

    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    const state = try inbox.status(sequence);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
    try std.testing.expectEqual(@as(usize, 36), state.packet.bytes.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, state.packet.bytes[32..]);
}

test "X11 error packets are fixed-size even when header byte four is nonzero" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    var bytes = makeError(@truncate(sequence), .little);
    bytes[4] = 0xff;
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    const state = try inbox.status(sequence);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
    try std.testing.expectEqual(@as(usize, 32), state.packet.bytes.len);
}

test "big-endian reply sequences are decoded correctly" {
    var inbox = Inbox.init(std.testing.allocator, .big);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    const bytes = makeReply(@truncate(sequence), .big);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    const state = try inbox.status(sequence);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
    try std.testing.expectEqual(sequence, state.packet.sequence);
}

test "discard heap retires tombstones in sequence order" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const first = try inbox.registerRequest(.multiple);
    const second = try inbox.registerRequest(.multiple);
    const third = try inbox.registerRequest(.multiple);
    _ = try inbox.registerRequest(.no_reply);

    try inbox.discard(second);
    try inbox.discard(first);
    try inbox.discard(third);

    const event_bytes = makeEvent(2, 4, .little);
    var reader = Reader.fixed(&event_bytes);
    try inbox.receive(&reader);

    try std.testing.expect(!inbox.entries.contains(first));
    try std.testing.expect(!inbox.entries.contains(second));
    try std.testing.expect(!inbox.entries.contains(third));
}

test "synchronization cannot push an already full sequence window past one epoch" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    inbox.requests_sent = maximum_unread_sequence_distance;
    inbox.sequence_anchor = 0;

    try std.testing.expectError(
        error.SequenceWindowFull,
        inbox.registerSync(),
    );
}

test "sequence exhaustion never wraps the 64-bit request counter" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    inbox.requests_sent = std.math.maxInt(u64);
    inbox.sequence_anchor = inbox.requests_sent;
    inbox.requests_done = inbox.requests_sent;

    try std.testing.expectError(
        error.SequenceExhausted,
        inbox.registerRequest(.single),
    );
}

test "truncated packet is rejected" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    _ = try inbox.registerRequest(.single);
    const bytes = [_]u8{ 1, 0, 1, 0 };
    var reader = Reader.fixed(&bytes);
    try std.testing.expectError(error.EndOfStream, inbox.receive(&reader));
}
