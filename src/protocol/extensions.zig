//! Namespace for protocol declarations belonging to X11 extensions.
//!
//! Individual extension modules are exported here as they are implemented.

const std = @import("std");

test {
    std.testing.refAllDecls(@This());
}
