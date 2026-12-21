//! Represents a live connection to an X server.

const Connection = @This();

const std = @import("std");
const Display = @import("Display.zig").Display;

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

/// Opens a connection to an X server.
pub fn open(allocator: Allocator, io: Io, display: Display) !Connection {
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
