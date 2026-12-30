//! Resolves a display target into ordered, concrete transport candidates.
//!
//! Every TCP candidate contains a numeric address. The same address is used
//! both for Xauthority identity matching and for the later connection attempt.

const std = @import("std");
const Display = @import("../Display.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const Ip4Address = Io.net.Ip4Address;
const HostName = Io.net.HostName;
const UnixAddress = Io.net.UnixAddress;

const local_socket_subdirectory = ".X11-unix";

/// Xauthority address-family values carried by candidate identities.
pub const Family = enum(u16) {
    internet = 0,
    internet6 = 6,
    local = 256,
    _,
};
const default_local_directory = "/tmp";

/// An address identity used to match one concrete candidate against Xauthority.
///
/// Network identities contain the address bytes in network order. IPv4-mapped
/// IPv6 addresses are normalized to the IPv4 family and four-byte address.
pub const AddressIdentity = struct {
    family: Family,
    address: []const u8,
};

/// One ordered endpoint and all address identities that may authorize it.
pub const Candidate = struct {
    endpoint: Display.Endpoint,
    identities: []const AddressIdentity,
};

/// Owns the candidates and all endpoint/identity strings produced by resolve.
pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    candidates: []Candidate,
    display_number: u16,
    screen_number: u16,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Resolves an application target using only the supplied environment map.
///
/// `Target.environment` reads DISPLAY. `Target.name` parses the supplied name.
/// `Target.endpoint` resolves the explicit endpoint without adding fallbacks.
pub fn resolve(
    allocator: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    target: Display.Target,
) !Result {
    return switch (target) {
        .environment => blk: {
            const display_text = environ.get("DISPLAY") orelse return error.MissingDisplay;
            const name = try Display.Name.parse(display_text);
            break :blk try resolveName(allocator, io, environ, name);
        },
        .name => |display_text| blk: {
            const name = try Display.Name.parse(display_text);
            break :blk try resolveName(allocator, io, environ, name);
        },
        .endpoint => |direct| try resolveDirectEndpoint(allocator, io, direct),
    };
}

fn resolveName(
    allocator: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    name: Display.Name,
) !Result {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var candidates: std.ArrayList(Candidate) = .empty;
    const display_port: ?u16 = std.math.add(u16, name.display_number, 6000) catch null;

    switch (name.protocol) {
        .local, .unix => {
            const local_hostname = try getLocalHostname(a);
            const local_identity = AddressIdentity{
                .family = .local,
                .address = local_hostname,
            };

            const tmpdir = environ.get("TMPDIR");
            if (tmpdir) |path| {
                if (try isUsableTmpDir(io, path)) {
                    const socket_path = try buildSocketPath(a, path, name.display_number);
                    _ = try appendUnixCandidate(
                        a,
                        &candidates,
                        socket_path,
                        local_identity,
                        true,
                    );
                }
            }

            const standard_path = try buildSocketPath(
                a,
                default_local_directory,
                name.display_number,
            );
            _ = try appendUnixCandidate(
                a,
                &candidates,
                standard_path,
                local_identity,
                false,
            );

            if (name.protocol == .local) {
                if (display_port) |port| {
                    try appendLoopbackCandidates(a, io, &candidates, port, local_hostname);
                }
            }
        },
        .tcp, .inet, .inet6 => {
            const host = name.host orelse return error.InvalidDisplay;
            const port = display_port orelse return error.DisplayPortOutOfRange;
            const family: ?IpAddress.Family = switch (name.protocol) {
                .tcp => null,
                .inet => .ip4,
                .inet6 => .ip6,
                .local, .unix => unreachable,
            };
            try appendHostCandidates(a, io, &candidates, host, port, family);
        },
    }

    if (candidates.items.len == 0) return error.NoAddressReturned;
    return .{
        .arena = arena,
        .candidates = try candidates.toOwnedSlice(a),
        .display_number = name.display_number,
        .screen_number = name.screen_number,
    };
}

fn resolveDirectEndpoint(
    allocator: Allocator,
    io: Io,
    direct: Display.DirectEndpoint,
) !Result {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var candidates: std.ArrayList(Candidate) = .empty;
    switch (direct.endpoint) {
        .unix => |path| {
            const local_hostname = try getLocalHostname(a);
            const owned_path = try a.dupe(u8, path);
            _ = try appendUnixCandidate(
                a,
                &candidates,
                owned_path,
                .{ .family = .local, .address = local_hostname },
                false,
            );
        },
        .tcp => |tcp| {
            try appendHostCandidates(a, io, &candidates, tcp.host, tcp.port, null);
        },
    }

    if (candidates.items.len == 0) return error.NoAddressReturned;
    return .{
        .arena = arena,
        .candidates = try candidates.toOwnedSlice(a),
        .display_number = direct.display_number,
        .screen_number = direct.screen_number,
    };
}

fn appendUnixCandidate(
    allocator: Allocator,
    candidates: *std.ArrayList(Candidate),
    path: []const u8,
    identity: AddressIdentity,
    skip_if_too_long: bool,
) !bool {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) {
        return error.InvalidUnixPath;
    }
    _ = UnixAddress.init(path) catch {
        if (skip_if_too_long) return false;
        return error.UnixPathTooLong;
    };

    for (candidates.items) |candidate| {
        switch (candidate.endpoint) {
            .unix => |existing_path| if (std.mem.eql(u8, existing_path, path)) return false,
            .tcp => {},
        }
    }

    const owned_identity = try allocator.dupe(AddressIdentity, &.{identity});
    try candidates.append(allocator, .{
        .endpoint = .{ .unix = path },
        .identities = owned_identity,
    });
    return true;
}

fn appendLoopbackCandidates(
    allocator: Allocator,
    io: Io,
    candidates: *std.ArrayList(Candidate),
    port: u16,
    local_hostname: []const u8,
) !void {
    const ipv4 = try IpAddress.parse("127.0.0.1", port);
    const ipv6 = try IpAddress.parse("::1", port);
    try appendIpCandidate(allocator, io, candidates, ipv4, port, local_hostname);
    try appendIpCandidate(allocator, io, candidates, ipv6, port, local_hostname);
}

fn appendHostCandidates(
    allocator: Allocator,
    io: Io,
    candidates: *std.ArrayList(Candidate),
    host: []const u8,
    port: u16,
    family: ?IpAddress.Family,
) !void {
    if (host.len == 0) return error.InvalidHost;

    if (IpAddress.parse(host, port)) |address| {
        if (!familyMatches(address, family)) return error.AddressFamilyUnsupported;
        try appendIpCandidate(allocator, io, candidates, address, port, null);
        return;
    } else |_| {}

    if (std.mem.indexOfScalar(u8, host, '%') != null) {
        const address = try IpAddress.resolve(io, host, port);
        if (!familyMatches(address, family)) return error.AddressFamilyUnsupported;
        try appendIpCandidate(allocator, io, candidates, address, port, null);
        return;
    }

    const hostname = try HostName.init(host);
    var lookup_buffer: [32]HostName.LookupResult = undefined;
    var lookup_queue: Io.Queue(HostName.LookupResult) = .init(&lookup_buffer);
    try hostname.lookup(io, &lookup_queue, .{
        .port = port,
        .family = family,
    });

    var found_address = false;
    var local_hostname: ?[]const u8 = null;
    while (lookup_queue.getOne(io)) |result| {
        switch (result) {
            .address => |address| {
                const accepted = try appendResolvedAddressCandidate(
                    allocator,
                    io,
                    candidates,
                    address,
                    port,
                    family,
                    &local_hostname,
                );
                found_address = accepted or found_address;
            },
            .canonical_name => {},
        }
    } else |err| switch (err) {
        error.Closed => {},
        error.Canceled => return err,
    }

    if (!found_address) return error.NoAddressReturned;
}

/// Appends one address returned by hostname lookup when it satisfies the
/// requested family. The candidate endpoint and Xauthority identity are both
/// derived from this same address, so ordering cannot detach credentials from
/// the endpoint they authorize.
fn appendResolvedAddressCandidate(
    allocator: Allocator,
    io: Io,
    candidates: *std.ArrayList(Candidate),
    address: IpAddress,
    port: u16,
    family: ?IpAddress.Family,
    local_hostname: *?[]const u8,
) !bool {
    if (!familyMatches(address, family)) return false;

    if (isLoopbackAddress(address) and local_hostname.* == null) {
        local_hostname.* = try getLocalHostname(allocator);
    }

    try appendIpCandidate(allocator, io, candidates, address, port, local_hostname.*);
    return true;
}

fn appendIpCandidate(
    allocator: Allocator,
    io: Io,
    candidates: *std.ArrayList(Candidate),
    address: IpAddress,
    port: u16,
    local_hostname: ?[]const u8,
) !void {
    const candidate = try candidateFromIpAddress(
        allocator,
        io,
        address,
        port,
        local_hostname,
    );

    const new_tcp = switch (candidate.endpoint) {
        .tcp => |tcp| tcp,
        .unix => unreachable,
    };
    for (candidates.items) |existing| {
        switch (existing.endpoint) {
            .tcp => |tcp| {
                if (tcp.port == new_tcp.port and std.mem.eql(u8, tcp.host, new_tcp.host)) return;
            },
            .unix => {},
        }
    }
    try candidates.append(allocator, candidate);
}

fn candidateFromIpAddress(
    allocator: Allocator,
    io: Io,
    address: IpAddress,
    port: u16,
    local_hostname: ?[]const u8,
) !Candidate {
    var mapped_ipv4: ?Ip4Address = null;
    const family: Family = switch (address) {
        .ip4 => .internet,
        .ip6 => |ip6| if (Ip4Address.fromIp6(ip6)) |ip4| blk: {
            mapped_ipv4 = ip4;
            break :blk .internet;
        } else .internet6,
    };
    const address_bytes: []const u8 = switch (address) {
        .ip4 => |ip4| ip4.bytes[0..],
        .ip6 => |ip6| if (mapped_ipv4) |*ip4| ip4.bytes[0..] else ip6.bytes[0..],
    };

    var formatted: Io.Writer.Allocating = .init(allocator);
    defer formatted.deinit();
    try address.formatResolved(io, &formatted.writer);
    const with_port = formatted.written();
    const host = switch (address) {
        .ip4 => with_port[0 .. std.mem.indexOfScalar(u8, with_port, ':') orelse return error.InvalidAddress],
        .ip6 => with_port[1 .. std.mem.indexOfScalar(u8, with_port, ']') orelse return error.InvalidAddress],
    };

    var identities: [2]AddressIdentity = undefined;
    identities[0] = .{
        .family = family,
        .address = try allocator.dupe(u8, address_bytes),
    };
    var identity_count: usize = 1;
    if (isLoopbackAddress(address)) {
        const hostname = local_hostname orelse try getLocalHostname(allocator);
        identities[identity_count] = .{
            .family = .local,
            .address = hostname,
        };
        identity_count += 1;
    }

    return .{
        .endpoint = .{ .tcp = .{
            .host = try allocator.dupe(u8, host),
            .port = port,
        } },
        .identities = try allocator.dupe(AddressIdentity, identities[0..identity_count]),
    };
}

fn familyMatches(address: IpAddress, family: ?IpAddress.Family) bool {
    const required = family orelse return true;
    return std.meta.activeTag(address) == required;
}

fn isLoopbackAddress(address: IpAddress) bool {
    return switch (address) {
        .ip4 => |ip4| ip4.bytes[0] == 127,
        .ip6 => |ip6| if (Ip4Address.fromIp6(ip6)) |ip4|
            ip4.bytes[0] == 127
        else
            std.mem.eql(u8, &ip6.bytes, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }),
    };
}

fn getLocalHostname(allocator: Allocator) ![]const u8 {
    var hostname_buffer: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = try std.posix.gethostname(&hostname_buffer);
    if (hostname.len == 0) return error.InvalidLocalHostname;
    return allocator.dupe(u8, hostname);
}

fn isUsableTmpDir(io: Io, path: []const u8) !bool {
    if (!isAbsoluteDirectoryPath(path)) return false;
    const directory = Io.Dir.openDirAbsolute(io, path, .{}) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    };
    directory.close(io);
    return true;
}

fn isAbsoluteDirectoryPath(path: []const u8) bool {
    return path.len != 0 and path[0] == '/' and
        std.mem.indexOfScalar(u8, path, 0) == null;
}

fn buildSocketPath(allocator: Allocator, directory: []const u8, display_number: u16) ![]const u8 {
    if (!isAbsoluteDirectoryPath(directory)) return error.InvalidSocketDirectory;
    var end = directory.len;
    while (end > 1 and directory[end - 1] == '/') : (end -= 1) {}
    const normalized = directory[0..end];
    const separator = if (normalized.len == 1 and normalized[0] == '/') "" else "/";
    return std.fmt.allocPrint(
        allocator,
        "{s}{s}{s}/X{d}",
        .{ normalized, separator, local_socket_subdirectory, display_number },
    );
}

// Tests keep filesystem and DNS dependencies out of the parser/path helpers.
// The full resolver tests below use numeric endpoints and the test Io runtime.

test "builds TMPDIR and standard Unix socket paths in priority order" {
    const tmpdir = try buildSocketPath(std.testing.allocator, "/data/local/tmp///", 7);
    defer std.testing.allocator.free(tmpdir);
    try std.testing.expectEqualStrings("/data/local/tmp/.X11-unix/X7", tmpdir);

    const standard = try buildSocketPath(std.testing.allocator, "/tmp/", 7);
    defer std.testing.allocator.free(standard);
    try std.testing.expectEqualStrings("/tmp/.X11-unix/X7", standard);

    const root = try buildSocketPath(std.testing.allocator, "/", 7);
    defer std.testing.allocator.free(root);
    try std.testing.expectEqualStrings("/.X11-unix/X7", root);
}

test "skips relative and empty TMPDIR values" {
    try std.testing.expect(!isAbsoluteDirectoryPath(""));
    try std.testing.expect(!isAbsoluteDirectoryPath("tmp"));
    try std.testing.expect(!isAbsoluteDirectoryPath("./tmp"));
    try std.testing.expect(isAbsoluteDirectoryPath("/tmp"));
}

test "normalizes trailing slashes when comparing candidate paths" {
    const a = try buildSocketPath(std.testing.allocator, "/tmp", 9);
    defer std.testing.allocator.free(a);
    const b = try buildSocketPath(std.testing.allocator, "/tmp////", 9);
    defer std.testing.allocator.free(b);
    try std.testing.expectEqualStrings(a, b);
}

test "rejects Unix socket paths exceeding the standard library limit" {
    const long_directory = try std.testing.allocator.alloc(u8, UnixAddress.max_len);
    defer std.testing.allocator.free(long_directory);
    @memset(long_directory, 'x');
    long_directory[0] = '/';

    const path = try buildSocketPath(std.testing.allocator, long_directory, 0);
    defer std.testing.allocator.free(path);
    try std.testing.expectError(error.NameTooLong, UnixAddress.init(path));
}

test "normalizes IPv4-mapped IPv6 identities and detects loopback" {
    // Resolver candidates are arena-owned in production. Use the same ownership
    // model here so every nested identity and endpoint string is released once.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const mapped = try IpAddress.parse("::ffff:127.0.0.1", 6000);
    try std.testing.expect(isLoopbackAddress(mapped));

    const candidate = try candidateFromIpAddress(
        allocator,
        std.testing.io,
        mapped,
        6000,
        "test-host",
    );

    try std.testing.expectEqual(Family.internet, candidate.identities[0].family);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, candidate.identities[0].address);
    try std.testing.expectEqual(Family.local, candidate.identities[1].family);
    try std.testing.expectEqualStrings("test-host", candidate.identities[1].address);
    try std.testing.expectEqualStrings("::ffff:127.0.0.1", candidate.endpoint.tcp.host);
}

test "keeps each resolved address paired with its numeric endpoint and identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var candidates: std.ArrayList(Candidate) = .empty;
    // Seed the local hostname so this test remains independent of the host
    // machine's hostname configuration.
    var local_hostname: ?[]const u8 = "test-host";
    const addresses = [_]IpAddress{
        try IpAddress.parse("192.0.2.7", 6008),
        try IpAddress.parse("198.51.100.9", 6008),
        try IpAddress.parse("2001:db8::7", 6008),
        try IpAddress.parse("::ffff:203.0.113.10", 6008),
        try IpAddress.parse("127.0.0.1", 6008),
        try IpAddress.parse("::1", 6008),
    };

    for (addresses) |address| {
        try std.testing.expect(try appendResolvedAddressCandidate(
            allocator,
            std.testing.io,
            &candidates,
            address,
            6008,
            null,
            &local_hostname,
        ));
    }
    // A duplicate resolver result must not create another connect candidate.
    try std.testing.expect(try appendResolvedAddressCandidate(
        allocator,
        std.testing.io,
        &candidates,
        addresses[0],
        6008,
        null,
        &local_hostname,
    ));

    try std.testing.expectEqual(@as(usize, 6), candidates.items.len);

    try std.testing.expectEqualStrings("192.0.2.7", candidates.items[0].endpoint.tcp.host);
    try std.testing.expectEqual(Family.internet, candidates.items[0].identities[0].family);
    try std.testing.expectEqualSlices(u8, &.{ 192, 0, 2, 7 }, candidates.items[0].identities[0].address);

    try std.testing.expectEqualStrings("198.51.100.9", candidates.items[1].endpoint.tcp.host);
    try std.testing.expectEqual(Family.internet, candidates.items[1].identities[0].family);
    try std.testing.expectEqualSlices(u8, &.{ 198, 51, 100, 9 }, candidates.items[1].identities[0].address);

    try std.testing.expectEqualStrings("2001:db8::7", candidates.items[2].endpoint.tcp.host);
    try std.testing.expectEqual(Family.internet6, candidates.items[2].identities[0].family);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7 },
        candidates.items[2].identities[0].address,
    );

    try std.testing.expectEqualStrings("::ffff:203.0.113.10", candidates.items[3].endpoint.tcp.host);
    try std.testing.expectEqual(Family.internet, candidates.items[3].identities[0].family);
    try std.testing.expectEqualSlices(u8, &.{ 203, 0, 113, 10 }, candidates.items[3].identities[0].address);

    try std.testing.expectEqualStrings("127.0.0.1", candidates.items[4].endpoint.tcp.host);
    try std.testing.expectEqual(Family.internet, candidates.items[4].identities[0].family);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, candidates.items[4].identities[0].address);
    try std.testing.expectEqual(Family.local, candidates.items[4].identities[1].family);
    try std.testing.expectEqualStrings("test-host", candidates.items[4].identities[1].address);

    try std.testing.expectEqualStrings("::1", candidates.items[5].endpoint.tcp.host);
    try std.testing.expectEqual(Family.internet6, candidates.items[5].identities[0].family);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 },
        candidates.items[5].identities[0].address,
    );
    try std.testing.expectEqual(Family.local, candidates.items[5].identities[1].family);
    try std.testing.expectEqualStrings("test-host", candidates.items[5].identities[1].address);
}

test "filters resolved DNS addresses by the requested address family" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var candidates: std.ArrayList(Candidate) = .empty;
    var local_hostname: ?[]const u8 = null;
    const ipv4 = try IpAddress.parse("192.0.2.7", 6008);
    const ipv6 = try IpAddress.parse("2001:db8::7", 6008);
    const mapped_ipv6 = try IpAddress.parse("::ffff:192.0.2.7", 6008);

    try std.testing.expect(try appendResolvedAddressCandidate(
        allocator,
        std.testing.io,
        &candidates,
        ipv4,
        6008,
        .ip4,
        &local_hostname,
    ));
    const ipv6_appended = try appendResolvedAddressCandidate(
        allocator,
        std.testing.io,
        &candidates,
        ipv6,
        6008,
        .ip4,
        &local_hostname,
    );
    try std.testing.expect(!ipv6_appended);

    // An IPv4-mapped IPv6 address is still an IPv6 lookup result. Its
    // Xauthority identity is normalized later, after the family filter.
    const mapped_ipv6_appended = try appendResolvedAddressCandidate(
        allocator,
        std.testing.io,
        &candidates,
        mapped_ipv6,
        6008,
        .ip4,
        &local_hostname,
    );
    try std.testing.expect(!mapped_ipv6_appended);

    try std.testing.expectEqual(@as(usize, 1), candidates.items.len);
    try std.testing.expectEqualStrings("192.0.2.7", candidates.items[0].endpoint.tcp.host);
}

test "honors explicit IPv4 and IPv6 protocol constraints" {
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();

    try std.testing.expectError(
        error.AddressFamilyUnsupported,
        resolve(
            std.testing.allocator,
            std.testing.io,
            &environ,
            .{ .name = "inet/2001:db8::7:1" },
        ),
    );

    var result = try resolve(
        std.testing.allocator,
        std.testing.io,
        &environ,
        .{ .name = "inet6/[2001:db8::7]:1" },
    );
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.candidates.len);
    try std.testing.expectEqualStrings("2001:db8::7", result.candidates[0].endpoint.tcp.host);
    try std.testing.expectEqual(Family.internet6, result.candidates[0].identities[0].family);
    try std.testing.expectEqualSlices(u8, &.{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7 }, result.candidates[0].identities[0].address);
}

test "resolves a direct Unix endpoint without adding alternate candidates" {
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();

    var result = try resolve(
        std.testing.allocator,
        std.testing.io,
        &environ,
        .{ .endpoint = .{
            .endpoint = .{ .unix = "/tmp/.X11-unix/X4" },
            .display_number = 4,
            .screen_number = 1,
        } },
    );
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.candidates.len);
    try std.testing.expectEqualStrings("/tmp/.X11-unix/X4", result.candidates[0].endpoint.unix);
    try std.testing.expectEqual(Family.local, result.candidates[0].identities[0].family);
    try std.testing.expectEqual(@as(u16, 4), result.display_number);
    try std.testing.expectEqual(@as(u16, 1), result.screen_number);
}

test "resolves a direct numeric TCP endpoint to the exact connectable address" {
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();

    var result = try resolve(
        std.testing.allocator,
        std.testing.io,
        &environ,
        .{ .endpoint = .{
            .endpoint = .{ .tcp = .{ .host = "192.0.2.7", .port = 6004 } },
            .display_number = 4,
            .screen_number = 2,
        } },
    );
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.candidates.len);
    try std.testing.expectEqualStrings("192.0.2.7", result.candidates[0].endpoint.tcp.host);
    try std.testing.expectEqual(@as(u16, 6004), result.candidates[0].endpoint.tcp.port);
    try std.testing.expectEqual(Family.internet, result.candidates[0].identities[0].family);
    try std.testing.expectEqualSlices(u8, &.{ 192, 0, 2, 7 }, result.candidates[0].identities[0].address);
    try std.testing.expectEqual(@as(u16, 4), result.display_number);
    try std.testing.expectEqual(@as(u16, 2), result.screen_number);
}

test "resolves local display names with Unix candidates before loopback TCP" {
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("TMPDIR", "/tmp/");

    var result = try resolve(
        std.testing.allocator,
        std.testing.io,
        &environ,
        .{ .name = ":8.3" },
    );
    defer result.deinit();

    try std.testing.expectEqual(@as(u16, 8), result.display_number);
    try std.testing.expectEqual(@as(u16, 3), result.screen_number);
    try std.testing.expectEqual(@as(usize, 3), result.candidates.len);
    try std.testing.expectEqualStrings("/tmp/.X11-unix/X8", result.candidates[0].endpoint.unix);
    try std.testing.expectEqual(@as(u16, 6008), result.candidates[1].endpoint.tcp.port);
    try std.testing.expectEqualStrings("127.0.0.1", result.candidates[1].endpoint.tcp.host);
    try std.testing.expectEqualStrings("::1", result.candidates[2].endpoint.tcp.host);
}

test "explicit Unix display names do not add TCP fallback candidates" {
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();

    var result = try resolve(
        std.testing.allocator,
        std.testing.io,
        &environ,
        .{ .name = "unix/:6" },
    );
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.candidates.len);
    try std.testing.expectEqualStrings("/tmp/.X11-unix/X6", result.candidates[0].endpoint.unix);
}

test "environment target requires DISPLAY and uses its parsed screen" {
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();

    try std.testing.expectError(
        error.MissingDisplay,
        resolve(std.testing.allocator, std.testing.io, &environ, .environment),
    );

    try environ.put("DISPLAY", ":12.4");
    var result = try resolve(std.testing.allocator, std.testing.io, &environ, .environment);
    defer result.deinit();
    try std.testing.expectEqual(@as(u16, 12), result.display_number);
    try std.testing.expectEqual(@as(u16, 4), result.screen_number);
}

test "local display numbers too large for TCP retain Unix candidates" {
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();

    var result = try resolve(
        std.testing.allocator,
        std.testing.io,
        &environ,
        .{ .name = ":60000" },
    );
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.candidates.len);
    try std.testing.expectEqualStrings("/tmp/.X11-unix/X60000", result.candidates[0].endpoint.unix);
}
