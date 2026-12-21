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

/// Default maximum size of one complete server packet, including its 32-byte header.
pub const default_max_packet_size: usize = 64 * 1024 * 1024;

const input_buffer_size = 4096;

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

const HeaderKind = enum {
    reply,
    x11_error,
    event,
};

const Header = struct {
    bytes: [32]u8,
    kind: HeaderKind,
    sequence: ?u64,
    extra_len: usize,
};

const InProgressPacket = struct {
    header_bytes: [32]u8 = undefined,
    header_len: usize = 0,
    header: ?Header = null,
    packet_bytes: ?[]u8 = null,
    packet_filled: usize = 0,
    payload_discarded: usize = 0,
    discarded: bool = false,
};

const Entry = struct {
    kind: RequestKind,
    /// Opaque identity supplied by the request owner.
    request_identity: []const u8 = "",
    discarded: bool = false,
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
max_packet_size: usize,

/// Highest request sequence assigned by this Inbox.
last_sequence_sent: u64 = 0,

/// Full sequence carried by the most recently read packet with a sequence.
/// KeymapNotify has no sequence and leaves this watermark unchanged.
last_sequence_read: u64 = 0,

/// Latest sequence that can serve as a response/progress reference for
/// reconstructing future 16-bit sequence values. Reply-producing requests and
/// newer incoming packets advance it; no-reply requests do not.
last_sequence_expected: u64 = 0,

/// Highest contiguous request sequence known to be fully processed. A packet
/// with sequence N proves requests below N complete; a reply/error or final
/// multi-reply marker can also complete N itself.
last_sequence_done: u64 = 0,

entries: std.array_hash_map.Auto(u64, Entry) = .empty,

/// Min-heap of out-of-order discarded request sequences. The Entry flag marks
/// a tombstone for routing; this heap orders retirement by the completion
/// watermark without scanning the request map on every packet.
discarded_min_heap: std.ArrayList(u64) = .empty,

events: std.Deque(Event) = .empty,

/// Fixed staging storage preserves socket bytes across parser allocation retries.
input_buffer: [input_buffer_size]u8 = undefined,
input_len: usize = 0,
input_offset: usize = 0,
in_progress: InProgressPacket = .{},

/// A normal single-reply request is inserted before a run of no-reply
/// requests can make the 16-bit sequence window ambiguous. Its response
/// advances the read and completion watermarks through ordinary routing.
const synchronization_threshold: u64 = 0xfffd;
const maximum_unread_sequence_distance: u64 = 0xffff;

/// Creates an empty Inbox with the default complete-packet size limit.
/// The allocator is borrowed and must outlive it.
pub fn init(allocator: Allocator, byte_order: Endian) Inbox {
    return initWithMaxPacketSize(allocator, byte_order, default_max_packet_size);
}

/// Creates an empty Inbox with a caller-selected complete-packet size limit.
/// The limit includes the fixed 32-byte packet header.
pub fn initWithMaxPacketSize(
    allocator: Allocator,
    byte_order: Endian,
    max_packet_size: usize,
) Inbox {
    return .{
        .allocator = allocator,
        .byte_order = byte_order,
        .max_packet_size = max_packet_size,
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
    self.discarded_min_heap.deinit(self.allocator);

    if (self.in_progress.packet_bytes) |bytes| self.allocator.free(bytes);

    self.* = undefined;
}

/// Returns true when another no-reply request would make 16-bit sequence
/// reconstruction ambiguous without a newer response/progress reference.
pub fn needsSync(self: *const Inbox) bool {
    return self.last_sequence_sent - self.last_sequence_expected >= synchronization_threshold;
}

/// Reserves map capacity for upcoming request entries.
///
/// Call this before writing any corresponding request bytes. Once the capacity
/// is reserved, registering up to `additional` entries cannot fail with OOM.
pub fn reserveRequestEntries(self: *Inbox, additional: usize) !void {
    if (additional > std.math.maxInt(u64) - self.last_sequence_sent) {
        return error.SequenceExhausted;
    }
    try self.entries.ensureUnusedCapacity(self.allocator, additional);
}

/// Reserves tombstone-heap capacity before registering a request that will be
/// immediately discarded. This keeps synchronization registration atomic with
/// respect to allocation failure.
pub fn reserveDiscardCapacity(self: *Inbox, additional: usize) !void {
    try self.discarded_min_heap.ensureUnusedCapacity(self.allocator, additional);
}

/// Assigns and registers the next application request sequence.
///
/// A no-reply request is rejected when a newer response reference is needed.
/// Client supplies that reference through an ordinary single-reply request
/// which it immediately discards, then retries the application registration.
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
    if (kind == .no_reply and self.needsSync()) {
        return error.SynchronizationRequired;
    }

    const distance = self.last_sequence_sent - self.last_sequence_expected;
    if (distance >= maximum_unread_sequence_distance) {
        return error.SynchronizationRequired;
    }

    const sequence = try self.nextSequence();
    try self.entries.putNoClobber(self.allocator, sequence, .{
        .kind = kind,
        .request_identity = request_identity,
    });
    self.last_sequence_sent = sequence;
    if (kind != .no_reply) self.last_sequence_expected = sequence;
    return sequence;
}

fn nextSequence(self: *const Inbox) !u64 {
    if (self.last_sequence_sent == std.math.maxInt(u64)) return error.SequenceExhausted;
    return self.last_sequence_sent + 1;
}

/// Reads exactly one complete X11 packet and routes it to the appropriate
/// request entry or event queue. Allocation failures preserve parser state;
/// other framing and I/O errors may leave the stream unusable.
pub fn receive(self: *Inbox, reader: *Reader) !void {
    if (try self.processBuffered(1) != 0) return;

    while (true) {
        const needed = try self.bytesNeeded();
        if (needed == 0) return error.InvalidInputState;

        const count = @min(needed, self.input_buffer.len);
        if (self.input_offset != self.input_len) return error.InputPending;

        self.input_offset = 0;
        self.input_len = 0;
        try reader.readSliceAll(self.input_buffer[0..count]);
        self.input_len = count;

        if (try self.processBuffered(1) != 0) return;
    }
}

/// Returns staging memory for one non-blocking transport read.
///
/// Previously staged bytes are processed before the buffer is returned. If a
/// retry fails, no buffer is returned and the staged input remains intact.
pub fn readBuffer(self: *Inbox) ![]u8 {
    try self.processInput();
    if (self.input_offset != self.input_len) return error.InputPending;
    self.input_offset = 0;
    self.input_len = 0;
    return self.input_buffer[0..];
}

/// Makes `count` bytes in the staging buffer available to the incremental parser.
/// Unconsumed bytes remain staged if processing returns an error.
pub fn receiveAvailable(self: *Inbox, count: usize) !void {
    if (self.input_offset != self.input_len) return error.InputPending;
    if (count > self.input_buffer.len) return error.InvalidInputLength;
    self.input_offset = 0;
    self.input_len = count;
    try self.processInput();
}

/// Processes all currently staged bytes without performing transport I/O.
/// Retrying after OutOfMemory resumes from the saved parser and buffer offsets.
pub fn processInput(self: *Inbox) !void {
    _ = try self.processBuffered(std.math.maxInt(usize));
}

fn processBuffered(self: *Inbox, packet_limit: usize) !usize {
    var completed: usize = 0;

    while (completed < packet_limit) {
        if (self.in_progress.header == null) {
            const missing = 32 - self.in_progress.header_len;
            const available = self.input_len - self.input_offset;
            const count = @min(missing, available);
            if (count != 0) {
                const start = self.in_progress.header_len;
                @memcpy(
                    self.in_progress.header_bytes[start .. start + count],
                    self.input_buffer[self.input_offset .. self.input_offset + count],
                );
                self.in_progress.header_len += count;
                self.input_offset += count;
            }
            if (self.in_progress.header_len != 32) break;
            self.in_progress.header = try self.decodeCurrentHeader();
        }

        try self.prepareCurrentPacket();
        const header = self.in_progress.header.?;
        const available = self.input_len - self.input_offset;

        if (self.in_progress.discarded) {
            const remaining = header.extra_len - self.in_progress.payload_discarded;
            const count = @min(remaining, available);
            self.in_progress.payload_discarded += count;
            self.input_offset += count;
            if (self.in_progress.payload_discarded != header.extra_len) break;
        } else {
            const packet_bytes = self.in_progress.packet_bytes.?;
            const remaining = packet_bytes.len - self.in_progress.packet_filled;
            const count = @min(remaining, available);
            if (count != 0) {
                const start = self.in_progress.packet_filled;
                @memcpy(
                    packet_bytes[start .. start + count],
                    self.input_buffer[self.input_offset .. self.input_offset + count],
                );
                self.in_progress.packet_filled += count;
                self.input_offset += count;
            }
            if (self.in_progress.packet_filled != packet_bytes.len) break;
        }

        try self.finishCurrentPacket();
        completed += 1;
    }

    if (self.input_offset == self.input_len) {
        self.input_offset = 0;
        self.input_len = 0;
    }
    return completed;
}

fn decodeCurrentHeader(self: *Inbox) !Header {
    const bytes = &self.in_progress.header_bytes;

    const kind: HeaderKind = switch (bytes[0]) {
        0 => .x11_error,
        1 => .reply,
        else => .event,
    };
    const response_type = bytes[0] & 0x7f;
    const has_sequence = kind != .event or response_type != 11;
    const has_length = kind == .reply or (kind == .event and response_type == 35);
    const extra_len = try extraLength(bytes, has_length, self.byte_order);
    const packet_len = try totalLength(extra_len);
    if (packet_len > self.max_packet_size) return error.PacketTooLarge;

    const sequence: ?u64 = if (has_sequence)
        try self.reconstructSequence(readU16(bytes, 2, self.byte_order))
    else
        null;

    return .{
        .bytes = self.in_progress.header_bytes,
        .kind = kind,
        .sequence = sequence,
        .extra_len = extra_len,
    };
}

fn prepareCurrentPacket(self: *Inbox) !void {
    if (self.in_progress.discarded or self.in_progress.packet_bytes != null) return;

    const header = self.in_progress.header.?;
    if (header.kind != .event) {
        const sequence = header.sequence.?;
        const entry = self.entries.getPtr(sequence) orelse return error.UnknownRequestSequence;

        if (entry.discarded) {
            if (entry.kind == .no_reply and header.kind == .reply) return error.UnexpectedReply;
            self.in_progress.discarded = true;
            return;
        }

        if (sequence <= self.last_sequence_done) return error.PacketAfterCompletion;
        if (entry.kind == .no_reply and header.kind == .reply) return error.UnexpectedReply;
    }

    const total_len = try totalLength(header.extra_len);
    const packet_bytes = try self.allocator.alloc(u8, total_len);
    @memcpy(packet_bytes[0..32], &header.bytes);
    self.in_progress.packet_bytes = packet_bytes;
    self.in_progress.packet_filled = 32;
}

fn finishCurrentPacket(self: *Inbox) !void {
    const header = self.in_progress.header.?;

    if (self.in_progress.discarded) {
        const sequence = header.sequence.?;
        const entry = self.entries.getPtr(sequence) orelse return error.UnknownRequestSequence;
        if (header.kind == .x11_error or entry.kind == .single) {
            self.advanceDone(sequence);
        }
    } else {
        const packet_bytes = self.in_progress.packet_bytes.?;
        switch (header.kind) {
            .event => {
                try self.events.pushBack(self.allocator, .{
                    .allocator = self.allocator,
                    .byte_order = self.byte_order,
                    .sequence = header.sequence,
                    .bytes = packet_bytes,
                });
            },
            .reply, .x11_error => {
                const sequence = header.sequence.?;
                const entry = self.entries.getPtr(sequence) orelse return error.UnknownRequestSequence;
                try entry.responses.pushBack(self.allocator, .{
                    .allocator = self.allocator,
                    .kind = if (header.kind == .reply) .reply else .x11_error,
                    .bytes = packet_bytes,
                });
                if (header.kind == .x11_error or entry.kind == .single) {
                    self.advanceDone(sequence);
                }
            },
        }
        self.in_progress.packet_bytes = null;
    }

    self.in_progress = .{};
}

fn bytesNeeded(self: *const Inbox) !usize {
    if (self.in_progress.header == null) return 32 - self.in_progress.header_len;

    const header = self.in_progress.header.?;
    if (self.in_progress.discarded) {
        return header.extra_len - self.in_progress.payload_discarded;
    }

    return (try totalLength(header.extra_len)) - self.in_progress.packet_filled;
}

fn reconstructSequence(self: *Inbox, wire_sequence: u16) !u64 {
    const base = self.last_sequence_read & ~@as(u64, 0xffff);
    var sequence = base | wire_sequence;

    if (sequence < self.last_sequence_read) {
        if (sequence > std.math.maxInt(u64) - 0x1_0000) return error.SequenceExhausted;
        sequence += 0x1_0000;
    }

    if (sequence > self.last_sequence_sent) return error.InvalidSequence;

    if (sequence > self.last_sequence_read) {
        self.last_sequence_read = sequence;
        self.advanceDone(sequence - 1);
    }
    if (sequence > self.last_sequence_expected) {
        self.last_sequence_expected = sequence;
    }

    return sequence;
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
    if (entry.discarded) return error.InvalidSequence;
    if (entry.responses.frontPtr()) |packet| return .{ .packet = packet };

    return switch (entry.kind) {
        .no_reply => if (sequence <= self.last_sequence_done) .success else .pending,
        .single => if (sequence <= self.last_sequence_done) .missing_reply else .pending,
        .multiple => if (sequence <= self.last_sequence_done) .done else .pending,
    };
}

/// Checks whether a live application request has the supplied opaque identity.
pub fn matchesRequestIdentity(
    self: *const Inbox,
    sequence: u64,
    request_identity: []const u8,
) bool {
    const entry = self.entries.get(sequence) orelse return false;
    return !entry.discarded and std.mem.eql(u8, entry.request_identity, request_identity);
}

/// Frees and consumes the first unread response packet.
///
/// Single-response requests are retired after their only packet is consumed.
/// Multiple-response requests remain registered until `finish` observes their
/// completed state. An X11 error is terminal for every request kind.
pub fn consume(self: *Inbox, sequence: u64) !void {
    const entry = self.entries.getPtr(sequence) orelse return error.InvalidSequence;
    if (entry.discarded or !entry.hasResponses()) return error.NoResponseAvailable;

    var packet = entry.responses.popFront().?;
    const packet_kind = packet.kind;
    packet.deinit();

    const should_remove = !entry.hasResponses() and
        (packet_kind == .x11_error or entry.kind == .single);
    if (should_remove) self.removeEntry(sequence);
}

/// Marks a decoded multiple-response packet as the final reply.
///
/// Call this after decoding and before consuming that packet. The final packet
/// is still returned as `.packet`; the next `status` returns `.done`.
pub fn markFinal(self: *Inbox, sequence: u64) !void {
    const entry = self.entries.getPtr(sequence) orelse return error.InvalidSequence;
    if (entry.discarded or entry.kind != .multiple) return error.InvalidRequestKind;
    if (!entry.hasResponses()) return error.NoResponseAvailable;
    if (entry.responses.frontPtr().?.kind != .reply) return error.InvalidPacket;

    if (entry.responses.len > 1) return error.RepliesAfterFinalReply;

    self.advanceDone(sequence);
}

/// Retires a completed multiple-response request after its `.done` state has
/// been observed and all queued packets have been consumed.
pub fn finish(self: *Inbox, sequence: u64) !void {
    const entry = self.entries.getPtr(sequence) orelse return error.InvalidSequence;
    if (entry.discarded or entry.kind != .multiple) return error.InvalidRequestKind;
    if (entry.hasResponses()) return error.ResponsesPending;
    if (sequence > self.last_sequence_done) return error.RequestPending;
    self.removeEntry(sequence);
}

/// Consumes a terminal no-reply success or a single request's missing-reply
/// result. Packet results must instead be consumed with `consume`.
pub fn finishResult(self: *Inbox, sequence: u64) !void {
    const entry = self.entries.getPtr(sequence) orelse return error.InvalidSequence;
    if (entry.discarded or entry.hasResponses()) return error.InvalidState;
    if (sequence > self.last_sequence_done) return error.RequestPending;
    if (entry.kind == .multiple) return error.InvalidRequestKind;
    self.removeEntry(sequence);
}

/// Discards buffered packets and suppresses future packets for a request.
/// This does not cancel or remove the request from the X server.
pub fn discard(self: *Inbox, sequence: u64) !void {
    const entry = self.entries.getPtr(sequence) orelse return error.InvalidSequence;
    if (entry.discarded) return error.InvalidSequence;

    if (sequence <= self.last_sequence_done) {
        self.removeEntry(sequence);
        return;
    }

    try self.discarded_min_heap.ensureUnusedCapacity(self.allocator, 1);

    while (entry.responses.len != 0) {
        var packet = entry.responses.popFront().?;
        packet.deinit();
    }
    entry.responses.deinit(self.allocator);
    entry.responses = .empty;
    entry.discarded = true;

    if (self.in_progress.header) |header| {
        if (header.kind != .event and header.sequence.? == sequence) {
            if (self.in_progress.packet_bytes) |bytes| {
                self.in_progress.payload_discarded = self.in_progress.packet_filled - 32;
                self.allocator.free(bytes);
                self.in_progress.packet_bytes = null;
                self.in_progress.packet_filled = 0;
            }
            self.in_progress.discarded = true;
        }
    }

    self.pushDiscarded(sequence);
}

/// Transfers the oldest queued event to the caller. The caller owns the
/// returned event and must call `deinit`.
pub fn popEvent(self: *Inbox) ?Event {
    return self.events.popFront();
}

fn advanceDone(self: *Inbox, sequence: u64) void {
    if (sequence > self.last_sequence_done) self.last_sequence_done = sequence;
    self.retireDiscarded();
}

fn retireDiscarded(self: *Inbox) void {
    while (self.discarded_min_heap.items.len != 0) {
        if (self.discarded_min_heap.items[0] > self.last_sequence_done) break;
        const sequence = self.popDiscarded();
        self.removeEntry(sequence);
    }
}

fn pushDiscarded(self: *Inbox, sequence: u64) void {
    self.discarded_min_heap.appendAssumeCapacity(sequence);

    var index = self.discarded_min_heap.items.len - 1;
    while (index != 0) {
        const parent = (index - 1) / 2;
        if (self.discarded_min_heap.items[parent] <= self.discarded_min_heap.items[index]) break;
        std.mem.swap(u64, &self.discarded_min_heap.items[parent], &self.discarded_min_heap.items[index]);
        index = parent;
    }
}

fn popDiscarded(self: *Inbox) u64 {
    const minimum = self.discarded_min_heap.items[0];
    const last_index = self.discarded_min_heap.items.len - 1;
    const last = self.discarded_min_heap.items[last_index];
    self.discarded_min_heap.items.len = last_index;

    if (last_index == 0) return minimum;

    self.discarded_min_heap.items[0] = last;
    var index: usize = 0;
    while (true) {
        const left = index * 2 + 1;
        if (left >= self.discarded_min_heap.items.len) break;
        const right = left + 1;
        var smallest = left;
        if (right < self.discarded_min_heap.items.len and
            self.discarded_min_heap.items[right] < self.discarded_min_heap.items[left])
        {
            smallest = right;
        }
        if (self.discarded_min_heap.items[index] <= self.discarded_min_heap.items[smallest]) break;
        std.mem.swap(u64, &self.discarded_min_heap.items[index], &self.discarded_min_heap.items[smallest]);
        index = smallest;
    }

    return minimum;
}

fn removeEntry(self: *Inbox, sequence: u64) void {
    if (self.entries.fetchSwapRemove(sequence)) |removed| {
        var entry = removed.value;
        entry.deinit(self.allocator);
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

fn writeU32(bytes: []u8, offset: usize, value: u32, byte_order: Endian) void {
    switch (byte_order) {
        .little => {
            bytes[offset] = @truncate(value);
            bytes[offset + 1] = @truncate(value >> 8);
            bytes[offset + 2] = @truncate(value >> 16);
            bytes[offset + 3] = @truncate(value >> 24);
        },
        .big => {
            bytes[offset] = @truncate(value >> 24);
            bytes[offset + 1] = @truncate(value >> 16);
            bytes[offset + 2] = @truncate(value >> 8);
            bytes[offset + 3] = @truncate(value);
        },
    }
}

fn makeVariablePacketHeader(
    response_type: u8,
    sequence: u16,
    length_words: u32,
    byte_order: Endian,
) [32]u8 {
    var bytes: [32]u8 = @splat(0);
    bytes[0] = response_type;
    writeU16(bytes[0..], 2, sequence, byte_order);
    writeU32(bytes[0..], 4, length_words, byte_order);
    return bytes;
}

test "incremental input preserves a header split across calls" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const packet = makeEvent(2, 0, .little);
    const first_buffer = try inbox.readBuffer();
    @memcpy(first_buffer[0..10], packet[0..10]);
    try inbox.receiveAvailable(10);
    try std.testing.expect(inbox.popEvent() == null);

    const second_buffer = try inbox.readBuffer();
    @memcpy(second_buffer[0..22], packet[10..]);
    try inbox.receiveAvailable(22);

    var event = inbox.popEvent().?;
    defer event.deinit();
    try std.testing.expectEqualSlices(u8, &packet, event.bytes);
}

test "incremental input routes multiple packets from one read" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const first = makeEvent(2, 0, .little);
    const second = makeEvent(3, 0, .little);
    const buffer = try inbox.readBuffer();
    @memcpy(buffer[0..32], &first);
    @memcpy(buffer[32..64], &second);
    try inbox.receiveAvailable(64);

    var first_event = inbox.popEvent().?;
    defer first_event.deinit();
    var second_event = inbox.popEvent().?;
    defer second_event.deinit();
    try std.testing.expectEqual(@as(u8, 2), first_event.bytes[0] & 0x7f);
    try std.testing.expectEqual(@as(u8, 3), second_event.bytes[0] & 0x7f);
}

test "incremental input preserves a partial GenericEvent payload in big endian" {
    var inbox = Inbox.init(std.testing.allocator, .big);
    defer inbox.deinit();

    const header = makeVariablePacketHeader(35, 0, 2, .big);
    var packet: [40]u8 = @splat(0);
    @memcpy(packet[0..32], &header);
    @memcpy(packet[32..], "12345678");

    const first_buffer = try inbox.readBuffer();
    @memcpy(first_buffer[0..35], packet[0..35]);
    try inbox.receiveAvailable(35);
    try std.testing.expect(inbox.popEvent() == null);

    const second_buffer = try inbox.readBuffer();
    @memcpy(second_buffer[0..5], packet[35..]);
    try inbox.receiveAvailable(5);

    var event = inbox.popEvent().?;
    defer event.deinit();
    try std.testing.expectEqualSlices(u8, &packet, event.bytes);
    try std.testing.expectEqual(@as(?u64, 0), event.sequence);
}

test "blocking receive completes a packet previously left partial by polling" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const packet = makeEvent(2, 0, .little);
    const buffer = try inbox.readBuffer();
    @memcpy(buffer[0..9], packet[0..9]);
    try inbox.receiveAvailable(9);

    var reader = Reader.fixed(packet[9..]);
    try inbox.receive(&reader);

    var event = inbox.popEvent().?;
    defer event.deinit();
    try std.testing.expectEqualSlices(u8, &packet, event.bytes);
}

test "discard during a partial response releases storage and drains the remainder" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    const header = makeVariablePacketHeader(1, @truncate(sequence), 2, .little);
    var packet: [40]u8 = @splat(0);
    @memcpy(packet[0..32], &header);
    @memcpy(packet[32..], "12345678");

    const first_buffer = try inbox.readBuffer();
    @memcpy(first_buffer[0..36], packet[0..36]);
    try inbox.receiveAvailable(36);
    try std.testing.expect(inbox.in_progress.packet_bytes != null);

    try inbox.discard(sequence);
    try std.testing.expect(inbox.in_progress.packet_bytes == null);
    try std.testing.expect(inbox.in_progress.discarded);

    const second_buffer = try inbox.readBuffer();
    @memcpy(second_buffer[0..4], packet[36..]);
    try inbox.receiveAvailable(4);
    try std.testing.expect(!inbox.entries.contains(sequence));
}

test "allocation failure after the header retains staged payload for retry" {
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var inbox = Inbox.init(failing_allocator.allocator(), .little);
    defer inbox.deinit();

    try inbox.reserveRequestEntries(1);
    const sequence = try inbox.registerRequest(.single);
    const header = makeVariablePacketHeader(1, @truncate(sequence), 2, .little);
    var packet: [40]u8 = @splat(0);
    @memcpy(packet[0..32], &header);
    @memcpy(packet[32..], "12345678");

    failing_allocator.fail_index = failing_allocator.alloc_index;
    const buffer = try inbox.readBuffer();
    @memcpy(buffer[0..40], &packet);
    try std.testing.expectError(error.OutOfMemory, inbox.receiveAvailable(40));
    failing_allocator.fail_index = std.math.maxInt(usize);
    try inbox.processInput();

    const state = try inbox.status(sequence);
    try std.testing.expect(state == .packet);
    try std.testing.expectEqualSlices(u8, &packet, state.packet.bytes);
}

test "incremental response payload is retained across reads" {
    var inbox = Inbox.init(std.testing.allocator, .big);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    const header = makeVariablePacketHeader(1, @truncate(sequence), 2, .big);
    var packet: [40]u8 = @splat(0);
    @memcpy(packet[0..32], &header);
    @memcpy(packet[32..], "abcdefgh");

    const first_buffer = try inbox.readBuffer();
    @memcpy(first_buffer[0..35], packet[0..35]);
    try inbox.receiveAvailable(35);
    try std.testing.expect((try inbox.status(sequence)) == .pending);

    const second_buffer = try inbox.readBuffer();
    @memcpy(second_buffer[0..5], packet[35..]);
    try inbox.receiveAvailable(5);

    const state = try inbox.status(sequence);
    try std.testing.expect(state == .packet);
    try std.testing.expectEqualSlices(u8, &packet, state.packet.bytes);
    try std.testing.expectEqual(Inbox.PacketKind.reply, state.packet.kind);
}

test "incremental input routes interleaved replies errors and events in order" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const reply_sequence = try inbox.registerRequest(.single);
    const error_sequence = try inbox.registerRequest(.single);
    const event_sequence = try inbox.registerRequest(.no_reply);

    const reply = makeReply(@truncate(reply_sequence), .little);
    const packet_error = makeError(@truncate(error_sequence), .little);
    const event_packet = makeEvent(2, @truncate(event_sequence), .little);

    const buffer = try inbox.readBuffer();
    @memcpy(buffer[0..32], &reply);
    @memcpy(buffer[32..64], &packet_error);
    @memcpy(buffer[64..96], &event_packet);
    try inbox.receiveAvailable(96);

    const reply_state = try inbox.status(reply_sequence);
    try std.testing.expect(reply_state == .packet);
    try std.testing.expectEqual(Inbox.PacketKind.reply, reply_state.packet.kind);

    const error_state = try inbox.status(error_sequence);
    try std.testing.expect(error_state == .packet);
    try std.testing.expectEqual(Inbox.PacketKind.x11_error, error_state.packet.kind);

    var event = inbox.popEvent().?;
    defer event.deinit();
    try std.testing.expectEqual(@as(?u64, event_sequence), event.sequence);
    try std.testing.expectEqual(@as(u8, 2), event.bytes[0] & 0x7f);
    try std.testing.expect(inbox.popEvent() == null);
}

test "incremental big-endian response retains the reconstructed sequence" {
    var inbox = Inbox.init(std.testing.allocator, .big);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    const packet = makeReply(@truncate(sequence), .big);
    const buffer = try inbox.readBuffer();
    @memcpy(buffer[0..32], &packet);
    try inbox.receiveAvailable(32);

    const state = try inbox.status(sequence);
    try std.testing.expect(state == .packet);
    try std.testing.expectEqual(sequence, inbox.last_sequence_read);
    try std.testing.expectEqualSlices(u8, &packet, state.packet.bytes);
}

test "discard before a split header completes drains the response payload" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    const header = makeVariablePacketHeader(1, @truncate(sequence), 2, .little);
    var packet: [40]u8 = @splat(0);
    @memcpy(packet[0..32], &header);
    @memcpy(packet[32..], "abcdefgh");

    const first_buffer = try inbox.readBuffer();
    @memcpy(first_buffer[0..11], packet[0..11]);
    try inbox.receiveAvailable(11);
    try inbox.discard(sequence);

    const second_buffer = try inbox.readBuffer();
    @memcpy(second_buffer[0..29], packet[11..40]);
    try inbox.receiveAvailable(29);
    try std.testing.expect(!inbox.entries.contains(sequence));
    try std.testing.expect(inbox.popEvent() == null);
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

    inbox.last_sequence_sent = std.math.maxInt(u64) - 1;
    try std.testing.expectError(
        error.SequenceExhausted,
        inbox.reserveRequestEntries(2),
    );
    try std.testing.expectEqual(std.math.maxInt(u64) - 1, inbox.last_sequence_sent);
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
    try std.testing.expectEqual(sequence, inbox.last_sequence_read);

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

    try std.testing.expectEqual(@as(u64, first), inbox.last_sequence_done);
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

    try std.testing.expectEqual(@as(u64, 1), inbox.last_sequence_done);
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
    try std.testing.expectEqual(@as(u64, 0), inbox.last_sequence_done);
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
    const first_bytes = makeEvent(2, 1, .little);
    const keymap_bytes = makeEvent(11, 0, .little);

    var first_reader = Reader.fixed(&first_bytes);
    try inbox.receive(&first_reader);
    var keymap_reader = Reader.fixed(&keymap_bytes);
    try inbox.receive(&keymap_reader);

    var first = inbox.popEvent().?;
    defer first.deinit();
    try std.testing.expectEqual(@as(?u64, 1), first.sequence);
    try std.testing.expectEqual(@as(u64, 1), inbox.last_sequence_read);

    var keymap = inbox.popEvent().?;
    defer keymap.deinit();
    try std.testing.expectEqual(@as(?u64, null), keymap.sequence);
    try std.testing.expectEqual(@as(u64, 1), inbox.last_sequence_read);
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

    inbox.last_sequence_sent = 0xffff;
    inbox.last_sequence_read = 0xffff;
    inbox.last_sequence_expected = 0xffff;
    inbox.last_sequence_done = 0xffff;

    const sequence = try inbox.registerRequest(.single);
    try std.testing.expectEqual(@as(u64, 0x1_0000), sequence);

    const bytes = makeReply(0, .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    const state = try inbox.status(sequence);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
    try std.testing.expectEqual(sequence, inbox.last_sequence_read);
}

test "a discarded single-reply request establishes no-reply completion" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const request = try inbox.registerRequest(.no_reply);
    const barrier = try inbox.registerRequest(.single);
    try inbox.discard(barrier);
    const following = try inbox.registerRequest(.single);
    try std.testing.expectEqual(@as(u64, 2), barrier);
    try std.testing.expectEqual(@as(u64, 3), following);

    const bytes = makeReply(@truncate(barrier), .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    try std.testing.expectEqual(barrier, inbox.last_sequence_done);
    const state = try inbox.status(request);
    try std.testing.expect(std.meta.activeTag(state) == .success);
    try inbox.finishResult(request);
    try std.testing.expect(std.meta.activeTag(try inbox.status(following)) == .pending);
}

test "reply-bearing requests re-establish the no-reply sequence window" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    inbox.last_sequence_sent = synchronization_threshold;
    inbox.last_sequence_read = 0;
    inbox.last_sequence_expected = 0;
    try std.testing.expect(inbox.needsSync());
    try std.testing.expectError(
        error.SynchronizationRequired,
        inbox.registerRequest(.no_reply),
    );

    const barrier = try inbox.registerRequest(.single);
    try inbox.discard(barrier);
    try std.testing.expectEqual(synchronization_threshold + 1, barrier);
    try std.testing.expectEqual(barrier, inbox.last_sequence_expected);
    try std.testing.expect(!inbox.needsSync());

    const application = try inbox.registerRequest(.single);
    try std.testing.expectEqual(barrier + 1, application);
    const next_no_reply = try inbox.registerRequest(.no_reply);
    try std.testing.expectEqual(application + 1, next_no_reply);
}

test "a discarded single-reply barrier reconstructs across the 16-bit boundary" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const anchor: u64 = 0xffff;
    inbox.last_sequence_read = anchor;
    inbox.last_sequence_expected = anchor;
    inbox.last_sequence_done = anchor;
    inbox.last_sequence_sent = anchor + synchronization_threshold;
    try std.testing.expect(inbox.needsSync());

    const barrier = try inbox.registerRequest(.single);
    try inbox.discard(barrier);
    try std.testing.expectEqual(anchor + synchronization_threshold + 1, barrier);
    const following = try inbox.registerRequest(.single);
    try std.testing.expectEqual(barrier + 1, following);

    const bytes = makeReply(@truncate(barrier), .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    try std.testing.expectEqual(barrier, inbox.last_sequence_read);
    try std.testing.expectEqual(barrier, inbox.last_sequence_done);
    try std.testing.expectEqual(barrier + 1, inbox.last_sequence_expected);
    try std.testing.expect(std.meta.activeTag(try inbox.status(following)) == .pending);
}

test "a discarded single-reply barrier drains its X11 error" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const earlier = try inbox.registerRequest(.no_reply);
    const barrier = try inbox.registerRequest(.single);
    try inbox.discard(barrier);
    const following = try inbox.registerRequest(.single);

    const bytes = makeError(@truncate(barrier), .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    try std.testing.expectEqual(barrier, inbox.last_sequence_done);
    const earlier_state = try inbox.status(earlier);
    try std.testing.expect(std.meta.activeTag(earlier_state) == .success);
    try inbox.finishResult(earlier);
    try std.testing.expect(std.meta.activeTag(try inbox.status(following)) == .pending);
    try std.testing.expect(!inbox.entries.contains(barrier));
}

test "discarded single-reply barriers retire independently" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const first = try inbox.registerRequest(.single);
    try inbox.discard(first);
    const application = try inbox.registerRequest(.no_reply);
    const second = try inbox.registerRequest(.single);
    try inbox.discard(second);

    const first_reply = makeReply(@truncate(first), .little);
    var first_reader = Reader.fixed(&first_reply);
    try inbox.receive(&first_reader);
    try std.testing.expect(!inbox.entries.contains(first));
    try std.testing.expect(inbox.entries.contains(second));

    const second_reply = makeReply(@truncate(second), .little);
    var second_reader = Reader.fixed(&second_reply);
    try inbox.receive(&second_reader);
    try std.testing.expect(!inbox.entries.contains(second));
    try std.testing.expectEqual(second, inbox.last_sequence_done);
    try std.testing.expect(std.meta.activeTag(try inbox.status(application)) == .success);
}

test "a later discarded single-reply request completes multiple replies" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const request = try inbox.registerRequest(.multiple);
    const barrier = try inbox.registerRequest(.single);
    try inbox.discard(barrier);

    const first = makeReply(@truncate(request), .little);
    var first_reader = Reader.fixed(&first);
    try inbox.receive(&first_reader);
    const second = makeReply(@truncate(request), .little);
    var second_reader = Reader.fixed(&second);
    try inbox.receive(&second_reader);
    try std.testing.expectEqual(request - 1, inbox.last_sequence_done);

    const barrier_bytes = makeReply(@truncate(barrier), .little);
    var barrier_reader = Reader.fixed(&barrier_bytes);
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

test "multiple request rejects packets after its terminal error completion" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.multiple);
    const error_bytes = makeError(@truncate(sequence), .little);
    var error_reader = Reader.fixed(&error_bytes);
    try inbox.receive(&error_reader);

    const trailing_reply = makeReply(@truncate(sequence), .little);
    var reply_reader = Reader.fixed(&trailing_reply);
    try std.testing.expectError(
        error.PacketAfterCompletion,
        inbox.receive(&reply_reader),
    );
}

test "multiple request rejects packets after its final reply completion" {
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
        error.PacketAfterCompletion,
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
    try std.testing.expectEqual(sequence, inbox.last_sequence_read);
}

test "big-endian X11 error sequences are decoded correctly" {
    var inbox = Inbox.init(std.testing.allocator, .big);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    const bytes = makeError(@truncate(sequence), .big);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    const state = try inbox.status(sequence);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
    try std.testing.expectEqual(PacketKind.x11_error, state.packet.kind);
    try std.testing.expectEqual(sequence, inbox.last_sequence_read);
}

test "discard min-heap retires tombstones in sequence order" {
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

test "reply-bearing request can re-establish a full sequence window" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    inbox.last_sequence_sent = maximum_unread_sequence_distance - 1;
    inbox.last_sequence_expected = 0;
    inbox.last_sequence_read = 0;

    try std.testing.expect(inbox.needsSync());
    try std.testing.expectError(
        error.SynchronizationRequired,
        inbox.registerRequest(.no_reply),
    );

    const sequence = try inbox.registerRequest(.single);
    try std.testing.expectEqual(maximum_unread_sequence_distance, sequence);
    try std.testing.expectEqual(sequence, inbox.last_sequence_expected);
    try std.testing.expect(!inbox.needsSync());
}

test "sequence exhaustion never wraps the 64-bit request counter" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    inbox.last_sequence_sent = std.math.maxInt(u64);
    inbox.last_sequence_read = inbox.last_sequence_sent;
    inbox.last_sequence_expected = inbox.last_sequence_sent;
    inbox.last_sequence_done = inbox.last_sequence_sent;

    try std.testing.expectError(
        error.SequenceExhausted,
        inbox.registerRequest(.single),
    );
}

test "sequence watermarks distinguish assignment, read, expected reference, and completion" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const first = try inbox.registerRequest(.no_reply);
    try std.testing.expectEqual(@as(u64, 1), inbox.last_sequence_sent);
    try std.testing.expectEqual(@as(u64, 0), inbox.last_sequence_read);
    try std.testing.expectEqual(@as(u64, 0), inbox.last_sequence_expected);
    try std.testing.expectEqual(@as(u64, 0), inbox.last_sequence_done);

    const second = try inbox.registerRequest(.single);
    try std.testing.expectEqual(second, inbox.last_sequence_expected);
    const third = try inbox.registerRequest(.no_reply);
    try std.testing.expectEqual(second, inbox.last_sequence_expected);

    const event = makeEvent(2, @truncate(third), .little);
    var reader = Reader.fixed(&event);
    try inbox.receive(&reader);

    try std.testing.expectEqual(third, inbox.last_sequence_read);
    try std.testing.expectEqual(third, inbox.last_sequence_expected);
    try std.testing.expectEqual(second, inbox.last_sequence_done);
    try std.testing.expect(std.meta.activeTag(try inbox.status(first)) == .success);
    try std.testing.expect(std.meta.activeTag(try inbox.status(second)) == .missing_reply);
    try std.testing.expect(std.meta.activeTag(try inbox.status(third)) == .pending);
}

test "big-endian event sequences advance read and completion watermarks" {
    var inbox = Inbox.init(std.testing.allocator, .big);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.no_reply);
    const bytes = makeEvent(2, @truncate(sequence), .big);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    var event = inbox.popEvent().?;
    defer event.deinit();
    try std.testing.expectEqual(@as(?u64, sequence), event.sequence);
    try std.testing.expectEqual(sequence, inbox.last_sequence_read);
    try std.testing.expectEqual(sequence - 1, inbox.last_sequence_done);
}

test "discarded response payload is drained without allocation" {
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var inbox = Inbox.init(failing_allocator.allocator(), .little);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    try inbox.discard(sequence);
    failing_allocator.fail_index = failing_allocator.alloc_index;

    var bytes: [36]u8 = @splat(0);
    bytes[0] = 1;
    writeU16(bytes[0..], 2, @truncate(sequence), .little);
    bytes[4] = 1; // Four-byte reply payload, drained without allocation.
    bytes[32] = 0xde;
    bytes[33] = 0xad;
    bytes[34] = 0xbe;
    bytes[35] = 0xef;

    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);
    try std.testing.expect(!inbox.entries.contains(sequence));
    var trailing: [1]u8 = undefined;
    try std.testing.expectError(error.EndOfStream, reader.readSliceAll(&trailing));
}

test "discarded no-reply entries retire after later sequence progress" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    const discarded = try inbox.registerRequest(.no_reply);
    const following = try inbox.registerRequest(.single);
    try inbox.discard(discarded);

    const bytes = makeReply(@truncate(following), .little);
    var reader = Reader.fixed(&bytes);
    try inbox.receive(&reader);

    try std.testing.expect(!inbox.entries.contains(discarded));
    const state = try inbox.status(following);
    try std.testing.expect(std.meta.activeTag(state) == .packet);
}

test "discarded requests retire throughout sustained send and progress" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    for (0..512) |_| {
        const sequence = try inbox.registerRequest(.single);
        try inbox.discard(sequence);

        const bytes = makeReply(@truncate(sequence), .little);
        var reader = Reader.fixed(&bytes);
        try inbox.receive(&reader);

        try std.testing.expect(!inbox.entries.contains(sequence));
        try std.testing.expectEqual(@as(usize, 0), inbox.discarded_min_heap.items.len);
    }

    try std.testing.expectEqual(@as(usize, 0), inbox.entries.count());
}

test "a reply-bearing request is rejected after the sequence window is ambiguous" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    inbox.last_sequence_sent = maximum_unread_sequence_distance;
    inbox.last_sequence_expected = 0;
    inbox.last_sequence_read = 0;

    try std.testing.expectError(
        error.SynchronizationRequired,
        inbox.registerRequest(.single),
    );
}

test "reply packet limit accepts the configured boundary in both byte orders" {
    for ([_]Endian{ .little, .big }) |byte_order| {
        var inbox = Inbox.initWithMaxPacketSize(std.testing.allocator, byte_order, 36);
        defer inbox.deinit();

        const sequence = try inbox.registerRequest(.single);
        const header = makeVariablePacketHeader(1, @truncate(sequence), 1, byte_order);
        var bytes: [36]u8 = @splat(0);
        @memcpy(bytes[0..32], &header);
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
}

test "oversized reply is rejected from its header before reading the payload" {
    for ([_]Endian{ .little, .big }) |byte_order| {
        var inbox = Inbox.initWithMaxPacketSize(std.testing.allocator, byte_order, 36);
        defer inbox.deinit();

        const sequence = try inbox.registerRequest(.single);
        const header = makeVariablePacketHeader(1, @truncate(sequence), 2, byte_order);
        var reader = Reader.fixed(&header);

        try std.testing.expectError(error.PacketTooLarge, inbox.receive(&reader));
        try std.testing.expectEqual(@as(u64, 0), inbox.last_sequence_read);
    }
}

test "GenericEvent packet limit accepts the configured boundary in both byte orders" {
    for ([_]Endian{ .little, .big }) |byte_order| {
        var inbox = Inbox.initWithMaxPacketSize(std.testing.allocator, byte_order, 36);
        defer inbox.deinit();

        const sequence = try inbox.registerRequest(.no_reply);
        const header = makeVariablePacketHeader(35, @truncate(sequence), 1, byte_order);
        var bytes: [36]u8 = @splat(0);
        @memcpy(bytes[0..32], &header);
        bytes[32] = 0xde;
        bytes[33] = 0xad;
        bytes[34] = 0xbe;
        bytes[35] = 0xef;

        var reader = Reader.fixed(&bytes);
        try inbox.receive(&reader);

        var event = inbox.popEvent().?;
        defer event.deinit();
        try std.testing.expectEqual(@as(usize, 36), event.bytes.len);
        try std.testing.expectEqual(@as(u8, 0xef), event.bytes[35]);
    }
}

test "oversized GenericEvent is rejected from its header before reading the payload" {
    for ([_]Endian{ .little, .big }) |byte_order| {
        var inbox = Inbox.initWithMaxPacketSize(std.testing.allocator, byte_order, 36);
        defer inbox.deinit();

        const sequence = try inbox.registerRequest(.no_reply);
        const header = makeVariablePacketHeader(35, @truncate(sequence), 2, byte_order);
        var reader = Reader.fixed(&header);

        try std.testing.expectError(error.PacketTooLarge, inbox.receive(&reader));
        try std.testing.expectEqual(@as(u64, 0), inbox.last_sequence_read);
        try std.testing.expectEqual(@as(usize, 0), inbox.events.len);
    }
}

test "oversized discarded reply is rejected even though it would not be allocated" {
    var inbox = Inbox.initWithMaxPacketSize(std.testing.allocator, .little, 36);
    defer inbox.deinit();

    const sequence = try inbox.registerRequest(.single);
    try inbox.discard(sequence);
    const header = makeVariablePacketHeader(1, @truncate(sequence), 2, .little);
    var reader = Reader.fixed(&header);

    try std.testing.expectError(error.PacketTooLarge, inbox.receive(&reader));
    try std.testing.expect(inbox.entries.contains(sequence));
}

test "truncated packet is rejected" {
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    _ = try inbox.registerRequest(.single);
    const bytes = [_]u8{ 1, 0, 1, 0 };
    var reader = Reader.fixed(&bytes);
    try std.testing.expectError(error.EndOfStream, inbox.receive(&reader));
}
