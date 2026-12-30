//! Public display targets, parsed display names, and concrete endpoints.

pub const Endpoint = @import("Display/Endpoint.zig").Endpoint;
/// TCP address metadata used by `Endpoint.tcp`.
pub const Tcp = Endpoint.Tcp;
pub const Name = @import("Display/Name.zig").Name;

/// Describes what the application asks Client.open() to connect to.
pub const Target = union(enum) {
    /// Read DISPLAY from the supplied environment map.
    environment,

    /// Parse this X11 display name.
    name: []const u8,

    /// Connect to this explicit endpoint and use its display/screen metadata.
    endpoint: DirectEndpoint,
};

/// An explicit endpoint together with Xauthority and default-screen metadata.
pub const DirectEndpoint = struct {
    endpoint: Endpoint,
    display_number: u16 = 0,
    screen_number: u16 = 0,
};
