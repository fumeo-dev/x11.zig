//! Core X11 scalar and reusable data types.

/// X11 window resource identifier.
pub const Window = u32;

/// X11 drawable resource identifier.
pub const Drawable = u32;

/// X11 pixmap resource identifier.
pub const Pixmap = u32;

/// X11 rectangle coordinates and dimensions.
pub const Rectangle = struct {
    x: i16,
    y: i16,
    width: u16,
    height: u16,
};
