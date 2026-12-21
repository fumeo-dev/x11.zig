//! Flat exports for core X11 protocol declarations.
//!
//! Requests, events, reusable types, and XID types are intentionally exposed
//! from this single namespace.

const generated = @import("generated/xproto.zig");
const types = @import("xproto/types.zig");

pub const ErrorCode = types.ErrorCode;
pub const ModifierState = types.ModifierState;
pub const Window = types.Window;
pub const Drawable = types.Drawable;
pub const Pixmap = types.Pixmap;
pub const Pixel = types.Pixel;
pub const Colormap = types.Colormap;
pub const Cursor = types.Cursor;
pub const EventMask = types.EventMask;
pub const DeviceEventMask = types.DeviceEventMask;
pub const BitGravity = types.BitGravity;
pub const WindowGravity = types.WindowGravity;
pub const BackingStore = types.BackingStore;
pub const Rectangle = types.Rectangle;
pub const WindowAttributes = @import("xproto/WindowAttributes.zig").WindowAttributes;

pub const GetInputFocus = @import("xproto/requests/GetInputFocus.zig").GetInputFocus;
pub const GetGeometry = @import("xproto/requests/GetGeometry.zig").GetGeometry;
pub const MapWindow = @import("xproto/requests/MapWindow.zig").MapWindow;
pub const CreateWindow = @import("xproto/requests/CreateWindow.zig").CreateWindow;
pub const ChangeWindowAttributes = @import("xproto/requests/ChangeWindowAttributes.zig").ChangeWindowAttributes;
pub const QueryExtension = @import("xproto/requests/QueryExtension.zig").QueryExtension;
pub const QueryTree = generated.QueryTree;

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
