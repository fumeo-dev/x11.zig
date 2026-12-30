const std = @import("std");
const builtin = @import("builtin");
const x11 = @import("x11");

const warmup_samples = 3;
const measured_samples = 21;
const batch_size = 256;
const MapWindowCookie = x11.Client.Cookie(x11.protocol.xproto.MapWindow);

pub fn main(init: std.process.Init) !void {
    var client = try openClient(init);
    defer client.close();

    const root = client.defaultScreen().root;

    std.debug.print(
        \\X11 request-submission benchmark
        \\Zig version: {s}
        \\Build mode: {s}
        \\Target: {s}-{s}
        \\Warmups: {d}
        \\Measured samples: {d}
        \\Requests per sample: {d}
        \\
        \\Measured paths:
        \\  Encoding + temporary Writer.Allocating
        \\  Client.send only (discard outside timed region)
        \\  Client.discard only (send outside timed region)
        \\  Client.send + Client.discard
        \\Flush and GetInputFocus synchronization are outside timed regions.
        \\
    , .{
        builtin.zig_version_string,
        @tagName(builtin.mode),
        @tagName(builtin.cpu.arch),
        @tagName(builtin.os.tag),
        warmup_samples,
        measured_samples,
        batch_size,
    });

    if (client.setup.vendor) |vendor| {
        std.debug.print("X server vendor: {s}\n", .{vendor});
    }
    if (client.setup.release_number) |release| {
        std.debug.print("X server release: {d}\n", .{release});
    }

    for (0..warmup_samples) |_| {
        _ = try measureEncodingBatch(init.io, init.gpa, root);
        _ = try measureSendBatch(&client, init.io, root);
        _ = try measureDiscardBatch(&client, init.io, root);
        _ = try measureSubmissionBatch(&client, init.io, root);
    }

    var encoding_samples: [measured_samples]u64 = undefined;
    var send_samples: [measured_samples]u64 = undefined;
    var discard_samples: [measured_samples]u64 = undefined;
    var submission_samples: [measured_samples]u64 = undefined;

    for (0..measured_samples) |index| {
        encoding_samples[index] = try measureEncodingBatch(
            init.io,
            init.gpa,
            root,
        );
        send_samples[index] = try measureSendBatch(&client, init.io, root);
        discard_samples[index] = try measureDiscardBatch(&client, init.io, root);
        submission_samples[index] = try measureSubmissionBatch(
            &client,
            init.io,
            root,
        );
    }

    printStats(
        "Encoding + temporary Writer.Allocating",
        &encoding_samples,
    );
    printStats("Client.send only", &send_samples);
    printStats("Client.discard only", &discard_samples);
    printStats(
        "Client.send + Client.discard",
        &submission_samples,
    );
}

fn openClient(init: std.process.Init) !x11.Client {
    if (init.environ_map.get("X11_SOCKET")) |socket_path| {
        const client = x11.Client.open(
            init.gpa,
            init.io,
            .{
                .display = try explicitUnixDisplayTarget(init, socket_path),
                .environ_map = &init.environ_map,
            },
        ) catch |err| {
            std.debug.print(
                "Could not connect to X11_SOCKET={s}: {s}\n",
                .{ socket_path, @errorName(err) },
            );
            return err;
        };
        std.debug.print("Using X11 socket: {s}\n", .{socket_path});
        return client;
    }

    // Termux:X11 uses the display number from DISPLAY and places its socket
    // under TMPDIR. PREFIX/tmp is a fallback for shells where TMPDIR differs
    // from the directory used to start the X server.
    const display = init.environ_map.get("DISPLAY") orelse ":0";
    const display_number = try getDisplayNumber(display);
    var tried_any = false;

    if (init.environ_map.get("TMPDIR")) |tmpdir| {
        const socket_path = try std.fmt.allocPrint(
            init.gpa,
            "{s}/.X11-unix/X{s}",
            .{ tmpdir, display_number },
        );
        defer init.gpa.free(socket_path);

        if (try openAt(init, socket_path)) |client| {
            std.debug.print("Using X11 socket: {s}\n", .{socket_path});
            return client;
        }
        tried_any = true;
    }

    if (init.environ_map.get("PREFIX")) |prefix| {
        const prefix_tmp = try std.fmt.allocPrint(init.gpa, "{s}/tmp", .{prefix});
        defer init.gpa.free(prefix_tmp);

        const tmpdir = init.environ_map.get("TMPDIR");
        if (tmpdir == null or !std.mem.eql(u8, tmpdir.?, prefix_tmp)) {
            const socket_path = try std.fmt.allocPrint(
                init.gpa,
                "{s}/.X11-unix/X{s}",
                .{ prefix_tmp, display_number },
            );
            defer init.gpa.free(socket_path);

            if (try openAt(init, socket_path)) |client| {
                std.debug.print("Using X11 socket: {s}\n", .{socket_path});
                return client;
            }
            tried_any = true;
        }
    }

    // Standard Linux fallback. On Termux this is normally absent, but trying
    // it last keeps the standalone benchmark useful outside Android as well.
    const standard_path = try std.fmt.allocPrint(
        init.gpa,
        "/tmp/.X11-unix/X{s}",
        .{display_number},
    );
    defer init.gpa.free(standard_path);

    const tmpdir = init.environ_map.get("TMPDIR");
    const prefix = init.environ_map.get("PREFIX");
    const prefix_tmp = if (prefix) |value|
        try std.fmt.allocPrint(init.gpa, "{s}/tmp", .{value})
    else
        null;
    defer {
        if (prefix_tmp) |path| init.gpa.free(path);
    }
    const standard_is_duplicate =
        (tmpdir != null and std.mem.eql(u8, tmpdir.?, "/tmp")) or
        (prefix_tmp != null and std.mem.eql(u8, prefix_tmp.?, "/tmp"));
    if (!standard_is_duplicate) {
        if (try openAt(init, standard_path)) |client| {
            std.debug.print("Using X11 socket: {s}\n", .{standard_path});
            return client;
        }
        tried_any = true;
    }

    std.debug.print(
        "No X11 socket found for DISPLAY={s}. Tried TMPDIR, PREFIX/tmp, and /tmp.\n",
        .{display},
    );
    if (!tried_any) {
        std.debug.print(
            "Set X11_SOCKET to the exact socket path, or ensure Termux:X11 is running.\n",
            .{},
        );
    } else {
        std.debug.print(
            "Set X11_SOCKET to the exact socket path, or start Termux:X11 with the same TMPDIR.\n",
            .{},
        );
    }
    return error.X11SocketNotFound;
}

fn explicitUnixDisplayTarget(
    init: std.process.Init,
    socket_path: []const u8,
) !x11.Display.Target {
    // Retain DISPLAY's display/screen identity for Xauthority lookup and
    // Client.defaultScreen(), even when the transport path is overridden.
    const display_text = init.environ_map.get("DISPLAY") orelse ":0";
    const name = try x11.Display.Name.parse(display_text);
    return .{
        .endpoint = .{
            .endpoint = .{ .unix = socket_path },
            .display_number = name.display_number,
            .screen_number = name.screen_number,
        },
    };
}

fn openAt(init: std.process.Init, socket_path: []const u8) !?x11.Client {
    return x11.Client.open(
        init.gpa,
        init.io,
        .{
            .display = try explicitUnixDisplayTarget(init, socket_path),
            .environ_map = &init.environ_map,
        },
    ) catch |err| {
        std.debug.print(
            "X11 socket unavailable at {s}: {s}\n",
            .{ socket_path, @errorName(err) },
        );
        if (err == error.FileNotFound or err == error.ConnectionRefused) {
            return null;
        }
        return err;
    };
}

fn getDisplayNumber(display: []const u8) ![]const u8 {
    const colon = std.mem.lastIndexOfScalar(u8, display, ':') orelse
        return error.InvalidDisplay;
    const suffix = display[colon + 1 ..];
    const dot = std.mem.indexOfScalar(u8, suffix, '.') orelse suffix.len;
    const number = suffix[0..dot];
    _ = std.fmt.parseInt(u16, number, 10) catch return error.InvalidDisplay;
    return number;
}

fn measureEncodingBatch(
    io: std.Io,
    allocator: std.mem.Allocator,
    root: x11.protocol.xproto.Window,
) !u64 {
    const start = std.Io.Clock.awake.now(io);

    for (0..batch_size) |_| {
        var encoded = std.Io.Writer.Allocating.init(allocator);
        defer encoded.deinit();

        try x11.protocol.xproto.MapWindow.encode(
            .{ .window = root },
            &encoded.writer,
            .native,
        );

        if (encoded.written().len != 8) return error.InvalidEncodedRequest;
    }

    const end = std.Io.Clock.awake.now(io);
    return elapsedNanoseconds(start, end);
}

fn measureSendBatch(
    client: *x11.Client,
    io: std.Io,
    root: x11.protocol.xproto.Window,
) !u64 {
    var cookies: [batch_size]MapWindowCookie = undefined;
    const start = std.Io.Clock.awake.now(io);

    for (0..batch_size) |index| {
        cookies[index] = try client.send(x11.protocol.xproto.MapWindow{
            .window = root,
        });
    }

    const end = std.Io.Clock.awake.now(io);

    // Keep discard and server synchronization outside the send-only timer.
    for (cookies) |cookie| try client.discard(cookie);
    try synchronize(client);
    return elapsedNanoseconds(start, end);
}

fn measureDiscardBatch(
    client: *x11.Client,
    io: std.Io,
    root: x11.protocol.xproto.Window,
) !u64 {
    var cookies: [batch_size]MapWindowCookie = undefined;

    // Prepare outstanding requests before starting the discard-only timer.
    for (0..batch_size) |index| {
        cookies[index] = try client.send(x11.protocol.xproto.MapWindow{
            .window = root,
        });
    }

    const start = std.Io.Clock.awake.now(io);
    for (cookies) |cookie| try client.discard(cookie);
    const end = std.Io.Clock.awake.now(io);

    try synchronize(client);
    return elapsedNanoseconds(start, end);
}

fn measureSubmissionBatch(
    client: *x11.Client,
    io: std.Io,
    root: x11.protocol.xproto.Window,
) !u64 {
    const start = std.Io.Clock.awake.now(io);

    for (0..batch_size) |_| {
        const cookie = try client.send(x11.protocol.xproto.MapWindow{
            .window = root,
        });
        try client.discard(cookie);
    }

    const end = std.Io.Clock.awake.now(io);

    // Keep network flushing and server progress outside the measured interval.
    try synchronize(client);
    return elapsedNanoseconds(start, end);
}

fn synchronize(client: *x11.Client) !void {
    const cookie = try client.send(x11.protocol.xproto.GetInputFocus{});
    try client.flush();

    var response = try client.wait(cookie);
    defer response.deinit();

    switch (response.result) {
        .reply => {},
        .x11_error => return error.SynchronizationFailed,
    }
}

fn elapsedNanoseconds(
    start: std.Io.Timestamp,
    end: std.Io.Timestamp,
) u64 {
    return @intCast(start.durationTo(end).nanoseconds);
}

fn printStats(label: []const u8, samples: *[measured_samples]u64) void {
    sortAscending(samples);

    const operations: f64 = @floatFromInt(batch_size);
    const minimum = @as(f64, @floatFromInt(samples[0])) / operations;
    const median = @as(f64, @floatFromInt(samples[measured_samples / 2])) / operations;
    const maximum = @as(f64, @floatFromInt(samples[measured_samples - 1])) / operations;

    std.debug.print(
        "{s}: min {d:.2} ns/request, median {d:.2} ns/request, max {d:.2} ns/request\n",
        .{ label, minimum, median, maximum },
    );
}

fn sortAscending(values: *[measured_samples]u64) void {
    for (0..measured_samples) |index| {
        const value = values.*[index];
        var insertion_index = index;

        while (insertion_index > 0 and values.*[insertion_index - 1] > value) {
            values.*[insertion_index] = values.*[insertion_index - 1];
            insertion_index -= 1;
        }

        values.*[insertion_index] = value;
    }
}
