//! Core X11 scalar and reusable data types.

/// X11 window resource identifier.
pub const Window = u32;

/// X11 drawable resource identifier.
pub const Drawable = u32;

/// X11 pixmap resource identifier.
pub const Pixmap = u32;

/// X11 pixel value.
pub const Pixel = u32;

/// X11 colormap resource identifier.
pub const Colormap = u32;

/// X11 cursor resource identifier.
pub const Cursor = u32;

/// X11 event selection mask.
pub const EventMask = u32;

/// X11 do-not-propagate device event mask.
pub const DeviceEventMask = u32;

/// X11 bit gravity values.
pub const BitGravity = enum(u32) {
    forget = 0,
    north_west = 1,
    north = 2,
    north_east = 3,
    west = 4,
    center = 5,
    east = 6,
    south_west = 7,
    south = 8,
    south_east = 9,
    static_gravity = 10,
};

/// X11 window gravity values.
pub const WindowGravity = enum(u32) {
    unmap = 0,
    north_west = 1,
    north = 2,
    north_east = 3,
    west = 4,
    center = 5,
    east = 6,
    south_west = 7,
    south = 8,
    south_east = 9,
    static_gravity = 10,
};

/// X11 backing-store policy.
pub const BackingStore = enum(u32) {
    not_useful = 0,
    when_mapped = 1,
    always = 2,
};

/// X11 rectangle coordinates and dimensions.
pub const Rectangle = struct {
    x: i16,
    y: i16,
    width: u16,
    height: u16,
};
