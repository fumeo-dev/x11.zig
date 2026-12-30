//! Pure parser for X11 display names.
//!
//! Parsing does not access the environment, filesystem, DNS, or sockets. The
//! returned host slice borrows the input string and must remain valid while
//! the parsed value is used.

const std = @import("std");
const IpAddress = std.Io.net.IpAddress;

/// A validated X11 display name with numeric display and screen components.
pub const Name = struct {
    pub const Protocol = enum {
        /// An unqualified or explicitly `local` display. The resolver may try
        /// local Unix sockets before loopback TCP.
        local,

        /// An explicitly Unix-domain display. The resolver must not use TCP.
        unix,

        /// TCP without an address-family restriction.
        tcp,

        /// IPv4-only TCP.
        inet,

        /// IPv6-only TCP.
        inet6,
    };

    protocol: Protocol,
    /// Borrowed host name or IP literal. Local displays have no host.
    host: ?[]const u8,
    display_number: u16,
    screen_number: u16,

    /// Parses the X display syntax supported by x11.zig.
    ///
    /// Accepted examples include `:0`, `:0.1`, `host:0`, `tcp/host:0`,
    /// `inet/host:0`, `inet6/[::1]:0`, `unix/:0`, `unix:0`, `local/:0`, and
    /// `local:0`. Bracketed IPv6 is preferred; unbracketed IPv6 is accepted
    /// when the final numeric display suffix leaves a valid IPv6 host.
    pub fn parse(value: []const u8) ParseError!Name {
        if (value.len == 0 or std.mem.indexOfScalar(u8, value, 0) != null) {
            return error.InvalidDisplay;
        }

        var selected_protocol: ?Protocol = null;
        var address_and_display = value;

        if (std.mem.indexOfScalar(u8, value, '/')) |slash| {
            if (slash == 0 or slash + 1 == value.len or
                std.mem.indexOfScalar(u8, value[0..slash], ':') != null or
                std.mem.indexOfScalar(u8, value[slash + 1 ..], '/') != null)
            {
                return error.InvalidDisplay;
            }
            selected_protocol = try parseProtocol(value[0..slash]);
            address_and_display = value[slash + 1 ..];
        } else if (std.mem.startsWith(u8, value, "unix:")) {
            selected_protocol = .unix;
            // Keep the colon that introduces the display number.
            address_and_display = value["unix".len..];
        } else if (std.mem.startsWith(u8, value, "local:")) {
            selected_protocol = .local;
            // Keep the colon that introduces the display number.
            address_and_display = value["local".len..];
        }

        const parts = try splitAddressAndDisplay(address_and_display);
        const display_and_screen = parts.display_and_screen;
        const dot = std.mem.indexOfScalar(u8, display_and_screen, '.');
        const display_text = if (dot) |index|
            display_and_screen[0..index]
        else
            display_and_screen;
        const screen_text = if (dot) |index|
            display_and_screen[index + 1 ..]
        else
            "0";

        if (dot != null and std.mem.indexOfScalar(u8, screen_text, '.') != null) {
            return error.InvalidDisplay;
        }

        const display_number = try parseDecimal(display_text);
        const screen_number = try parseDecimal(screen_text);
        const protocol: Protocol = selected_protocol orelse if (parts.host == null) Protocol.local else Protocol.tcp;

        switch (protocol) {
            .local, .unix => {
                if (parts.host != null) return error.InvalidDisplay;
            },
            .tcp, .inet, .inet6 => {
                if (parts.host == null) return error.InvalidDisplay;
            },
        }

        return .{
            .protocol = protocol,
            .host = parts.host,
            .display_number = display_number,
            .screen_number = screen_number,
        };
    }
};

pub const ParseError = error{
    InvalidDisplay,
    UnsupportedDisplayProtocol,
};

const AddressAndDisplay = struct {
    host: ?[]const u8,
    display_and_screen: []const u8,
};

fn parseProtocol(value: []const u8) ParseError!Name.Protocol {
    if (std.mem.eql(u8, value, "local")) return .local;
    if (std.mem.eql(u8, value, "unix")) return .unix;
    if (std.mem.eql(u8, value, "tcp")) return .tcp;
    if (std.mem.eql(u8, value, "inet")) return .inet;
    if (std.mem.eql(u8, value, "inet6")) return .inet6;
    return error.UnsupportedDisplayProtocol;
}

fn splitAddressAndDisplay(value: []const u8) ParseError!AddressAndDisplay {
    if (std.mem.startsWith(u8, value, "[")) {
        const close = std.mem.indexOfScalar(u8, value, ']') orelse
            return error.InvalidDisplay;
        if (close <= 1 or close + 1 >= value.len or value[close + 1] != ':' or
            std.mem.indexOfScalar(u8, value[close + 1 ..], ']') != null)
        {
            return error.InvalidDisplay;
        }

        const host = value[1..close];
        if (!isIpv6Literal(host)) return error.InvalidDisplay;
        return .{
            .host = host,
            .display_and_screen = value[close + 2 ..],
        };
    }

    var colon: ?usize = null;
    for (value, 0..) |byte, index| {
        if (byte == ':') colon = index;
    }
    const separator = colon orelse return error.InvalidDisplay;
    const host = value[0..separator];
    if (std.mem.indexOfScalar(u8, host, '[') != null or
        std.mem.indexOfScalar(u8, host, ']') != null)
    {
        return error.InvalidDisplay;
    }
    for (host) |byte| {
        if (std.ascii.isWhitespace(byte) or std.ascii.isControl(byte)) {
            return error.InvalidDisplay;
        }
    }

    if (std.mem.indexOfScalar(u8, host, ':') != null and !isIpv6Literal(host)) {
        // A double colon in a non-IPv6 host is the unsupported DECnet form,
        // not a TCP host that should be passed to DNS resolution.
        if (std.mem.indexOf(u8, value, "::") != null) {
            return error.UnsupportedDisplayProtocol;
        }
        return error.InvalidDisplay;
    }

    return .{
        .host = if (host.len == 0) null else host,
        .display_and_screen = value[separator + 1 ..],
    };
}

fn isIpv6Literal(value: []const u8) bool {
    var address_text = value;
    if (std.mem.indexOfScalar(u8, value, '%')) |zone_separator| {
        if (zone_separator == 0 or zone_separator + 1 == value.len or
            std.mem.indexOfScalar(u8, value[zone_separator + 1 ..], '%') != null)
        {
            return false;
        }
        for (value[zone_separator + 1 ..]) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_' and
                byte != '-' and byte != '.')
            {
                return false;
            }
        }
        address_text = value[0..zone_separator];
    }

    const address = IpAddress.parse(address_text, 0) catch return false;
    return std.meta.activeTag(address) == .ip6;
}

fn parseDecimal(value: []const u8) ParseError!u16 {
    if (value.len == 0) return error.InvalidDisplay;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidDisplay;
    }
    return std.fmt.parseInt(u16, value, 10) catch error.InvalidDisplay;
}

test "parses local, hostname, protocol, and screen forms" {
    const Case = struct {
        input: []const u8,
        protocol: Name.Protocol,
        host: ?[]const u8,
        display: u16,
        screen: u16,
    };
    const cases = [_]Case{
        .{ .input = ":0", .protocol = .local, .host = null, .display = 0, .screen = 0 },
        .{ .input = ":09.02", .protocol = .local, .host = null, .display = 9, .screen = 2 },
        .{ .input = "localhost:1", .protocol = .tcp, .host = "localhost", .display = 1, .screen = 0 },
        .{ .input = "192.0.2.5:7", .protocol = .tcp, .host = "192.0.2.5", .display = 7, .screen = 0 },
        .{ .input = "tcp/example.org:3.4", .protocol = .tcp, .host = "example.org", .display = 3, .screen = 4 },
        .{ .input = "inet/example.org:0", .protocol = .inet, .host = "example.org", .display = 0, .screen = 0 },
        .{ .input = "inet6/[::1]:1", .protocol = .inet6, .host = "::1", .display = 1, .screen = 0 },
        .{ .input = "unix/:2.3", .protocol = .unix, .host = null, .display = 2, .screen = 3 },
        .{ .input = "unix:4", .protocol = .unix, .host = null, .display = 4, .screen = 0 },
        .{ .input = "local/:5", .protocol = .local, .host = null, .display = 5, .screen = 0 },
        .{ .input = "local:6", .protocol = .local, .host = null, .display = 6, .screen = 0 },
    };

    for (cases) |case| {
        const parsed = try Name.parse(case.input);
        try std.testing.expectEqual(case.protocol, parsed.protocol);
        try std.testing.expectEqual(case.display, parsed.display_number);
        try std.testing.expectEqual(case.screen, parsed.screen_number);
        if (case.host) |host| {
            try std.testing.expect(parsed.host != null);
            try std.testing.expectEqualStrings(host, parsed.host.?);
        } else {
            try std.testing.expect(parsed.host == null);
        }
    }
}

test "parses bracketed and unbracketed IPv6 including scope identifiers" {
    const bracketed = try Name.parse("tcp/[2001:db8::7]:10.2");
    try std.testing.expectEqualStrings("2001:db8::7", bracketed.host.?);
    try std.testing.expectEqual(@as(u16, 10), bracketed.display_number);
    try std.testing.expectEqual(@as(u16, 2), bracketed.screen_number);

    const unbracketed = try Name.parse("2001:db8::1:0.1");
    try std.testing.expectEqual(Name.Protocol.tcp, unbracketed.protocol);
    try std.testing.expectEqualStrings("2001:db8::1", unbracketed.host.?);
    try std.testing.expectEqual(@as(u16, 0), unbracketed.display_number);
    try std.testing.expectEqual(@as(u16, 1), unbracketed.screen_number);

    const scoped = try Name.parse("inet6/[fe80::1%wlan0]:2");
    try std.testing.expectEqualStrings("fe80::1%wlan0", scoped.host.?);
}

test "canonicalizes leading-zero display and screen numbers numerically" {
    const padded = try Name.parse(":0009.0002");
    const canonical = try Name.parse(":9.2");
    try std.testing.expectEqual(padded.display_number, canonical.display_number);
    try std.testing.expectEqual(padded.screen_number, canonical.screen_number);
}

test "accepts the complete u16 display and screen range" {
    const maximum = try Name.parse("host:65535.65535");
    try std.testing.expectEqual(std.math.maxInt(u16), maximum.display_number);
    try std.testing.expectEqual(std.math.maxInt(u16), maximum.screen_number);
}

test "rejects malformed display names and numeric values" {
    const invalid = [_][]const u8{
        "",
        ":",
        ":1.",
        ":.1",
        "host:",
        "host:1..2",
        "host:1.x",
        "host:+1",
        "host:-1",
        "host:65536",
        "host:1.65536",
        "[::1",
        "[::1]1",
        "[example.org]:1",
        "inet/:1",
        "unix/host:0",
        "tcp/:0",
        "host:1/2",
        "host:1/path:0",
        "foo:bar:0",
        "bad host:0",
        "[fe80::1%]:0",
    };

    for (invalid) |value| {
        try std.testing.expectError(error.InvalidDisplay, Name.parse(value));
    }
}

test "reports unsupported display protocols including DECnet" {
    try std.testing.expectError(error.UnsupportedDisplayProtocol, Name.parse("decnet/host:0"));
    try std.testing.expectError(error.UnsupportedDisplayProtocol, Name.parse("wayland/host:0"));
    try std.testing.expectError(error.UnsupportedDisplayProtocol, Name.parse("host::0"));
}

test "rejects embedded NUL bytes" {
    const value = [_]u8{ ':', '0', 0 };
    try std.testing.expectError(error.InvalidDisplay, Name.parse(&value));
}
