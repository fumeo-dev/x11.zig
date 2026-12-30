//! Represents a live connection to an X server.

const Connection = @This();

const std = @import("std");
const Display = @import("Display.zig").Endpoint;

const Allocator = std.mem.Allocator;
const Io = std.Io;

const HostName = Io.net.HostName;
const Stream = Io.net.Stream;
const UnixAddress = Io.net.UnixAddress;
const IpAddress = Io.net.IpAddress;

const buffer_size = 4096;

allocator: Allocator,
io: Io,

reader_buffer: []u8,
writer_buffer: []u8,

stream_reader: Stream.Reader,
stream_writer: Stream.Writer,

/// Establishes a transport connection to an X server endpoint.
pub fn connect(allocator: Allocator, io: Io, display: Display) !Connection {
    const stream = switch (display) {
        .unix => |path| try openUnix(io, path),
        .tcp => |tcp| try openTcp(io, tcp),
    };
    errdefer stream.close(io);

    const reader_buffer = try allocator.alloc(u8, buffer_size);
    errdefer allocator.free(reader_buffer);

    const writer_buffer = try allocator.alloc(u8, buffer_size);
    errdefer allocator.free(writer_buffer);

    return .{
        .allocator = allocator,
        .io = io,

        .reader_buffer = reader_buffer,
        .writer_buffer = writer_buffer,

        .stream_reader = stream.reader(io, reader_buffer),
        .stream_writer = stream.writer(io, writer_buffer),
    };
}

/// Closes the connection and releases all resources owned by it.
pub fn close(self: *Connection) void {
    self.stream_reader.stream.close(self.io);

    self.allocator.free(self.reader_buffer);
    self.allocator.free(self.writer_buffer);
}

/// Returns the reader for the connection's X11 stream.
pub fn reader(self: *Connection) *Io.Reader {
    return &self.stream_reader.interface;
}

/// Returns the writer for the connection's X11 stream.
pub fn writer(self: *Connection) *Io.Writer {
    return &self.stream_writer.interface;
}

/// Returns the borrowed socket handle while this Connection remains open.
/// Callers may register it for readiness, but Connection retains I/O ownership.
pub fn socketHandle(self: *const Connection) Io.net.Socket.Handle {
    return self.stream_reader.stream.socket.handle;
}

/// Reads currently available stream bytes without waiting for future input.
///
/// Buffered bytes are consumed first so the stream reader and direct socket
/// reads cannot observe the same bytes out of order. `null` means no bytes were
/// ready; a zero-length destination returns zero without touching the stream.
/// `PollUnavailable` means the supplied Io implementation cannot perform a
/// zero-deadline network read. A zero-byte socket read is treated as EOF.
pub fn readAvailable(self: *Connection, destination: []u8) !?usize {
    if (destination.len == 0) return 0;

    const buffered = self.stream_reader.interface.buffered();
    if (buffered.len != 0) {
        const count = @min(buffered.len, destination.len);
        @memcpy(destination[0..count], buffered[0..count]);
        self.stream_reader.interface.toss(count);
        return count;
    }

    var data: [1][]u8 = .{destination};
    const operation_result = self.io.operateTimeout(.{ .net_read = .{
        .socket_handle = self.socketHandle(),
        .data = &data,
    } }, .{ .duration = .{
        .raw = .zero,
        .clock = .awake,
    } }) catch |err| switch (err) {
        error.Timeout => return null,
        error.ConcurrencyUnavailable => return error.PollUnavailable,
        else => return err,
    };

    const read_result = operation_result.net_read catch |err| return err;
    if (read_result.data_len == 0) return error.EndOfStream;
    return read_result.data_len;
}

fn openUnix(io: Io, path: []const u8) !Stream {
    const address = try UnixAddress.init(path);
    return address.connect(io);
}

fn openTcp(io: Io, display: Display.Tcp) !Stream {
    if (parseTcpAddress(display.host, display.port)) |address| {
        return address.connect(io, .{ .mode = .stream });
    }

    if (std.mem.indexOfScalar(u8, display.host, '%') != null) {
        const address = try IpAddress.resolve(io, display.host, display.port);
        return address.connect(io, .{ .mode = .stream });
    }

    const host = try HostName.init(display.host);
    return host.connect(io, display.port, .{ .mode = .stream });
}

fn parseTcpAddress(host: []const u8, port: u16) ?IpAddress {
    return IpAddress.parse(host, port) catch null;
}

test "parses numeric TCP endpoints before hostname resolution" {
    try std.testing.expect(std.meta.activeTag(parseTcpAddress("192.0.2.7", 6000).?) == .ip4);
    try std.testing.expect(std.meta.activeTag(parseTcpAddress("2001:db8::7", 6000).?) == .ip6);
    try std.testing.expect(parseTcpAddress("not-an-ip", 6000) == null);
}

fn initTestConnection(allocator: Allocator) !struct {
    connection: Connection,
    peer: Stream,
} {
    const listen_address: IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_address.listen(std.testing.io, .{});
    defer server.deinit(std.testing.io);

    const client_stream = try server.socket.address.connect(std.testing.io, .{ .mode = .stream });
    errdefer client_stream.close(std.testing.io);
    const peer_stream = try server.accept(std.testing.io);
    errdefer peer_stream.close(std.testing.io);

    const reader_buffer = try allocator.alloc(u8, buffer_size);
    errdefer allocator.free(reader_buffer);
    const writer_buffer = try allocator.alloc(u8, buffer_size);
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
        .peer = peer_stream,
    };
}

test "readAvailable returns null when no stream input is ready" {
    var pair = try initTestConnection(std.testing.allocator);
    defer pair.connection.close();
    defer pair.peer.close(std.testing.io);

    var bytes: [16]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, null), try pair.connection.readAvailable(&bytes));
}

test "readAvailable consumes buffered reader bytes before reading the socket" {
    var pair = try initTestConnection(std.testing.allocator);
    defer pair.connection.close();
    defer pair.peer.close(std.testing.io);

    var peer_buffer: [64]u8 = undefined;
    var peer_writer = pair.peer.writer(std.testing.io, &peer_buffer);
    try peer_writer.interface.writeAll("abcdef");
    try peer_writer.interface.flush();

    const buffered = try pair.connection.reader().peek(6);
    try std.testing.expectEqualStrings("abcdef", buffered);
    pair.connection.reader().toss(1);

    var remaining: [5]u8 = undefined;
    const count = (try pair.connection.readAvailable(&remaining)) orelse return error.MissingData;
    try std.testing.expectEqual(@as(usize, 5), count);
    try std.testing.expectEqualStrings("bcdef", &remaining);
}

test "readAvailable reads immediately available socket bytes" {
    var pair = try initTestConnection(std.testing.allocator);
    defer pair.connection.close();
    defer pair.peer.close(std.testing.io);

    var peer_buffer: [64]u8 = undefined;
    var peer_writer = pair.peer.writer(std.testing.io, &peer_buffer);
    try peer_writer.interface.writeAll("ready");
    try peer_writer.interface.flush();

    var bytes: [16]u8 = undefined;
    const count = (try pair.connection.readAvailable(&bytes)) orelse return error.MissingData;
    try std.testing.expectEqual(@as(usize, 5), count);
    try std.testing.expectEqualStrings("ready", bytes[0..count]);
}
