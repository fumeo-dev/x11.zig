//! A modern Zig-native X11 client library.

pub const Client = @import("Client.zig");
pub const Connection = @import("Connection.zig");
pub const Display = @import("Display.zig").Display;
pub const DisplayDiscovery = @import("DisplayDiscovery.zig");
pub const Handshake = @import("Handshake.zig");
pub const protocol = @import("protocol.zig");

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(@import("protocol/generated/xproto.zig"));
}
