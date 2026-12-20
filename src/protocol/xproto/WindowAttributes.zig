//! Optional attributes shared by CreateWindow and ChangeWindowAttributes.

const types = @import("types.zig");
const ValueList = @import("../ValueList.zig");

/// A typed set of optional X11 window attributes.
///
/// `null` means that the corresponding value-mask bit is not set. Supplying a
/// zero-valued field is different: its bit is set and its zero value is sent.
pub const WindowAttributes = struct {
    background_pixmap: ?types.Pixmap = null,
    background_pixel: ?types.Pixel = null,
    border_pixmap: ?types.Pixmap = null,
    border_pixel: ?types.Pixel = null,
    bit_gravity: ?types.BitGravity = null,
    win_gravity: ?types.WindowGravity = null,
    backing_store: ?types.BackingStore = null,
    backing_planes: ?u32 = null,
    backing_pixel: ?types.Pixel = null,
    override_redirect: ?bool = null,
    save_under: ?bool = null,
    event_mask: ?types.EventMask = null,
    do_not_propagate_mask: ?types.DeviceEventMask = null,
    colormap: ?types.Colormap = null,
    cursor: ?types.Cursor = null,

    const fields = [_]ValueList.Field{
        .{ .name = "background_pixmap", .bit = 0 },
        .{ .name = "background_pixel", .bit = 1 },
        .{ .name = "border_pixmap", .bit = 2 },
        .{ .name = "border_pixel", .bit = 3 },
        .{ .name = "bit_gravity", .bit = 4 },
        .{ .name = "win_gravity", .bit = 5 },
        .{ .name = "backing_store", .bit = 6 },
        .{ .name = "backing_planes", .bit = 7 },
        .{ .name = "backing_pixel", .bit = 8 },
        .{ .name = "override_redirect", .bit = 9 },
        .{ .name = "save_under", .bit = 10 },
        .{ .name = "event_mask", .bit = 11 },
        .{ .name = "do_not_propagate_mask", .bit = 12 },
        .{ .name = "colormap", .bit = 13 },
        .{ .name = "cursor", .bit = 14 },
    };

    /// Compile-time-specialized value-mask/value-list encoder.
    pub const Encoder = ValueList.Encoder(&fields, @This());
};
