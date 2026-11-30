//! The extension types the specification defines: their Zig representations
//! and conversions.
//!
//! An extension value on the wire is a type code and a payload. Codes `0` to
//! `127` belong to applications. The negative codes are reserved for the types
//! represented here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const big_endian = std.builtin.Endian.big;
const common = @import("common.zig");
const ExtMarker = common.ExtMarker;

/// A raw extension value.
pub const Ext = struct {
    code: i8,
    data: []const u8,

    pub fn init(code: i8, data: []const u8) Ext {
        return .{ .code = code, .data = data };
    }

    /// A packed_msg extension: MessagePack++ bytes kept as they are.
    pub fn packedMsg(data: []const u8) Ext {
        return init(@backingInt(ExtMarker.packed_msg), data);
    }

    /// A deflated_msg extension: MessagePack++ bytes compressed with deflate.
    pub fn deflatedMsg(data: []const u8) Ext {
        return init(@backingInt(ExtMarker.deflated_msg), data);
    }
};

/// Compression levels for deflate, after the levels of zlib.
pub const DeflateLevel = enum {
    fastest,
    default,
    best,
};

/// Compresses bytes with deflate (RFC 1951) as a raw stream, without header
/// or checksum. That is what a deflated_msg extension holds.
///
/// Fails only for want of memory.
pub const DeflateError = error{OutOfMemory};

pub fn deflate(allocator: Allocator, bytes: []const u8, level: DeflateLevel) DeflateError![]u8 {
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    var output: std.Io.Writer.Allocating = try .initCapacity(allocator, 4096);
    errdefer output.deinit();
    const options = switch (level) {
        .fastest => flate.Compress.Options.fastest,
        .default => flate.Compress.Options.default,
        .best => flate.Compress.Options.best,
    };
    // The compressor writes to a writer that fails only when it cannot grow.
    var compressor = flate.Compress.init(&output.writer, window, .raw, options) catch return error.OutOfMemory;
    compressor.writer.writeAll(bytes) catch return error.OutOfMemory;
    compressor.finish() catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

/// Why a deflate stream could not be expanded: it is malformed or cut off,
/// or memory ran out.
pub const InflateError = Allocator.Error || flate.Decompress.Error;

/// Expands a raw deflate stream, as made by `deflate` or zlib with
/// `wbits = -15`.
pub fn inflate(allocator: Allocator, bytes: []const u8) InflateError![]u8 {
    var input = std.Io.Reader.fixed(bytes);
    var decompressor = flate.Decompress.init(&input, .raw, &.{});
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    decompressor.reader.appendRemainingUnlimited(allocator, &output) catch |err| switch (err) {
        // A reader reports every failure as `ReadFailed`. The decompressor
        // keeps the cause.
        error.ReadFailed => return decompressor.err orelse error.ReadFailed,
        else => |other| return other,
    };
    return output.toOwnedSlice(allocator);
}

/// The timestamp extension type: an instant on the UTC timeline, counted from
/// the Unix epoch with nanosecond resolution.
pub const Timestamp = struct {
    seconds: i64,
    nanoseconds: u32,

    /// The largest nanoseconds field of a valid timestamp.
    pub const max_nanoseconds: u32 = 999_999_999;
    /// The last second the 32-bit format can hold.
    pub const max_seconds32: i64 = std.math.maxInt(u32);
    /// The last second the 64-bit format can hold.
    pub const max_seconds64: i64 = (1 << 34) - 1;

    pub const Format = enum(u8) {
        /// 16 unsigned bits of whole days, the format of a date. The
        /// smallest-format choice never picks it: a value that has no time
        /// of day is what asks for it, and it says so to `encodeAs`.
        bits16,
        /// 32 unsigned bits of seconds.
        bits32,
        /// 34 bits of seconds and 30 bits of nanoseconds.
        bits64,
        /// 64 signed bits of seconds and 32 bits of nanoseconds.
        bits96,

        pub fn size(format: Format) usize {
            return switch (format) {
                .bits16 => 2,
                .bits32 => 4,
                .bits64 => 8,
                .bits96 => 12,
            };
        }
    };

    pub const max_size = 12;

    pub const Encoded = struct {
        bytes: [max_size]u8,
        len: usize,
        format: Format,
    };

    /// Returns null when `nanoseconds` is out of range.
    pub fn init(seconds: i64, nanoseconds: u32) ?Timestamp {
        if (nanoseconds > max_nanoseconds) return null;
        return .{ .seconds = seconds, .nanoseconds = nanoseconds };
    }

    pub fn fromUnix(seconds: i64) Timestamp {
        return .{ .seconds = seconds, .nanoseconds = 0 };
    }

    /// The midnight UTC of the day that is `days` from the epoch, which is
    /// what a date holds. Returns null when the seconds overflow.
    pub fn fromDays(days: i64) ?Timestamp {
        const seconds = std.math.mul(i64, days, 86_400) catch return null;
        return .{ .seconds = seconds, .nanoseconds = 0 };
    }

    /// Splits Unix time in nanoseconds. Returns null when the seconds do not fit.
    pub fn fromUnixNano(nanoseconds: i128) ?Timestamp {
        const seconds = @divFloor(nanoseconds, 1_000_000_000);
        if (seconds < std.math.minInt(i64) or seconds > std.math.maxInt(i64)) return null;
        return .{
            .seconds = @intCast(seconds),
            .nanoseconds = @intCast(nanoseconds - seconds * 1_000_000_000),
        };
    }

    pub fn toUnixNano(self: Timestamp) i128 {
        return @as(i128, self.seconds) * 1_000_000_000 + self.nanoseconds;
    }

    /// The smallest wire format that holds this timestamp.
    pub fn smallestFormat(self: Timestamp) Format {
        if (self.nanoseconds == 0 and self.seconds >= 0 and self.seconds <= max_seconds32) return .bits32;
        if (self.seconds >= 0 and self.seconds <= max_seconds64) return .bits64;
        return .bits96;
    }

    /// Encodes into the smallest format that holds this timestamp.
    /// Returns null when the nanoseconds are out of range.
    pub fn encode(self: Timestamp) ?Encoded {
        return self.encodeAs(self.smallestFormat());
    }

    /// Returns null when this timestamp does not fit `format`: the seconds
    /// are out of its range, or it has nanoseconds and the format has none.
    pub fn encodeAs(self: Timestamp, format: Format) ?Encoded {
        if (self.nanoseconds > max_nanoseconds) return null;
        var bytes: [max_size]u8 = undefined;
        switch (format) {
            .bits16 => {
                if (self.nanoseconds != 0) return null;
                if (@mod(self.seconds, 86_400) != 0) return null;
                const days = std.math.cast(u16, @divTrunc(self.seconds, 86_400)) orelse return null;
                std.mem.writeInt(u16, bytes[0..2], days, big_endian);
            },
            .bits32 => {
                if (self.nanoseconds != 0) return null;
                const seconds = std.math.cast(u32, self.seconds) orelse return null;
                std.mem.writeInt(u32, bytes[0..4], seconds, big_endian);
            },
            .bits64 => {
                const seconds = std.math.cast(u64, self.seconds) orelse return null;
                if (seconds > max_seconds64) return null;
                const combined = (@as(u64, self.nanoseconds) << 34) | seconds;
                std.mem.writeInt(u64, bytes[0..8], combined, big_endian);
            },
            .bits96 => {
                std.mem.writeInt(u32, bytes[0..4], self.nanoseconds, big_endian);
                std.mem.writeInt(i64, bytes[4..12], self.seconds, big_endian);
            },
        }
        return .{ .bytes = bytes, .len = format.size(), .format = format };
    }

    /// Decodes a payload of 2, 4, 8, or 12 bytes. Returns null when the
    /// payload has another length or the nanoseconds are out of range.
    pub fn decode(data: []const u8) ?Timestamp {
        switch (data.len) {
            2 => return .{
                .seconds = @as(i64, std.mem.readInt(u16, data[0..2], big_endian)) * 86_400,
                .nanoseconds = 0,
            },
            4 => return .{
                .seconds = std.mem.readInt(u32, data[0..4], big_endian),
                .nanoseconds = 0,
            },
            8 => {
                const combined = std.mem.readInt(u64, data[0..8], big_endian);
                const nanoseconds: u32 = @intCast(combined >> 34);
                if (nanoseconds > max_nanoseconds) return null;
                return .{
                    .seconds = @intCast(combined & max_seconds64),
                    .nanoseconds = nanoseconds,
                };
            },
            12 => {
                const nanoseconds = std.mem.readInt(u32, data[0..4], big_endian);
                if (nanoseconds > max_nanoseconds) return null;
                return .{
                    .seconds = std.mem.readInt(i64, data[4..12], big_endian),
                    .nanoseconds = nanoseconds,
                };
            },
            else => return null,
        }
    }
};

/// Reads an apint payload into `T`. Returns null unless the value fits.
/// The payload is the big-endian magnitude; the sign is the ext type code.
pub fn apintToInt(comptime T: type, negative: bool, data: []const u8) ?T {
    const info = @typeInfo(T).int;
    // Types this narrow take the wide path below: shifting them by a byte
    // at a time would not type-check.
    if (info.bits < 16) return apintToIntSmall(T, negative, data);

    // One bit more than T, so that the magnitude of the minimum fits too.
    const Magnitude = @Int(.unsigned, info.bits + 1);
    var value: Magnitude = 0;
    var significant = false;
    for (data) |byte| {
        if (!significant and byte == 0) continue;
        significant = true;
        value = std.math.shlExact(Magnitude, value, 8) catch return null;
        value |= byte;
    }
    return fitMagnitude(T, negative, value);
}

fn apintToIntSmall(comptime T: type, negative: bool, data: []const u8) ?T {
    const info = @typeInfo(T).int;
    const Magnitude = @Int(.unsigned, info.bits + 1);
    // Leading zero bytes are not part of the value. What remains of it has
    // to fit two bytes, like the magnitude of the narrowest type.
    var value: u128 = 0;
    var significant: usize = 0;
    for (data) |byte| {
        if (significant == 0 and byte == 0) continue;
        significant += 1;
        if (significant > 2) return null;
        value = (value << 8) | byte;
    }
    if (value > std.math.maxInt(Magnitude)) return null;
    return fitMagnitude(T, negative, @as(Magnitude, @intCast(value)));
}

/// A base-2 mantissa without the zero bytes at its end, and how many were
/// cut. In base 2 those bytes only move the value into the exponent. In base
/// 10 a byte is 256, which is not a power of the base, so there they are part
/// of the value.
const Trimmed = struct { mantissa: []const u8, cut: usize };

fn trimTrailingZeros(mantissa: []const u8) Trimmed {
    var end = mantissa.len;
    while (end > 0 and mantissa[end - 1] == 0) end -= 1;
    return .{ .mantissa = mantissa[0..end], .cut = mantissa.len - end };
}

/// Turns a magnitude into `T`, with the sign applied.
fn fitMagnitude(comptime T: type, negative: bool, magnitude: anytype) ?T {
    const info = @typeInfo(T).int;
    if (magnitude == 0) return 0;
    if (negative) {
        if (info.signedness == .unsigned) return null;
        const min_magnitude = @as(@TypeOf(magnitude), 1) << @intCast(info.bits - 1);
        if (magnitude > min_magnitude) return null;
        if (magnitude == min_magnitude) return std.math.minInt(T);
        return -@as(T, @intCast(magnitude));
    }
    return std.math.cast(T, magnitude);
}

/// Number of bytes an exponent occupies on the wire. Zero selects the compact
/// form, which holds exponents from -32 to 31.
pub fn exponentSize(exponent: i64) usize {
    if (exponent >= -32 and exponent <= 31) return 0;
    const magnitude: u64 = if (exponent < 0) ~@as(u64, @bitCast(exponent)) else @intCast(exponent);
    const bits = 64 - @clz(magnitude);
    return @as(usize, bits) / 8 + 1;
}

/// An arbitrary-precision number: `(-1)^negative * mantissa * base^exponent`.
///
/// The carrier mirrors the wire format and does no arithmetic. `mantissa` is an
/// unsigned big-endian integer without leading zero bytes, and empty means
/// zero. Base conversion and arithmetic are left to `std.math.big.int`.
pub fn ApNumber(comptime base: u8) type {
    return struct {
        const Self = @This();

        comptime {
            if (base != 2 and base != 10) @compileError("the base of an arbitrary-precision number is 2 or 10, not " ++ std.fmt.comptimePrint("{d}", .{base}));
        }

        pub const number_base = base;

        /// The extension type code of this number.
        pub const ext_code: i8 = if (base == 2)
            @backingInt(ExtMarker.ap_float)
        else
            @backingInt(ExtMarker.ap_decimal);

        negative: bool,
        mantissa: []const u8,
        exponent: i64,

        /// The number of bytes the encoded payload takes.
        pub fn payloadSize(self: Self) usize {
            return 1 + exponentSize(self.exponent) + self.mantissa.len;
        }

        /// The first payload byte, which holds the sign and the exponent encoding.
        pub fn flag(self: Self) u8 {
            const exponent_size = exponentSize(self.exponent);
            if (exponent_size == 0) {
                const compact: u8 = @bitCast(@as(i8, @intCast(self.exponent)));
                return (@as(u8, @intFromBool(self.negative)) << 7) | (compact & 0x3f);
            }
            return (@as(u8, @intFromBool(self.negative)) << 7) | 0x40 | @as(u8, @intCast(exponent_size));
        }

        /// The exponent bytes of the payload, the `expn` field.
        pub fn exponentBytes(self: Self, buf: *[8]u8) []const u8 {
            std.mem.writeInt(i64, buf, self.exponent, big_endian);
            return buf[8 - exponentSize(self.exponent) ..];
        }

        /// Parses a payload. Returns null when it is malformed: an exponent
        /// field that is no byte or more than eight bytes long. Leading zero
        /// bytes of the mantissa are skipped.
        pub fn decode(data: []const u8) ?Self {
            if (data.len == 0) return null;
            const first = data[0];
            const negative = first & 0x80 != 0;
            var rest = data[1..];
            var exponent: i64 = 0;
            if (first & 0x40 == 0) {
                exponent = @as(i8, @bitCast(first << 2)) >> 2;
            } else {
                // The exponent takes from one to eight bytes.
                const exponent_size: usize = first & 0x3f;
                if (exponent_size == 0 or exponent_size > 8 or exponent_size > rest.len) return null;
                // The sign of a big-endian two's complement integer is the
                // top bit of its first byte.
                var buf: [8]u8 = @splat(if (rest[0] & 0x80 != 0) 0xff else 0x00);
                @memcpy(buf[8 - exponent_size ..], rest[0..exponent_size]);
                exponent = std.mem.readInt(i64, &buf, big_endian);
                rest = rest[exponent_size..];
            }
            const mantissa = dropLeadingZeros(rest);
            return .{ .negative = negative, .exponent = exponent, .mantissa = mantissa };
        }

        fn dropLeadingZeros(bytes: []const u8) []const u8 {
            var start: usize = 0;
            while (start < bytes.len and bytes[start] == 0) : (start += 1) {}
            return bytes[start..];
        }

        /// Decomposes a binary float exactly: `value == mantissa * 2^exponent`.
        /// Only `ApFloat` has this method, since the base has to be 2.
        /// Returns null for NaN and infinities, which ap_float cannot carry,
        /// and when `buf` is too small for the mantissa. `(@bitSizeOf(F) + 7) / 8`
        /// bytes are always enough. The mantissa references `buf`.
        pub fn fromFloat(comptime F: type, value: F, buf: []u8) ?Self {
            comptime {
                if (base != 2) @compileError("fromFloat decomposes a binary float, so it is defined on ApFloat only");
            }
            const fractional_bits = std.math.floatFractionalBits(F);
            const mantissa_bits = std.math.floatMantissaBits(F);
            const exponent_bits = std.math.floatExponentBits(F);
            const Bits = @Int(.unsigned, @bitSizeOf(F));
            const bits: Bits = @bitCast(value);
            const frac = bits & ((@as(Bits, 1) << fractional_bits) - 1);
            const max_exponent = (@as(Bits, 1) << exponent_bits) - 1;
            const exponent_field = (bits >> mantissa_bits) & max_exponent;
            const negative = (bits >> @intCast(mantissa_bits + exponent_bits)) != 0;
            if (exponent_field == max_exponent) return null;

            // The leading bit of the significand is implied for every float
            // except denormals, where it is zero.
            const Sig = @Int(.unsigned, fractional_bits + 1);
            const sig: Sig = if (exponent_field == 0)
                @intCast(frac)
            else
                @as(Sig, 1 << fractional_bits) | @as(Sig, @intCast(frac));
            const exponent: i64 = @as(i64, @intCast(exponent_field)) - @as(i64, @intCast(max_exponent >> 1)) - fractional_bits +
                @as(i64, if (exponent_field == 0) 1 else 0);
            if (sig == 0) return .{ .negative = negative, .mantissa = buf[0..0], .exponent = 0 };

            // Trailing zero bits move into the exponent. The mantissa comes
            // out odd, so the same number always has the same mantissa and
            // exponent, whatever float width it came from.
            const trailing: u8 = @ctz(sig);
            var remaining = sig >> @intCast(trailing);
            var end = buf.len;
            while (remaining != 0) : (remaining >>= 8) {
                if (end == 0) return null;
                end -= 1;
                buf[end] = @truncate(remaining);
            }
            return .{
                .negative = negative,
                .mantissa = buf[end..],
                .exponent = exponent + trailing,
            };
        }

        fn mantissaToInt(mantissa: []const u8) ?u128 {
            if (mantissa.len > 16) return null;
            var value: u128 = 0;
            for (mantissa) |byte| value = (value << 8) | byte;
            return value;
        }

        /// Converts a base-2 number to a binary float. Returns null unless the
        /// result is exact: ap_float never rounds silently.
        pub fn toFloat(self: Self, comptime F: type) ?F {
            if (base != 2) return null;
            // Zero bytes at the end of the mantissa only raise the exponent.
            const trimmed = trimTrailingZeros(self.mantissa);
            var sig = mantissaToInt(trimmed.mantissa) orelse return null;
            if (sig == 0) return if (self.negative) -@as(F, 0.0) else @as(F, 0.0);

            const fractional_bits = std.math.floatFractionalBits(F);
            const trailing: u8 = @ctz(sig);
            sig >>= @intCast(trailing);
            // More bits than the float holds can never come out exact.
            if (@as(usize, 128) - @clz(sig) > fractional_bits + 1) return null;
            // The additions cannot overflow in 128 bits, and a value outside
            // this range is not a finite float of any width.
            const exponent: i128 = @as(i128, self.exponent) + 8 * @as(i128, trimmed.cut) + trailing;
            if (exponent < -100_000 or exponent > 100_000) return null;

            const magnitude: F = std.math.ldexp(@as(F, @floatFromInt(sig)), @intCast(exponent));
            if (!std.math.isFinite(magnitude)) return null;

            // The conversion is exact only when taking the result apart again
            // gives the same significand and exponent. This catches values
            // that land in the denormal range and lose bits.
            var buf: [16]u8 = undefined;
            const back = fromFloat(F, magnitude, &buf) orelse return null;
            var back_sig = mantissaToInt(back.mantissa) orelse return null;
            const back_trailing: u8 = @ctz(back_sig);
            back_sig >>= @intCast(back_trailing);
            if (back_sig != sig or back.exponent + back_trailing != exponent) return null;
            return if (self.negative) -magnitude else magnitude;
        }

        /// Converts to an integer. Returns null unless the value is an integer
        /// that fits in `T`. A negative exponent is fine while it divides
        /// evenly, as in `200 * 10^-2`.
        pub fn toInt(self: Self, comptime T: type) ?T {
            const trimmed: Trimmed = if (base == 2) trimTrailingZeros(self.mantissa) else .{ .mantissa = self.mantissa, .cut = 0 };
            var value: u128 = mantissaToInt(trimmed.mantissa) orelse return null;
            if (value == 0) return 0;
            var exponent: i128 = @as(i128, self.exponent) + 8 * @as(i128, trimmed.cut);

            // Each step divides or multiplies, so both loops end within 128
            // steps: the value shrinks to one, or no longer fits.
            while (exponent < 0) : (exponent += 1) {
                if (value % base != 0) return null;
                value /= base;
            }
            while (exponent > 0) : (exponent -= 1) {
                value = std.math.mul(u128, value, base) catch return null;
            }
            if (self.negative) {
                const min_magnitude: u128 = @as(u128, std.math.maxInt(i128)) + 1;
                if (value > min_magnitude) return null;
                const signed: i128 = if (value == min_magnitude)
                    std.math.minInt(i128)
                else
                    -@as(i128, @intCast(value));
                return std.math.cast(T, signed);
            }
            return std.math.cast(T, value);
        }
    };
}

/// An arbitrary-precision base-2 floating point number (ext type -4).
pub const ApFloat = ApNumber(2);

/// An arbitrary-precision base-10 floating point number (ext type -5).
pub const ApDecimal = ApNumber(10);

/// The kind of number a typed array holds. The value is the AA field of the
/// type tag.
pub const ElemKind = enum(u2) {
    /// `00`: unsigned integer.
    uint,
    /// `01`: signed integer.
    sint,
    /// `10`: floating point number.
    float,
    /// `11`: a pair of floating point numbers.
    complex,
};

/// The element type of a typed array.
pub const Elem = struct {
    kind: ElemKind,
    /// Bits of one scalar. A complex element takes two scalars.
    bits: u16,

    /// Bits of one element.
    pub fn totalBits(self: Elem) usize {
        return @as(usize, self.bits) * @as(usize, if (self.kind == .complex) 2 else 1);
    }

    /// Bytes of one element.
    pub fn size(self: Elem) usize {
        return self.totalBits() / 8;
    }

    /// The BB field of the type tag. Returns null when the width has no code.
    pub fn sizeCode(self: Elem) ?u2 {
        // Integers are coded by 8-bit steps and floating point numbers by
        // 16-bit steps.
        const unit: u16 = if (self.kind == .uint or self.kind == .sint) 8 else 16;
        const steps = self.bits / unit;
        if (steps == 0 or steps > 8 or self.bits % unit != 0 or steps & (steps - 1) != 0) return null;
        return @intCast(std.math.log2_int(u16, steps));
    }

    pub fn fromSizeCode(kind: ElemKind, code: u2) Elem {
        const unit: u16 = if (kind == .uint or kind == .sint) 8 else 16;
        return .{ .kind = kind, .bits = unit << code };
    }
};

/// The element description of a typed array of `T`, or null when `T` is not
/// an element type a typed array can hold.
pub fn elemInfo(comptime T: type) ?Elem {
    return switch (@typeInfo(T)) {
        .bool => .{ .kind = .uint, .bits = 8 },
        .int => |info| switch (info.bits) {
            8, 16, 32, 64 => .{ .kind = if (info.signedness == .signed) .sint else .uint, .bits = info.bits },
            else => null,
        },
        .float => |info| switch (info.bits) {
            16, 32, 64, 128 => .{ .kind = .float, .bits = info.bits },
            else => null,
        },
        .@"struct" => if (T == std.math.Complex(f16))
            .{ .kind = .complex, .bits = 16 }
        else if (T == std.math.Complex(f32))
            .{ .kind = .complex, .bits = 32 }
        else if (T == std.math.Complex(f64))
            .{ .kind = .complex, .bits = 64 }
        else if (T == std.math.Complex(f128))
            .{ .kind = .complex, .bits = 128 }
        else
            null,
        else => null,
    };
}

fn elemOf(comptime T: type) Elem {
    return elemInfo(T) orelse @compileError("unsupported typed array element type: " ++ @typeName(T));
}

/// Whether `T` is a `TypedArray(E)`.
pub fn isTypedArray(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "is_msgpackpp_typed_array");
}

/// Numeric data to encode as a typed array extension type (-11 to -14).
///
/// The data is written as it is: dense, without per-element headers.
pub fn TypedArray(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const is_msgpackpp_typed_array = true;
        pub const Element = T;
        pub const elem: Elem = elemOf(T);

        data: []const T,
        /// Shape of the array. Empty means one dimension of `data.len`.
        /// The product of the dimensions must equal `data.len`.
        dims: []const u64 = &.{},
        /// Byte order of the elements on the wire.
        endian: std.builtin.Endian = .big,
        /// Whether `data` is laid out column-major. It is recorded, never reordered.
        column_major: bool = false,
    };
}

/// The width in bytes of an encoded dimension of a typed array.
pub const DimSize = enum(u2) {
    one = 0,
    two,
    four,
    eight,

    /// The number of bytes.
    pub fn bytes(self: DimSize) usize {
        return @as(usize, 1) << @backingInt(self);
    }
};

/// A decoded typed-array payload. The data is still in the byte order of the
/// wire and is not copied.
pub const TypedArrayHeader = struct {
    /// The element type. For booleans it is `uint8`.
    elem: Elem,
    /// Whether this is a bit-packed array of booleans.
    bools: bool,
    endian: std.builtin.Endian,
    column_major: bool,
    ndim: usize,
    /// The encoded dimensions: `ndim` big-endian integers of `dim_size` bytes.
    dims: []const u8,
    dim_size: DimSize,
    /// The element bytes. Booleans are packed from the least significant bit
    /// of each byte.
    data: []const u8,

    /// A dimension of the array.
    pub fn dim(self: TypedArrayHeader, index: usize) u64 {
        const width = self.dim_size.bytes();
        const bytes = self.dims[index * width ..][0..width];
        return switch (self.dim_size) {
            .one => bytes[0],
            .two => std.mem.readInt(u16, bytes[0..2], big_endian),
            .four => std.mem.readInt(u32, bytes[0..4], big_endian),
            .eight => std.mem.readInt(u64, bytes[0..8], big_endian),
        };
    }

    /// The number of elements. Returns null when the product overflows.
    pub fn elemCount(self: TypedArrayHeader) ?u64 {
        var count: u64 = 1;
        for (0..self.ndim) |index| {
            count = std.math.mul(u64, count, self.dim(index)) catch return null;
        }
        return count;
    }

    /// The number of data bytes that `count` elements take. Returns null when
    /// it overflows.
    pub fn byteCount(self: TypedArrayHeader, count: u64) ?u64 {
        if (self.bools) return (std.math.add(u64, count, 7) catch return null) / 8;
        return std.math.mul(u64, count, self.elem.size()) catch return null;
    }

    /// Parses the payload of a typed-array extension. Returns null when the
    /// extension type is not a typed array or the payload is malformed.
    pub fn decode(code: i8, payload: []const u8) ?TypedArrayHeader {
        var ndim: usize = switch (code) {
            @backingInt(ExtMarker.num_1d_array) => 1,
            @backingInt(ExtMarker.num_2d_array) => 2,
            @backingInt(ExtMarker.num_3d_array) => 3,
            @backingInt(ExtMarker.num_nd_array) => 0, // Read from the payload.
            else => return null,
        };
        if (payload.len == 0) return null;

        const first = payload[0];
        const kind: ElemKind = @fromBackingInt(@intCast(first >> 6));
        const size_code: u2 = @truncate(first >> 4);
        const little_endian = first & 0x08 != 0;
        const column_major = first & 0x04 != 0;
        // The two lowest bits give the width of a dimension.
        const dim_size: DimSize = @fromBackingInt(@intCast(@as(u2, @truncate(first))));

        // uint8 with the little-endian flag is an array of booleans.
        const bools = kind == .uint and size_code == 0 and little_endian;
        // uint8 and sint8 carry no byte order, and sint8 with the
        // little-endian flag is reserved.
        if (!bools and little_endian and size_code == 0 and kind != .float and kind != .complex) return null;
        const elem = Elem.fromSizeCode(kind, size_code);

        var rest = payload[1..];
        if (ndim == 0) {
            if (rest.len == 0) return null;
            ndim = rest[0];
            if (ndim == 0) return null;
            rest = rest[1..];
        }

        const dims_len = ndim * dim_size.bytes();
        if (rest.len < dims_len) return null;
        const header = TypedArrayHeader{
            .elem = elem,
            .bools = bools,
            .endian = if (little_endian) .little else .big,
            .column_major = column_major,
            .ndim = ndim,
            .dims = rest[0..dims_len],
            .dim_size = dim_size,
            .data = rest[dims_len..],
        };
        const count = header.elemCount() orelse return null;
        if (header.data.len != (header.byteCount(count) orelse return null)) return null;
        return header;
    }
};
