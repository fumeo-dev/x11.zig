//! Flat exports for core X11 protocol declarations.
//!
//! Requests, events, reusable types, and XID types are intentionally exposed
//! from this single namespace.

pub const Window = @import("xproto/types.zig").Window;
pub const Drawable = @import("xproto/types.zig").Drawable;
pub const Pixmap = @import("xproto/types.zig").Pixmap;
pub const Rectangle = @import("xproto/types.zig").Rectangle;

pub const GetInputFocus = @import("xproto/requests/GetInputFocus.zig").GetInputFocus;
pub const GetGeometry = @import("xproto/requests/GetGeometry.zig").GetGeometry;
pub const MapWindow = @import("xproto/requests/MapWindow.zig").MapWindow;
pub const CreateWindow = @import("xproto/requests/CreateWindow.zig").CreateWindow;

pub const Expose = @import("xproto/events/Expose.zig").Expose;
pub const KeyPress = @import("xproto/events/KeyPress.zig").KeyPress;

comptime {
    if (!@hasDecl(Expose, "decode")) {
        @compileError("Expose must be exported as an event type");
    }
    if (!@hasDecl(KeyPress, "decode")) {
        @compileError("KeyPress must be exported as an event type");
    }
}

test {
    @import("std").testing.refAllDecls(@This());
}
