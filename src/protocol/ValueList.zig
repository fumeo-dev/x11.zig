//! Compile-time-described encoder for X11 BITMASK / LISTofVALUE fields.

const std = @import("std");

const Endian = std.builtin.Endian;
const Writer = std.Io.Writer;

/// Maps one optional value field to its X11 value-mask bit.
pub const Field = struct {
    name: []const u8,
    bit: u5,
};

/// Builds a typed encoder from a declaration-ordered list of value-mask fields.
///
/// Fields must be listed in ascending bit order. Their corresponding values
/// must be optional integers or enums no wider than 32 bits, or booleans.
/// Signed integers preserve their low-order wire bits. `null` omits a field;
/// `false` and numeric zero are present values and are encoded normally.
pub fn Encoder(comptime fields: []const Field, comptime Values: type) type {
    comptime validate(fields, Values);

    return struct {
        const Self = @This();

        values: Values,

        pub fn init(values: Values) Self {
            return .{ .values = values };
        }

        /// Returns the number of present values, excluding the mask word.
        pub fn count(self: Self) usize {
            var result: usize = 0;
            inline for (fields) |field| {
                if (@field(self.values, field.name) != null) result += 1;
            }
            return result;
        }

        /// Writes the 32-bit mask followed by present values in ascending
        /// mask-bit order. Every value occupies one 32-bit wire word.
        pub fn encode(self: Self, writer: *Writer, byte_order: Endian) !void {
            var mask: u32 = 0;
            inline for (fields) |field| {
                if (@field(self.values, field.name) != null) {
                    mask |= @as(u32, 1) << field.bit;
                }
            }

            try writer.writeInt(u32, mask, byte_order);

            inline for (fields) |field| {
                if (@field(self.values, field.name)) |value| {
                    try writer.writeInt(u32, toU32(value), byte_order);
                }
            }
        }
    };
}

fn validate(comptime fields: []const Field, comptime Values: type) void {
    if (@typeInfo(Values) != .@"struct") {
        @compileError("value-list fields must be described by a struct");
    }
    if (@typeInfo(Values).@"struct".field_names.len != fields.len) {
        @compileError("every value-list struct field must have exactly one mask-bit descriptor");
    }

    var previous_bit: ?u5 = null;
    for (fields, 0..) |field, index| {
        if (previous_bit) |previous| {
            if (field.bit <= previous) {
                @compileError("value-list fields must use strictly ascending mask bits");
            }
        }
        previous_bit = field.bit;

        if (!@hasField(Values, field.name)) {
            @compileError("value-list descriptor refers to a missing struct field");
        }

        const FieldType = @TypeOf(@field(@as(Values, undefined), field.name));
        const PayloadType = switch (@typeInfo(FieldType)) {
            .optional => |optional| optional.child,
            else => @compileError("value-list fields must be optional"),
        };

        switch (@typeInfo(PayloadType)) {
            .int => |integer| {
                if (integer.bits > 32) {
                    @compileError("value-list integer fields must be at most 32 bits");
                }
            },
            .@"enum" => |enumeration| {
                switch (@typeInfo(enumeration.tag_type)) {
                    .int => |integer| {
                        if (integer.bits > 32) {
                            @compileError("value-list enum tags must be at most 32 bits");
                        }
                    },
                    else => @compileError("value-list enum tags must be integers"),
                }
            },
            .bool => {},
            else => @compileError("value-list fields must be integer, enum, or bool values"),
        }

        for (fields[index + 1 ..]) |later| {
            if (std.mem.eql(u8, field.name, later.name)) {
                @compileError("value-list field names must be unique");
            }
        }
    }
}

fn toU32(value: anytype) u32 {
    return switch (@typeInfo(@TypeOf(value))) {
        .int => |integer| if (integer.signedness == .signed)
            @bitCast(@as(i32, value))
        else
            @intCast(value),
        .@"enum" => blk: {
            const raw = @backingInt(value);
            break :blk switch (@typeInfo(@TypeOf(raw))) {
                .int => |integer| if (integer.signedness == .signed)
                    @bitCast(@as(i32, raw))
                else
                    @intCast(raw),
                else => unreachable,
            };
        },
        .bool => @intFromBool(value),
        else => unreachable,
    };
}

test "value-list encoder writes mask and typed values in bit order in both byte orders" {
    const Values = struct {
        omitted: ?u32 = null,
        enabled: ?bool = null,
        offset: ?i16 = null,
        amount: ?u16 = null,
    };
    const fields = [_]Field{
        .{ .name = "omitted", .bit = 0 },
        .{ .name = "enabled", .bit = 1 },
        .{ .name = "offset", .bit = 2 },
        .{ .name = "amount", .bit = 4 },
    };
    const TestEncoder = Encoder(&fields, Values);
    const encoded = TestEncoder.init(.{
        .enabled = false,
        .offset = -2,
        .amount = 0x1234,
    });

    try std.testing.expectEqual(@as(usize, 3), encoded.count());

    var little_bytes: [16]u8 = undefined;
    var little_writer = Writer.fixed(&little_bytes);
    try encoded.encode(&little_writer, .little);
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x16, 0,    0,    0,
            0,    0,    0,    0,
            0xfe, 0xff, 0xff, 0xff,
            0x34, 0x12, 0,    0,
        },
        little_writer.buffered(),
    );

    var big_bytes: [16]u8 = undefined;
    var big_writer = Writer.fixed(&big_bytes);
    try encoded.encode(&big_writer, .big);
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{
            0,    0,    0,    0x16,
            0,    0,    0,    0,
            0xff, 0xff, 0xff, 0xfe,
            0,    0,    0x12, 0x34,
        },
        big_writer.buffered(),
    );
}
