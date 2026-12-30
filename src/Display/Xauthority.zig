//! Loads and matches Xauthority records for concrete display candidates.
//!
//! The database owns its file bytes and parsed record storage. Credentials
//! returned by `Database.find()` borrow the database and remain valid until
//! `Database.deinit()`.

const std = @import("std");
const Resolver = @import("Resolver.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const family_wild: u16 = std.math.maxInt(u16);
const max_authority_file_size: usize = 1024 * 1024;
pub const default_authorization_protocol = "MIT-MAGIC-COOKIE-1";

/// A protocol name and data pair borrowed from the caller or a loaded database.
pub const Credential = struct {
    protocol_name: []const u8,
    protocol_data: []const u8,
};

const Record = struct {
    family: u16,
    address: []const u8,
    number: []const u8,
    protocol_name: []const u8,
    protocol_data: []const u8,
};

const AuthorityPath = struct {
    path: []const u8,
    explicitly_configured: bool,
};

/// Owns one parsed Xauthority database.
///
/// Its record fields and the credentials returned by `find()` borrow storage
/// owned by this value. Do not copy an initialized Database; call `deinit()`
/// exactly once.
pub const Database = struct {
    arena: std.heap.ArenaAllocator,
    records: []Record,

    /// Reads the configured Xauthority file, or returns null when no default
    /// authority source is configured or the default file does not exist.
    ///
    /// An explicitly configured XAUTHORITY path is never silently ignored.
    /// Its missing or unreadable file is returned as an error.
    pub fn load(
        allocator: Allocator,
        io: Io,
        environ: *const std.process.Environ.Map,
    ) !?Database {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        const authority_path = try resolveAuthorityPath(a, environ) orelse {
            arena.deinit();
            return null;
        };

        const bytes = Io.Dir.cwd().readFileAlloc(
            io,
            authority_path.path,
            a,
            .limited(max_authority_file_size + 1),
        ) catch |err| switch (err) {
            error.StreamTooLong => return error.AuthorityFileTooLarge,
            error.FileNotFound => {
                if (authority_path.explicitly_configured) return err;
                arena.deinit();
                return null;
            },
            else => return err,
        };

        if (bytes.len > max_authority_file_size) return error.AuthorityFileTooLarge;
        const records = try parseRecords(a, bytes);

        return .{
            .arena = arena,
            .records = records,
        };
    }

    /// Parses a byte slice into an owned database.
    ///
    /// The input is copied, so the returned database does not borrow `bytes`.
    /// Every record is validated before this function succeeds.
    pub fn parse(allocator: Allocator, bytes: []const u8) !Database {
        if (bytes.len > max_authority_file_size) return error.AuthorityFileTooLarge;

        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        const owned_bytes = try a.dupe(u8, bytes);
        const records = try parseRecords(a, owned_bytes);

        return .{
            .arena = arena,
            .records = records,
        };
    }

    /// Returns the first file-order credential matching this candidate.
    ///
    /// An empty record display number is a wildcard. Numeric record numbers
    /// are compared by value, so leading zeroes do not change the display.
    /// A FamilyWild record matches any candidate address identity.
    pub fn find(
        self: *const Database,
        candidate: Resolver.Candidate,
        display_number: u16,
        protocol_name: []const u8,
    ) ?Credential {
        for (self.records) |record| {
            if (!std.mem.eql(u8, record.protocol_name, protocol_name)) continue;
            if (!matchesDisplayNumber(record.number, display_number)) continue;
            if (!matchesAddress(record, candidate.identities)) continue;

            return .{
                .protocol_name = record.protocol_name,
                .protocol_data = record.protocol_data,
            };
        }
        return null;
    }

    /// Releases the database's bytes and parsed record storage.
    pub fn deinit(self: *Database) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Validates the two 16-bit lengths used by the X11 setup request.
pub fn validateCredential(credential: Credential) error{InvalidCredential}!void {
    if (credential.protocol_name.len == 0 or
        credential.protocol_name.len > std.math.maxInt(u16) or
        credential.protocol_data.len > std.math.maxInt(u16))
    {
        return error.InvalidCredential;
    }
}

fn resolveAuthorityPath(
    allocator: Allocator,
    environ: *const std.process.Environ.Map,
) !?AuthorityPath {
    if (environ.get("XAUTHORITY")) |path| {
        if (path.len == 0) return error.EmptyAuthorityPath;
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidAuthorityPath;
        return .{
            .path = path,
            .explicitly_configured = true,
        };
    }

    const home = environ.get("HOME") orelse return null;
    if (home.len == 0) return null;
    if (std.mem.indexOfScalar(u8, home, 0) != null) return error.InvalidAuthorityPath;

    const separator = if (std.mem.endsWith(u8, home, "/")) "" else "/";
    return .{
        .path = try std.fmt.allocPrint(
            allocator,
            "{s}{s}.Xauthority",
            .{ home, separator },
        ),
        .explicitly_configured = false,
    };
}

fn parseRecords(allocator: Allocator, bytes: []const u8) ![]Record {
    var records: std.ArrayList(Record) = .empty;
    var offset: usize = 0;

    // Always parse to EOF. A malformed suffix invalidates the whole database,
    // even when an earlier record would match the current display.
    while (offset < bytes.len) {
        const record = try readRecord(bytes, &offset);
        try records.append(allocator, record);
    }

    return records.toOwnedSlice(allocator);
}

fn readRecord(bytes: []const u8, offset: *usize) error{InvalidAuthorityFile}!Record {
    const family = try readU16(bytes, offset);
    const address = try readField(bytes, offset);
    const number = try readField(bytes, offset);
    const protocol_name = try readField(bytes, offset);
    const protocol_data = try readField(bytes, offset);

    return .{
        .family = family,
        .address = address,
        .number = number,
        .protocol_name = protocol_name,
        .protocol_data = protocol_data,
    };
}

fn readU16(bytes: []const u8, offset: *usize) error{InvalidAuthorityFile}!u16 {
    if (offset.* > bytes.len or bytes.len - offset.* < 2) return error.InvalidAuthorityFile;
    const value = std.mem.readInt(u16, bytes[offset.*..][0..2], .big);
    offset.* += 2;
    return value;
}

fn readField(bytes: []const u8, offset: *usize) error{InvalidAuthorityFile}![]const u8 {
    const length = try readU16(bytes, offset);
    if (offset.* > bytes.len or bytes.len - offset.* < length) return error.InvalidAuthorityFile;
    const field = bytes[offset.* .. offset.* + length];
    offset.* += length;
    return field;
}

fn matchesDisplayNumber(record_number: []const u8, display_number: u16) bool {
    if (record_number.len == 0) return true;

    for (record_number) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }

    const parsed = std.fmt.parseInt(u16, record_number, 10) catch return false;
    return parsed == display_number;
}

fn matchesAddress(record: Record, identities: []const Resolver.AddressIdentity) bool {
    if (record.family == family_wild) return true;

    for (identities) |identity| {
        if (record.family != @backingInt(identity.family)) continue;
        if (std.mem.eql(u8, record.address, identity.address)) return true;
    }

    return false;
}

fn appendRecord(
    writer: *Io.Writer,
    family: u16,
    address: []const u8,
    number: []const u8,
    protocol_name: []const u8,
    protocol_data: []const u8,
) !void {
    try writer.writeInt(u16, family, .big);
    for ([_][]const u8{ address, number, protocol_name, protocol_data }) |field| {
        try writer.writeInt(u16, @intCast(field.len), .big);
        try writer.writeAll(field);
    }
}

fn testCandidate(identities: []const Resolver.AddressIdentity) Resolver.Candidate {
    return .{
        .endpoint = .{ .tcp = .{ .host = "192.0.2.7", .port = 6000 } },
        .identities = identities,
    };
}

fn testAuthorityPath(allocator: Allocator, tmp: *const std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s}/{s}/{s}",
        .{ std.testing.TmpDir.parent_dir_path, tmp.sub_path, name },
    );
}

fn expectCredential(
    database: *const Database,
    identities: []const Resolver.AddressIdentity,
    display_number: u16,
    expected_data: []const u8,
) !void {
    const credential = database.find(
        testCandidate(identities),
        display_number,
        default_authorization_protocol,
    ) orelse return error.MissingCredential;
    try std.testing.expectEqualStrings(expected_data, credential.protocol_data);
}

test "matches FamilyLocal, IPv4, IPv6, and FamilyWild identities" {
    const local = [_]Resolver.AddressIdentity{.{
        .family = .local,
        .address = "test-host",
    }};
    const ipv4 = [_]Resolver.AddressIdentity{.{
        .family = .internet,
        .address = &.{ 192, 0, 2, 7 },
    }};
    const ipv6 = [_]Resolver.AddressIdentity{.{
        .family = .internet6,
        .address = &.{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7 },
    }};

    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();

    try appendRecord(&encoded.writer, 256, "test-host", "8", default_authorization_protocol, "local");
    try appendRecord(&encoded.writer, 0, &.{ 192, 0, 2, 7 }, "8", default_authorization_protocol, "ipv4");
    try appendRecord(
        &encoded.writer,
        6,
        &.{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7 },
        "8",
        default_authorization_protocol,
        "ipv6",
    );
    try appendRecord(&encoded.writer, family_wild, "ignored", "8", default_authorization_protocol, "wild");

    var database = try Database.parse(std.testing.allocator, encoded.written());
    defer database.deinit();

    try expectCredential(&database, &local, 8, "local");
    try expectCredential(&database, &ipv4, 8, "ipv4");
    try expectCredential(&database, &ipv6, 8, "ipv6");

    const other = [_]Resolver.AddressIdentity{.{
        .family = .internet,
        .address = &.{ 203, 0, 113, 9 },
    }};
    try expectCredential(&database, &other, 8, "wild");
}

test "uses file order and canonical numeric display matching" {
    const identities = [_]Resolver.AddressIdentity{.{
        .family = .local,
        .address = "test-host",
    }};

    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();

    // Both records match display 9; the first record wins.
    try appendRecord(&encoded.writer, 256, "test-host", "009", default_authorization_protocol, "first");
    try appendRecord(&encoded.writer, 256, "test-host", "9", default_authorization_protocol, "second");
    // An empty number is a wildcard, but it comes later in file order.
    try appendRecord(&encoded.writer, 256, "test-host", "", default_authorization_protocol, "wild-number");

    var database = try Database.parse(std.testing.allocator, encoded.written());
    defer database.deinit();

    try expectCredential(&database, &identities, 9, "first");
    try std.testing.expect(database.find(testCandidate(&identities), 10, default_authorization_protocol) != null);
}

test "requires an exact family and address for non-wildcard records" {
    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try appendRecord(&encoded.writer, 0, &.{ 192, 0, 2, 7 }, "8", default_authorization_protocol, "cookie");

    var database = try Database.parse(std.testing.allocator, encoded.written());
    defer database.deinit();

    const wrong_address = [_]Resolver.AddressIdentity{.{
        .family = .internet,
        .address = &.{ 192, 0, 2, 8 },
    }};
    const wrong_family = [_]Resolver.AddressIdentity{.{
        .family = .internet6,
        .address = &.{ 192, 0, 2, 7 },
    }};

    try std.testing.expect(database.find(testCandidate(&wrong_address), 8, default_authorization_protocol) == null);
    try std.testing.expect(database.find(testCandidate(&wrong_family), 8, default_authorization_protocol) == null);
}

test "rejects an unknown protocol name and nonnumeric display number" {
    const identities = [_]Resolver.AddressIdentity{.{
        .family = .local,
        .address = "test-host",
    }};

    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try appendRecord(&encoded.writer, 256, "test-host", "display-zero", default_authorization_protocol, "cookie");

    var database = try Database.parse(std.testing.allocator, encoded.written());
    defer database.deinit();

    try std.testing.expect(database.find(testCandidate(&identities), 0, default_authorization_protocol) == null);
    try std.testing.expect(database.find(testCandidate(&identities), 0, "UNKNOWN") == null);
}

test "parses the entire authority file and rejects every truncated record prefix" {
    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try appendRecord(&encoded.writer, 256, "host", "1", default_authorization_protocol, "cookie");

    const bytes = encoded.written();
    for (1..bytes.len) |length| {
        try std.testing.expectError(
            error.InvalidAuthorityFile,
            Database.parse(std.testing.allocator, bytes[0..length]),
        );
    }

    var malformed_suffix: Io.Writer.Allocating = .init(std.testing.allocator);
    defer malformed_suffix.deinit();
    try appendRecord(&malformed_suffix.writer, family_wild, "", "", default_authorization_protocol, "valid");
    try malformed_suffix.writer.writeAll(&.{ 0, 0, 0 });

    try std.testing.expectError(
        error.InvalidAuthorityFile,
        Database.parse(std.testing.allocator, malformed_suffix.written()),
    );
}

test "rejects oversized in-memory authority data before allocating" {
    const oversized = try std.testing.allocator.alloc(u8, max_authority_file_size + 1);
    defer std.testing.allocator.free(oversized);

    try std.testing.expectError(
        error.AuthorityFileTooLarge,
        Database.parse(std.testing.allocator, oversized),
    );
}

test "releases partial database allocations when record parsing runs out of memory" {
    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();

    // The record index grows beyond the arena's initial allocation, ensuring
    // the injected failure occurs after file bytes and some records are owned.
    for (0..4096) |_| {
        try appendRecord(
            &encoded.writer,
            family_wild,
            "host",
            "9",
            default_authorization_protocol,
            "cookie",
        );
    }

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    failing_allocator.fail_index = failing_allocator.alloc_index + 1;

    try std.testing.expectError(
        error.OutOfMemory,
        Database.parse(failing_allocator.allocator(), encoded.written()),
    );
}

test "uses XAUTHORITY before HOME and treats an absent default file as unavailable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();

    const home_path = try testAuthorityPath(std.testing.allocator, &tmp, "home");
    defer std.testing.allocator.free(home_path);
    try environ.put("HOME", home_path);

    try std.testing.expect(try Database.load(
        std.testing.allocator,
        std.testing.io,
        &environ,
    ) == null);

    try environ.put("HOME", "");
    try std.testing.expect(try Database.load(
        std.testing.allocator,
        std.testing.io,
        &environ,
    ) == null);
    try environ.put("HOME", home_path);

    const explicit_path = try testAuthorityPath(std.testing.allocator, &tmp, "explicit");
    defer std.testing.allocator.free(explicit_path);
    try environ.put("XAUTHORITY", explicit_path);

    try std.testing.expectError(
        error.FileNotFound,
        Database.load(std.testing.allocator, std.testing.io, &environ),
    );

    try environ.put("XAUTHORITY", "");
    try std.testing.expectError(
        error.EmptyAuthorityPath,
        Database.load(std.testing.allocator, std.testing.io, &environ),
    );
}

test "returns a permission error for an explicitly configured unreadable authority file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try appendRecord(&encoded.writer, family_wild, "", "3", default_authorization_protocol, "cookie");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "unreadable",
        .data = encoded.written(),
    });

    const path = try testAuthorityPath(std.testing.allocator, &tmp, "unreadable");
    defer std.testing.allocator.free(path);

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("XAUTHORITY", path);

    try tmp.dir.setFilePermissions(
        std.testing.io,
        "unreadable",
        .fromMode(0),
        .{},
    );
    defer tmp.dir.setFilePermissions(
        std.testing.io,
        "unreadable",
        .fromMode(0o600),
        .{},
    ) catch {};

    const maybe_database = Database.load(
        std.testing.allocator,
        std.testing.io,
        &environ,
    ) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return,
        else => return err,
    };

    // A privileged test runner can read a mode-000 file. In that environment
    // this test cannot establish the intended permission failure, so report a
    // skip rather than claiming that unreadable-file handling was exercised.
    if (maybe_database) |loaded| {
        var database = loaded;
        database.deinit();
        return error.SkipZigTest;
    }
    return error.ExpectedUnreadableAuthorityFile;
}

test "loads an explicitly selected authority file and owns its records" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try appendRecord(&encoded.writer, 256, "test-host", "3", default_authorization_protocol, "cookie-data");

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "authority",
        .data = encoded.written(),
    });

    const path = try testAuthorityPath(std.testing.allocator, &tmp, "authority");
    defer std.testing.allocator.free(path);

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("XAUTHORITY", path);

    var database = (try Database.load(
        std.testing.allocator,
        std.testing.io,
        &environ,
    )) orelse return error.MissingDatabase;
    defer database.deinit();

    const identities = [_]Resolver.AddressIdentity{.{
        .family = .local,
        .address = "test-host",
    }};
    try expectCredential(&database, &identities, 3, "cookie-data");
}

test "loads the default HOME authority file when XAUTHORITY is absent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try appendRecord(&encoded.writer, 256, "test-host", "4", default_authorization_protocol, "home-cookie");

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".Xauthority",
        .data = encoded.written(),
    });

    const home_path = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}/{s}",
        .{ std.testing.TmpDir.parent_dir_path, tmp.sub_path },
    );
    defer std.testing.allocator.free(home_path);

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("HOME", home_path);

    var database = (try Database.load(
        std.testing.allocator,
        std.testing.io,
        &environ,
    )) orelse return error.MissingDatabase;
    defer database.deinit();

    const identities = [_]Resolver.AddressIdentity{.{
        .family = .local,
        .address = "test-host",
    }};
    try expectCredential(&database, &identities, 4, "home-cookie");
}

test "accepts an authority file exactly one mebibyte long" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const max_field_length: usize = std.math.maxInt(u16);
    const full_field = try std.testing.allocator.alloc(u8, max_field_length);
    defer std.testing.allocator.free(full_field);
    @memset(full_field, 'x');

    const final_data = try std.testing.allocator.alloc(u8, max_field_length - 24);
    defer std.testing.allocator.free(final_data);
    @memset(final_data, 'x');

    var encoded: Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();

    for (0..3) |_| {
        try appendRecord(
            &encoded.writer,
            family_wild,
            full_field,
            full_field,
            full_field,
            full_field,
        );
    }
    try appendRecord(
        &encoded.writer,
        family_wild,
        full_field,
        full_field,
        full_field,
        final_data,
    );
    try std.testing.expectEqual(max_authority_file_size, encoded.written().len);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "maximum",
        .data = encoded.written(),
    });

    const path = try testAuthorityPath(std.testing.allocator, &tmp, "maximum");
    defer std.testing.allocator.free(path);

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("XAUTHORITY", path);

    var database = (try Database.load(
        std.testing.allocator,
        std.testing.io,
        &environ,
    )) orelse return error.MissingDatabase;
    defer database.deinit();
    try std.testing.expectEqual(@as(usize, 4), database.records.len);
}

test "rejects authority files larger than one mebibyte" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const oversized = try std.testing.allocator.alloc(u8, max_authority_file_size + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 0);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "oversized",
        .data = oversized,
    });

    const path = try testAuthorityPath(std.testing.allocator, &tmp, "oversized");
    defer std.testing.allocator.free(path);

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("XAUTHORITY", path);

    try std.testing.expectError(
        error.AuthorityFileTooLarge,
        Database.load(std.testing.allocator, std.testing.io, &environ),
    );
}

test "validates authorization protocol and data lengths" {
    try validateCredential(.{
        .protocol_name = default_authorization_protocol,
        .protocol_data = "",
    });

    try std.testing.expectError(
        error.InvalidCredential,
        validateCredential(.{
            .protocol_name = "",
            .protocol_data = "",
        }),
    );

    const too_long = try std.testing.allocator.alloc(u8, @as(usize, std.math.maxInt(u16)) + 1);
    defer std.testing.allocator.free(too_long);
    @memset(too_long, 'x');

    try std.testing.expectError(
        error.InvalidCredential,
        validateCredential(.{
            .protocol_name = default_authorization_protocol,
            .protocol_data = too_long,
        }),
    );
}
