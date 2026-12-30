//! Describes a concrete endpoint for reaching an X server.
pub const Endpoint = union(enum) {
    /// A filesystem Unix-domain socket path.
    unix: []const u8,

    /// A TCP host and port.
    tcp: Tcp,

    pub const Tcp = struct {
        /// The host to connect to. Resolver-produced endpoints should use a
        /// numeric address so connection and authorization identity agree.
        host: []const u8,

        /// The destination TCP port.
        port: u16,
    };
};
