//! Resolves DISPLAY and Xauthority inputs without changing the explicit
//! Display, Connection, or Client APIs.

const std = @import("std");
const Display = @import("Display.zig").Display;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const Ip4Address = Io.net.Ip4Address;
const HostName = Io.net.HostName;

const local_socket_directory = "/tmp/.X11-unix";
const family_internet: u16 = 0;
const family_internet6: u16 = 6;
const family_local: u16 = 256;
const family_wild: u16 = 0xffff;
const default_authorization_protocol = "MIT-MAGIC-COOKIE-1";
const default_authority_file_limit = 1024 * 1024;

/// Options for environment and Xauthority discovery.
pub const Options = struct {
    /// Xauthority protocol record to select. Its data is passed unchanged to
    /// Client.openWithOptions(); MIT-MAGIC-COOKIE-1 is the default.
    authorization_protocol_name: []const u8 = default_authorization_protocol,

    /// Maximum number of bytes read from the Xauthority file.
    max_authority_file_size: usize = default_authority_file_limit,
};

/// Owns the endpoint and authorization slices returned by `discover`.
///
/// The screen number is retained because it is part of DISPLAY, although the
/// current Client API does not select a screen during connection setup.
pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    display: Display,
    display_number: u16,
    screen_number: u16,
    authorization_protocol_name: []const u8,
    authorization_protocol_data: []const u8,

    /// Releases the endpoint strings and selected Xauthority data.
    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const NetworkFamily = enum {
    any,
    ipv4,
    ipv6,
};

const ParsedDisplay = struct {
    display: Display,
    display_number: u16,
    display_number_text: []const u8,
    screen_number: u16,
    family: NetworkFamily,
};

/// An Xauthority address and, for network addresses, its exact connectable IP.
/// The IP is pinned into Result.display so auth matching and the later TCP
/// connection cannot select different addresses for a multi-address hostname.
const TargetAddress = struct {
    family: u16,
    address: []const u8,
    tcp_host: ?[]const u8 = null,
};

const AuthorityRecord = struct {
    family: u16,
    address: []const u8,
    number: []const u8,
    name: []const u8,
    data: []const u8,
};

const Authorization = struct {
    name: []const u8,
    data: []const u8,
};

const AuthorizationSelection = struct {
    authorization: Authorization,
    address: TargetAddress,
};

/// Resolves DISPLAY and the matching Xauthority record from a caller-owned
/// environment map. Missing credentials are an error; this function never
/// silently retries with unauthenticated setup data.
pub fn discover(
    allocator: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
) !Result {
    return discoverWithOptions(allocator, io, environ, .{});
}

/// Resolves DISPLAY and Xauthority using explicit discovery options.
pub fn discoverWithOptions(
    allocator: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    options: Options,
) !Result {
    if (options.authorization_protocol_name.len == 0 or
        options.authorization_protocol_name.len > std.math.maxInt(u16) or
        options.max_authority_file_size == 0)
    {
        return error.InvalidOptions;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const arena_allocator = arena.allocator();

    const display_text = environ.get("DISPLAY") orelse return error.MissingDisplay;
    const parsed_display = try parseDisplay(arena_allocator, display_text);

    const authority_path = try resolveAuthorityPath(arena_allocator, environ);
    const authority_bytes = Io.Dir.cwd().readFileAlloc(
        io,
        authority_path,
        arena_allocator,
        .limited(options.max_authority_file_size),
    ) catch |err| switch (err) {
        error.StreamTooLong => return error.AuthorityFileTooLarge,
        else => return err,
    };

    const addresses = try targetAddresses(arena_allocator, io, parsed_display);
    const selected = try findAuthorization(
        authority_bytes,
        addresses,
        parsed_display.display_number_text,
        options.authorization_protocol_name,
    );

    const display: Display = switch (parsed_display.display) {
        .unix => parsed_display.display,
        .tcp => |tcp| .{ .tcp = .{
            .host = selected.address.tcp_host orelse unreachable,
            .port = tcp.port,
        } },
    };

    return .{
        .arena = arena,
        .display = display,
        .display_number = parsed_display.display_number,
        .screen_number = parsed_display.screen_number,
        .authorization_protocol_name = try arena_allocator.dupe(
            u8,
            selected.authorization.name,
        ),
        .authorization_protocol_data = selected.authorization.data,
    };
}

fn resolveAuthorityPath(
    allocator: Allocator,
    environ: *const std.process.Environ.Map,
) ![]const u8 {
    if (environ.get("XAUTHORITY")) |path| {
        if (path.len == 0) return error.EmptyAuthorityPath;
        return path;
    }

    const home = environ.get("HOME") orelse return error.MissingHome;
    if (home.len == 0) return error.MissingHome;
    const separator = if (std.mem.endsWith(u8, home, "/")) "" else "/";
    return std.fmt.allocPrint(allocator, "{s}{s}.Xauthority", .{ home, separator });
}

fn parseDisplay(allocator: Allocator, value: []const u8) !ParsedDisplay {
    if (value.len == 0 or std.mem.indexOfScalar(u8, value, 0) != null) {
        return error.InvalidDisplay;
    }

    var protocol: ?[]const u8 = null;
    var address_and_display = value;

    if (std.mem.indexOfScalar(u8, value, '/')) |slash| {
        if (slash == 0 or slash + 1 == value.len or
            std.mem.indexOfScalar(u8, value[slash + 1 ..], '/') != null)
        {
            return error.InvalidDisplay;
        }
        protocol = value[0..slash];
        address_and_display = value[slash + 1 ..];
    } else if (std.mem.startsWith(u8, value, "unix:")) {
        protocol = "unix";
        address_and_display = value["unix".len..];
    } else if (std.mem.startsWith(u8, value, "local:")) {
        protocol = "local";
        address_and_display = value["local".len..];
    }

    var host: []const u8 = undefined;
    var display_and_screen: []const u8 = undefined;

    if (std.mem.startsWith(u8, address_and_display, "[")) {
        const close = std.mem.indexOfScalar(u8, address_and_display, ']') orelse
            return error.InvalidDisplay;
        if (close + 1 >= address_and_display.len or address_and_display[close + 1] != ':' or
            std.mem.indexOfScalar(u8, address_and_display[close + 1 ..], ']') != null)
        {
            return error.InvalidDisplay;
        }
        host = address_and_display[1..close];
        display_and_screen = address_and_display[close + 2 ..];
        if (host.len == 0) return error.InvalidDisplay;
    } else {
        const colon = std.mem.indexOfScalar(u8, address_and_display, ':') orelse
            return error.InvalidDisplay;
        host = address_and_display[0..colon];
        display_and_screen = address_and_display[colon + 1 ..];
        if (std.mem.indexOfScalar(u8, display_and_screen, ':') != null) {
            // A double colon denotes DECnet in Xlib display syntax. It is not
            // implemented here and must not accidentally become a TCP host.
            return error.UnsupportedDisplayProtocol;
        }
    }

    const dot = std.mem.indexOfScalar(u8, display_and_screen, '.');
    const display_text = if (dot) |index| display_and_screen[0..index] else display_and_screen;
    const screen_text = if (dot) |index| display_and_screen[index + 1 ..] else "0";
    if (dot != null and std.mem.indexOfScalar(u8, screen_text, '.') != null) {
        return error.InvalidDisplay;
    }

    const display_number = try parseDecimal(display_text);
    const screen_number = try parseDecimal(screen_text);

    const selected_protocol = protocol orelse if (host.len == 0) "local" else "tcp";
    if (std.mem.eql(u8, selected_protocol, "local") or
        std.mem.eql(u8, selected_protocol, "unix"))
    {
        if (host.len != 0) return error.InvalidDisplay;
        const path = try std.fmt.allocPrint(
            allocator,
            "{s}/X{d}",
            .{ local_socket_directory, display_number },
        );
        return .{
            .display = .{ .unix = path },
            .display_number = display_number,
            .display_number_text = display_text,
            .screen_number = screen_number,
            .family = .any,
        };
    }

    const family: NetworkFamily = if (std.mem.eql(u8, selected_protocol, "inet"))
        .ipv4
    else if (std.mem.eql(u8, selected_protocol, "inet6"))
        .ipv6
    else if (std.mem.eql(u8, selected_protocol, "tcp"))
        .any
    else
        return error.UnsupportedDisplayProtocol;

    if (host.len == 0) return error.InvalidDisplay;
    if (display_number > std.math.maxInt(u16) - 6000) return error.DisplayPortOutOfRange;
    const owned_host = try allocator.dupe(u8, host);
    return .{
        .display = .{ .tcp = .{
            .host = owned_host,
            .port = 6000 + display_number,
        } },
        .display_number = display_number,
        .display_number_text = display_text,
        .screen_number = screen_number,
        .family = family,
    };
}

fn parseDecimal(value: []const u8) error{InvalidDisplay}!u16 {
    if (value.len == 0) return error.InvalidDisplay;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidDisplay;
    }
    return std.fmt.parseInt(u16, value, 10) catch error.InvalidDisplay;
}

fn targetAddresses(
    allocator: Allocator,
    io: Io,
    parsed: ParsedDisplay,
) ![]TargetAddress {
    switch (parsed.display) {
        .unix => {
            const local = try localTargetAddress(allocator, null);
            return allocator.dupe(TargetAddress, &.{local});
        },
        .tcp => |tcp| {
            var addresses: [33]TargetAddress = undefined;
            var address_count: usize = 0;
            var loopback_host: ?[]const u8 = null;

            const numeric_address: ?IpAddress = if (IpAddress.parse(tcp.host, tcp.port)) |address|
                address
            else |_| if (std.mem.indexOfScalar(u8, tcp.host, '%') != null)
                try IpAddress.resolve(io, tcp.host, tcp.port)
            else
                null;

            if (numeric_address) |address| {
                if (!ipFamilyMatches(address, parsed.family)) return error.AddressFamilyUnsupported;
                addresses[address_count] = try targetFromIpAddress(allocator, io, address);
                address_count += 1;
                if (isLoopbackAddress(address)) loopback_host = addresses[0].tcp_host;
            } else {
                const hostname = try HostName.init(tcp.host);
                var lookup_buffer: [32]HostName.LookupResult = undefined;
                var lookup_queue: Io.Queue(HostName.LookupResult) = .init(&lookup_buffer);
                const family: ?IpAddress.Family = switch (parsed.family) {
                    .any => null,
                    .ipv4 => .ip4,
                    .ipv6 => .ip6,
                };
                try hostname.lookup(io, &lookup_queue, .{
                    .port = tcp.port,
                    .family = family,
                });

                while (lookup_queue.getOne(io)) |result| {
                    switch (result) {
                        .address => |address| {
                            if (address_count == 32) return error.TooManyResolvedAddresses;
                            addresses[address_count] = try targetFromIpAddress(allocator, io, address);
                            if (loopback_host == null and isLoopbackAddress(address)) {
                                loopback_host = addresses[address_count].tcp_host;
                            }
                            address_count += 1;
                        },
                        .canonical_name => {},
                    }
                } else |err| switch (err) {
                    error.Closed => {},
                    error.Canceled => return err,
                }
            }

            if (address_count == 0) return error.NoAddressReturned;
            if (loopback_host) |host| {
                addresses[address_count] = try localTargetAddress(allocator, host);
                address_count += 1;
            }
            return allocator.dupe(TargetAddress, addresses[0..address_count]);
        },
    }
}

fn localTargetAddress(allocator: Allocator, tcp_host: ?[]const u8) !TargetAddress {
    var hostname_buffer: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = try std.posix.gethostname(&hostname_buffer);
    return .{
        .family = family_local,
        .address = try allocator.dupe(u8, hostname),
        .tcp_host = if (tcp_host) |host| try allocator.dupe(u8, host) else null,
    };
}

fn isLoopbackAddress(address: IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| ip4.bytes[0] == 127,
        .ip6 => |ip6| if (Ip4Address.fromIp6(ip6)) |ip4| ip4.bytes[0] == 127 else std.mem.eql(u8, &ip6.bytes, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }),
    };
}

fn ipFamilyMatches(address: IpAddress, family: NetworkFamily) bool {
    return switch (family) {
        .any => true,
        .ipv4 => std.meta.activeTag(address) == .ip4,
        .ipv6 => std.meta.activeTag(address) == .ip6,
    };
}

fn targetFromIpAddress(allocator: Allocator, io: Io, address: IpAddress) !TargetAddress {
    var mapped_ipv4: ?Ip4Address = null;
    const family: u16 = switch (address) {
        .ip4 => family_internet,
        .ip6 => |ip6| if (Ip4Address.fromIp6(ip6)) |ip4| blk: {
            mapped_ipv4 = ip4;
            break :blk family_internet;
        } else family_internet6,
    };
    const address_bytes: []const u8 = switch (address) {
        .ip4 => |*ip4| ip4.bytes[0..],
        .ip6 => |*ip6| if (mapped_ipv4) |*ip4| ip4.bytes[0..] else ip6.bytes[0..],
    };

    var formatted: Io.Writer.Allocating = .init(allocator);
    defer formatted.deinit();
    try address.formatResolved(io, &formatted.writer);
    const with_port = formatted.written();
    const host = switch (address) {
        .ip4 => with_port[0 .. std.mem.indexOfScalar(u8, with_port, ':') orelse return error.InvalidAddress],
        .ip6 => with_port[1 .. std.mem.indexOfScalar(u8, with_port, ']') orelse return error.InvalidAddress],
    };
    return .{
        .family = family,
        .address = try allocator.dupe(u8, address_bytes),
        .tcp_host = try allocator.dupe(u8, host),
    };
}

fn findAuthorization(
    bytes: []const u8,
    addresses: []const TargetAddress,
    display_number: []const u8,
    protocol_name: []const u8,
) !AuthorizationSelection {
    var offset: usize = 0;
    var selected: ?AuthorizationSelection = null;

    // Parse to EOF even after finding a match. A truncated trailing record is
    // a malformed file, not a reason to accept a partially validated prefix.
    while (offset < bytes.len) {
        const record = try readAuthorityRecord(bytes, &offset);
        if (selected != null or !std.mem.eql(u8, record.name, protocol_name)) continue;
        if (record.number.len != 0 and !std.mem.eql(u8, record.number, display_number)) continue;

        for (addresses) |address| {
            if (recordMatchesAddress(record, address)) {
                selected = .{
                    .authorization = .{ .name = record.name, .data = record.data },
                    .address = address,
                };
                break;
            }
        }
    }
    return selected orelse error.NoMatchingAuthority;
}

fn recordMatchesAddress(record: AuthorityRecord, address: TargetAddress) bool {
    if (record.family == family_wild) return true;
    return record.family == address.family and std.mem.eql(u8, record.address, address.address);
}

fn readAuthorityRecord(bytes: []const u8, offset: *usize) error{InvalidAuthorityFile}!AuthorityRecord {
    const family = try readU16(bytes, offset);
    const address = try readAuthorityField(bytes, offset);
    const number = try readAuthorityField(bytes, offset);
    const name = try readAuthorityField(bytes, offset);
    const data = try readAuthorityField(bytes, offset);
    return .{
        .family = family,
        .address = address,
        .number = number,
        .name = name,
        .data = data,
    };
}

fn readU16(bytes: []const u8, offset: *usize) error{InvalidAuthorityFile}!u16 {
    if (offset.* > bytes.len or bytes.len - offset.* < 2) return error.InvalidAuthorityFile;
    const value = std.mem.readInt(u16, bytes[offset.*..][0..2], .big);
    offset.* += 2;
    return value;
}

fn readAuthorityField(bytes: []const u8, offset: *usize) error{InvalidAuthorityFile}![]const u8 {
    const length = try readU16(bytes, offset);
    if (offset.* > bytes.len or bytes.len - offset.* < length) return error.InvalidAuthorityFile;
    const field = bytes[offset.* .. offset.* + length];
    offset.* += length;
    return field;
}

fn appendAuthorityRecord(
    writer: *Io.Writer,
    family: u16,
    address: []const u8,
    number: []const u8,
    name: []const u8,
    data: []const u8,
) !void {
    try writer.writeInt(u16, family, .big);
    for ([_][]const u8{ address, number, name, data }) |field| {
        try writer.writeInt(u16, @intCast(field.len), .big);
        try writer.writeAll(field);
    }
}

test "parses local, TCP, and family-specific DISPLAY names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const local = try parseDisplay(allocator, ":2.3");
    try std.testing.expectEqualStrings("/tmp/.X11-unix/X2", local.display.unix);
    try std.testing.expectEqual(@as(u16, 2), local.display_number);
    try std.testing.expectEqual(@as(u16, 3), local.screen_number);
    try std.testing.expectEqualStrings("2", local.display_number_text);

    const tcp = try parseDisplay(allocator, "tcp/example.org:10.1");
    try std.testing.expectEqualStrings("example.org", tcp.display.tcp.host);
    try std.testing.expectEqual(@as(u16, 6010), tcp.display.tcp.port);
    try std.testing.expectEqual(NetworkFamily.any, tcp.family);
    try std.testing.expectEqual(@as(u16, 1), tcp.screen_number);

    const inet = try parseDisplay(allocator, "inet/example.org:0");
    try std.testing.expectEqual(NetworkFamily.ipv4, inet.family);
    const inet6 = try parseDisplay(allocator, "inet6/[::1]:1");
    try std.testing.expectEqualStrings("::1", inet6.display.tcp.host);
    try std.testing.expectEqual(NetworkFamily.ipv6, inet6.family);

    const unix = try parseDisplay(allocator, "unix:7");
    try std.testing.expectEqualStrings("/tmp/.X11-unix/X7", unix.display.unix);
    const unix_protocol = try parseDisplay(allocator, "unix/:8.2");
    try std.testing.expectEqualStrings("/tmp/.X11-unix/X8", unix_protocol.display.unix);
    try std.testing.expectEqual(@as(u16, 2), unix_protocol.screen_number);
    const local_protocol = try parseDisplay(allocator, "local/:9");
    try std.testing.expectEqualStrings("/tmp/.X11-unix/X9", local_protocol.display.unix);
}

test "rejects malformed and unsupported DISPLAY names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try std.testing.expectError(error.InvalidDisplay, parseDisplay(allocator, ""));
    try std.testing.expectError(error.InvalidDisplay, parseDisplay(allocator, ":"));
    try std.testing.expectError(error.InvalidDisplay, parseDisplay(allocator, ":1."));
    try std.testing.expectError(error.UnsupportedDisplayProtocol, parseDisplay(allocator, "host::1"));
    try std.testing.expectError(error.InvalidDisplay, parseDisplay(allocator, "[::1:0"));
    try std.testing.expectError(error.UnsupportedDisplayProtocol, parseDisplay(allocator, "decnet/host:0"));
    try std.testing.expectError(error.DisplayPortOutOfRange, parseDisplay(allocator, "host:59536"));
}

test "recognizes IPv4, IPv6, and IPv4-mapped IPv6 loopback addresses" {
    try std.testing.expect(isLoopbackAddress(try IpAddress.parse("127.0.0.1", 6000)));
    try std.testing.expect(isLoopbackAddress(try IpAddress.parse("127.42.0.9", 6000)));
    try std.testing.expect(isLoopbackAddress(try IpAddress.parse("::1", 6000)));
    try std.testing.expect(isLoopbackAddress(try IpAddress.parse("::ffff:127.0.0.1", 6000)));
    try std.testing.expect(!isLoopbackAddress(try IpAddress.parse("192.0.2.1", 6000)));
    try std.testing.expect(!isLoopbackAddress(try IpAddress.parse("2001:db8::1", 6000)));
}

test "formats resolved addresses as pinned TCP endpoints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const ipv4 = try IpAddress.parse("192.0.2.7", 6000);
    const target4 = try targetFromIpAddress(allocator, std.testing.io, ipv4);
    try std.testing.expectEqual(family_internet, target4.family);
    try std.testing.expectEqualStrings("192.0.2.7", target4.tcp_host.?);

    const ipv6 = try IpAddress.parse("2001:db8::7", 6000);
    const target6 = try targetFromIpAddress(allocator, std.testing.io, ipv6);
    try std.testing.expectEqual(family_internet6, target6.family);
    try std.testing.expectEqualStrings("2001:db8::7", target6.tcp_host.?);

    const mapped = try IpAddress.parse("::ffff:192.0.2.7", 6000);
    const target_mapped = try targetFromIpAddress(allocator, std.testing.io, mapped);
    try std.testing.expectEqual(family_internet, target_mapped.family);
    try std.testing.expectEqualSlices(u8, &.{ 192, 0, 2, 7 }, target_mapped.address);
    try std.testing.expectEqualStrings("::ffff:192.0.2.7", target_mapped.tcp_host.?);
}

test "selects matching Xauthority records by family, address, number, and protocol" {
    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();

    // The first matching record wins, as in the Xauthority file's record order.
    try appendAuthorityRecord(&encoded.writer, family_wild, "ignored", "", "OTHER", "wild");
    try appendAuthorityRecord(&encoded.writer, family_local, "test-host", "09", default_authorization_protocol, "cookie");
    try appendAuthorityRecord(&encoded.writer, family_local, "test-host", "09", default_authorization_protocol, "later");

    const addresses = [_]TargetAddress{.{ .family = family_local, .address = "test-host" }};
    const selected = try findAuthorization(
        encoded.written(),
        &addresses,
        "09",
        default_authorization_protocol,
    );
    try std.testing.expectEqualStrings(default_authorization_protocol, selected.authorization.name);
    try std.testing.expectEqualStrings("cookie", selected.authorization.data);
}

test "loopback endpoints can match FamilyLocal Xauthority records without changing TCP target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const loopback = try targetFromIpAddress(allocator, std.testing.io, try IpAddress.parse("127.0.0.1", 6000));
    const local = TargetAddress{
        .family = family_local,
        .address = "test-host",
        .tcp_host = loopback.tcp_host,
    };
    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try appendAuthorityRecord(&encoded.writer, family_local, "test-host", "0", default_authorization_protocol, "local-cookie");

    const selected = try findAuthorization(encoded.written(), &.{ loopback, local }, "0", default_authorization_protocol);
    try std.testing.expectEqualStrings("local-cookie", selected.authorization.data);
    try std.testing.expectEqualStrings("127.0.0.1", selected.address.tcp_host.?);
}

test "matches IPv4 and IPv6 Xauthority address families" {
    const ipv4_address = [_]TargetAddress{.{ .family = family_internet, .address = &.{ 192, 0, 2, 7 }, .tcp_host = "192.0.2.7" }};
    const ipv6_address = [_]TargetAddress{.{ .family = family_internet6, .address = &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, .tcp_host = "::1" }};

    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try appendAuthorityRecord(&encoded.writer, family_internet, ipv4_address[0].address, "4", default_authorization_protocol, "v4");
    try appendAuthorityRecord(&encoded.writer, family_internet6, ipv6_address[0].address, "4", default_authorization_protocol, "v6");

    const selected_v4 = try findAuthorization(encoded.written(), &ipv4_address, "4", default_authorization_protocol);
    try std.testing.expectEqualStrings("v4", selected_v4.authorization.data);
    try std.testing.expectEqualStrings("192.0.2.7", selected_v4.address.tcp_host.?);

    const selected_v6 = try findAuthorization(encoded.written(), &ipv6_address, "4", default_authorization_protocol);
    try std.testing.expectEqualStrings("v6", selected_v6.authorization.data);
    try std.testing.expectEqualStrings("::1", selected_v6.address.tcp_host.?);
}

test "supports wildcard display numbers and validates trailing authority records" {
    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try appendAuthorityRecord(&encoded.writer, family_wild, "", "", default_authorization_protocol, "wildcard");

    const addresses = [_]TargetAddress{.{ .family = family_internet, .address = &.{ 127, 0, 0, 1 }, .tcp_host = "127.0.0.1" }};
    const selected = try findAuthorization(encoded.written(), &addresses, "17", default_authorization_protocol);
    try std.testing.expectEqualStrings("wildcard", selected.authorization.data);

    try std.testing.expectError(
        error.NoMatchingAuthority,
        findAuthorization(encoded.written(), &addresses, "17", "UNKNOWN"),
    );
    var exact_record = Io.Writer.Allocating.init(std.testing.allocator);
    defer exact_record.deinit();
    try appendAuthorityRecord(&exact_record.writer, family_internet, &.{ 127, 0, 0, 1 }, "17", default_authorization_protocol, "specific");

    try std.testing.expectError(
        error.NoMatchingAuthority,
        findAuthorization(exact_record.written(), &addresses, "18", default_authorization_protocol),
    );

    const other_address = [_]TargetAddress{.{ .family = family_internet, .address = &.{ 127, 0, 0, 2 }, .tcp_host = "127.0.0.2" }};
    try std.testing.expectError(
        error.NoMatchingAuthority,
        findAuthorization(exact_record.written(), &other_address, "17", default_authorization_protocol),
    );

    var malformed_after_match = Io.Writer.Allocating.init(std.testing.allocator);
    defer malformed_after_match.deinit();
    try appendAuthorityRecord(&malformed_after_match.writer, family_wild, "", "", default_authorization_protocol, "valid");
    try malformed_after_match.writer.writeAll(&.{ 0, 0, 0 });
    try std.testing.expectError(
        error.InvalidAuthorityFile,
        findAuthorization(malformed_after_match.written(), &addresses, "17", default_authorization_protocol),
    );
}
