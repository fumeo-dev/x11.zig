const std = @import("std");
const x11 = @import("x11");

const IntegrationAuthorization = struct {
    authorization: x11.Client.Authorization,
    owned_data: ?[]u8 = null,
    expect_handshake_failure: bool = false,

    fn deinit(self: *IntegrationAuthorization, allocator: std.mem.Allocator) void {
        if (self.owned_data) |data| allocator.free(data);
        self.owned_data = null;
    }
};

pub fn main(init: std.process.Init) !void {
    if (init.environ_map.get("X11_ZIG_INTEGRATION_AUTHORIZATION")) |mode| {
        if (std.mem.eql(u8, mode, "cleanup-invalid-screen")) {
            try verifyOpenFailureCleanup(
                init,
                .{ .name = ":99.1" },
                .none,
                error.InvalidScreenNumber,
                32,
            );
            return;
        }
    }

    var integration_auth = try integrationAuthorization(init.gpa, init.environ_map);
    defer integration_auth.deinit(init.gpa);

    if (integration_auth.expect_handshake_failure) {
        try verifyOpenFailureCleanup(
            init,
            .environment,
            integration_auth.authorization,
            error.HandshakeFailed,
            1,
        );
        return;
    }

    var client = try x11.Client.open(init.gpa, init.io, .{
        .environ_map = init.environ_map,
        .authorization = integration_auth.authorization,
    });
    defer client.close();

    const root = client.defaultScreen().root;

    const geometry_cookie = try client.send(x11.protocol.xproto.GetGeometry{
        .drawable = root,
    });
    const focus_cookie = try client.send(x11.protocol.xproto.GetInputFocus{});

    try client.flush();

    // Wait in reverse order to exercise sequence association over a real stream.
    var focus = try client.wait(focus_cookie);
    defer focus.deinit();
    if (focus.result != .reply) return error.GetInputFocusFailed;

    var geometry = try client.wait(geometry_cookie);
    defer geometry.deinit();
    if (geometry.result != .reply) return error.GetGeometryFailed;
    if (geometry.result.reply.width == 0 or geometry.result.reply.height == 0) {
        return error.InvalidRootGeometry;
    }

    // Resource IDs share one Client-owned sequence across all resource types.
    const window = try client.allocateResourceId();

    // Create an unmapped window and select Exposure events on it.
    const create_cookie = try client.send(x11.protocol.xproto.CreateWindow{
        .window = window,
        .parent = root,
        .width = 64,
        .height = 48,
        .attributes = .{
            .event_mask = x11.protocol.xproto.CreateWindow.exposure_mask,
        },
    });
    var created = try client.wait(create_cookie);
    defer created.deinit();
    if (created.result != .success) return error.CreateWindowFailed;

    const tree_cookie = try client.send(x11.protocol.xproto.QueryTree{
        .window = window,
    });
    var tree = try client.wait(tree_cookie);
    defer tree.deinit();
    if (tree.result != .reply) return error.QueryTreeFailed;
    if (tree.result.reply.root != root) return error.QueryTreeRootMismatch;
    if (tree.result.reply.parent != root) return error.QueryTreeParentMismatch;
    if (tree.result.reply.children.len != 0) return error.QueryTreeUnexpectedChildren;

    // Mapping the new window must produce a real Expose event.
    const map_cookie = try client.send(x11.protocol.xproto.MapWindow{
        .window = window,
    });
    try client.flush();

    var event = try client.waitEvent();
    defer event.deinit();

    const expose = try x11.protocol.xproto.Expose.decode(
        init.gpa,
        event.bytes,
        event.byte_order,
    );
    if (expose.window != window) return error.UnexpectedExposeWindow;
    if (expose.width == 0 or expose.height == 0) return error.InvalidExposeRegion;

    // The event is delivered while the no-reply MapWindow request is pending.
    // A subsequent wait verifies its completion through the sync barrier.
    var mapped = try client.wait(map_cookie);
    defer mapped.deinit();
    if (mapped.result != .success) return error.MapWindowFailed;
}

/// Repeats a failing Client.open() path while checking both allocator-owned
/// memory and process file descriptors. This covers cleanup after a successful
/// handshake (invalid screen) and after the server rejects authorization.
fn verifyOpenFailureCleanup(
    init: std.process.Init,
    display: x11.Display.Target,
    authorization: x11.Client.Authorization,
    expected_error: anyerror,
    attempts: usize,
) !void {
    const descriptors_before = try countOpenFileDescriptors(init.io);

    var safe_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const allocator = safe_allocator.allocator();
    var unexpected_error: ?anyerror = null;

    for (0..attempts) |_| {
        const client = x11.Client.open(allocator, init.io, .{
            .display = display,
            .environ_map = init.environ_map,
            .authorization = authorization,
        }) catch |err| {
            if (err != expected_error) {
                unexpected_error = err;
                break;
            }
            continue;
        };

        var opened_client = client;
        opened_client.close();
        unexpected_error = error.ExpectedClientOpenFailure;
        break;
    }

    const leaked_allocations = safe_allocator.deinit();
    if (leaked_allocations != 0) return error.ClientOpenFailureLeakedAllocations;

    const descriptors_after = try countOpenFileDescriptors(init.io);
    if (descriptors_after != descriptors_before) {
        return error.ClientOpenFailureLeakedFileDescriptors;
    }

    if (unexpected_error) |err| return err;
}

fn countOpenFileDescriptors(io: std.Io) !usize {
    var directory = try std.Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
    defer directory.close(io);

    var iterator = directory.iterateAssumeFirstIteration();
    var count: usize = 0;
    while (try iterator.next(io)) |_| count += 1;
    return count;
}

fn integrationAuthorization(
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
) !IntegrationAuthorization {
    const value = environ.get("X11_ZIG_INTEGRATION_AUTHORIZATION") orelse
        return .{ .authorization = .automatic };

    if (std.mem.eql(u8, value, "automatic")) {
        return .{ .authorization = .automatic };
    }
    if (std.mem.eql(u8, value, "required")) {
        return .{ .authorization = .required };
    }
    if (std.mem.eql(u8, value, "none")) {
        return .{ .authorization = .none };
    }
    if (std.mem.eql(u8, value, "reject-automatic")) {
        return .{
            .authorization = .automatic,
            .expect_handshake_failure = true,
        };
    }
    if (std.mem.eql(u8, value, "explicit") or
        std.mem.eql(u8, value, "reject-explicit"))
    {
        const cookie_hex = environ.get("X11_ZIG_INTEGRATION_COOKIE_HEX") orelse
            return error.InvalidIntegrationAuthorization;
        const cookie = try decodeCookieHex(allocator, cookie_hex);
        return .{
            .authorization = .{
                .explicit = .{
                    .protocol_name = "MIT-MAGIC-COOKIE-1",
                    .protocol_data = cookie,
                },
            },
            .owned_data = cookie,
            .expect_handshake_failure = std.mem.eql(u8, value, "reject-explicit"),
        };
    }

    return error.InvalidIntegrationAuthorization;
}

fn decodeCookieHex(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    // MIT-MAGIC-COOKIE-1 uses a 128-bit cookie in this integration fixture.
    if (text.len != 32) return error.InvalidIntegrationAuthorization;

    const bytes = try allocator.alloc(u8, 16);
    errdefer allocator.free(bytes);

    for (bytes, 0..) |*byte, index| {
        const high = hexNibble(text[index * 2]) orelse
            return error.InvalidIntegrationAuthorization;
        const low = hexNibble(text[index * 2 + 1]) orelse
            return error.InvalidIntegrationAuthorization;
        byte.* = (high << 4) | low;
    }

    return bytes;
}

fn hexNibble(value: u8) ?u8 {
    return switch (value) {
        '0'...'9' => value - '0',
        'a'...'f' => value - 'a' + 10,
        'A'...'F' => value - 'A' + 10,
        else => null,
    };
}
