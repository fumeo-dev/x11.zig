//! Core X11 scalar and reusable data types.

/// Known core X11 error codes.
///
/// This is non-exhaustive so unknown core or extension error codes retain
/// their original wire value when converted with `@enumFromInt`.
pub const ErrorCode = enum(u8) {
    bad_request = 1,
    bad_value = 2,
    bad_window = 3,
    bad_pixmap = 4,
    bad_atom = 5,
    bad_cursor = 6,
    bad_font = 7,
    bad_match = 8,
    bad_drawable = 9,
    bad_access = 10,
    bad_alloc = 11,
    bad_color = 12,
    bad_gc = 13,
    bad_id_choice = 14,
    bad_name = 15,
    bad_length = 16,
    bad_implementation = 17,
    _,
};

/// Modifier and button state carried by core key events.
///
/// `reserved` retains three unused high bits. The protocol requires them to
/// be zero, but preserving received values avoids discarding information.
pub const ModifierState = packed struct(u16) {
    shift: bool = false,
    lock: bool = false,
    control: bool = false,
    mod1: bool = false,
    mod2: bool = false,
    mod3: bool = false,
    mod4: bool = false,
    mod5: bool = false,
    button1: bool = false,
    button2: bool = false,
    button3: bool = false,
    button4: bool = false,
    button5: bool = false,
    reserved: u3 = 0,

    /// Returns the complete original 16-bit mask, including reserved bits.
    pub fn raw(self: @This()) u16 {
        return @bitCast(self);
    }
};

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
