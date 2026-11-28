//! The serializer.
//!
//! `WriteStream` writes one value at a time: `beginArray`, a number of
//! `write` calls, then `endArray`. `pack` and `packAlloc` encode a whole Zig
//! value with a single call.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const big_endian = std.builtin.Endian.big;
const native_endian = @import("builtin").target.cpu.arch.endian();

const common = @import("common.zig");
const Marker = common.Marker;
const ExtMarker = common.ExtMarker;
const ext = @import("ext.zig");
const Ext = ext.Ext;
const Timestamp = ext.Timestamp;
const ApFloat = ext.ApFloat;
const ApDecimal = ext.ApDecimal;
const Complex = std.math.Complex;

pub const Error = Writer.Error || error{
    /// A value needs more bytes than its format can address.
    ValueTooLong,
    /// Containers are nested deeper than the stream can track.
    NestingTooDeep,
    /// A container was closed before all its values were written.
    MissingValues,
    /// More values were written than a container declares.
    ExtraValues,
    /// A container was closed without a matching `begin`, or with the wrong
    /// `end`.
    UnbalancedContainer,
    /// The value has no encoding that vanilla MessagePack understands.
    NotMsgpackCompatible,
    /// The value is not valid, such as a timestamp with too many nanoseconds.
    InvalidValue,
};

/// How byte slices (`[]u8`, `[]const u8`, `[N]u8`) are encoded.
pub const BytesFormat = enum {
    /// str when the content is valid UTF-8, otherwise bin.
    auto,
    /// Always str. The content is not validated.
    string,
    /// Always bin.
    binary,
    /// An array of integers.
    array,
};

pub const PackOptions = struct {
    bytes: BytesFormat = .auto,

    /// Emit apint or ap_float when that takes fewer bytes than the int or
    /// float format. Off by default, so output stays byte-identical to
    /// MessagePack.
    compact: bool = false,

    /// Restrict the output to what vanilla MessagePack understands:
    /// - Nothing uses bytes `0xd4` to `0xd8`.
    /// - Timestamps use the MessagePack layout.
    /// - Ints beyond 64 bits, complex numbers, ap_float, ap_decimal, and
    ///   typed arrays are errors.
    /// - A float wider than 64 bits is written as float64 when that is exact.
    compatible_mode: bool = false,

    /// Whether struct fields that hold `null` optionals are written.
    emit_null_optional_fields: bool = true,
};

/// Number of container levels a stream from `writeStream` can track.
pub const default_max_depth: usize = 256;

/// Bytes an extension header takes for a payload of `len` bytes.
pub fn extOverhead(len: usize) usize {
    if (len < 16) return 2;
    if (len < 0x100) return 3;
    if (len < 0x10000) return 4;
    if (len <= std.math.maxInt(u32)) return 6;
    return 10;
}

/// Encodes `v` and writes it to `writer`.
pub fn pack(v: anytype, options: PackOptions, writer: *Writer) Error!void {
    var stream = writeStream(writer, options);
    try stream.write(v);
}

/// Encodes `v` into a newly allocated buffer.
pub fn packAlloc(allocator: Allocator, v: anytype, options: PackOptions) (Error || Allocator.Error)![]u8 {
    var allocating = Writer.Allocating.init(allocator);
    errdefer allocating.deinit();
    try pack(v, options, &allocating.writer);
    return allocating.toOwnedSlice();
}

/// Encodes `v`, compresses it with deflate, and wraps it in a deflated_msg
/// extension. The result decodes to an `Ext`, whose content `unpack.unwrap`
/// decodes.
pub fn packDeflatedAlloc(allocator: Allocator, v: anytype, options: PackOptions, level: ext.DeflateLevel) (Error || Allocator.Error)![]u8 {
    if (options.compatible_mode) return error.NotMsgpackCompatible;
    const plain = try packAlloc(allocator, v, options);
    defer allocator.free(plain);
    const compressed = try ext.deflate(allocator, plain, level);
    defer allocator.free(compressed);
    return packAlloc(allocator, Ext.deflatedMsg(compressed), options);
}

/// Creates a stream that tracks up to `default_max_depth` nested containers.
pub fn writeStream(writer: *Writer, options: PackOptions) WriteStream(default_max_depth) {
    return writeStreamMaxDepth(writer, options, default_max_depth);
}

/// Creates a stream that tracks up to `max_depth` nested containers.
pub fn writeStreamMaxDepth(writer: *Writer, options: PackOptions, comptime max_depth: usize) WriteStream(max_depth) {
    return WriteStream(max_depth).init(writer, options);
}

/// Writes MessagePack++ values to a `std.Io.Writer`.
///
/// The calls must follow this grammar:
/// ```
///  <value> = nil | bool | number | string | binary
///          | beginArray ( <value> )* endArray
///          | beginMap ( <value> <value> )* endMap
///          | beginExt ( writeRaw )* endExt
///          | write
/// ```
/// A mistake is reported as an error, never as a panic, because this code also
/// runs inside the Python extension.
pub fn WriteStream(comptime max_depth: usize) type {
    return struct {
        const Self = @This();

        const Kind = enum { array, map, ext };

        const Container = struct {
            /// What is left to write: elements for arrays, keys and values for
            /// maps, and bytes for extensions.
            remaining: u64,
            kind: Kind,
        };

        options: PackOptions,
        stream: *Writer,
        /// Open containers, innermost last.
        nesting: [max_depth]Container = undefined,
        depth: usize = 0,

        pub fn init(stream: *Writer, options: PackOptions) Self {
            return .{ .options = options, .stream = stream };
        }

        fn top(self: *Self) ?*Container {
            return if (self.depth == 0) null else &self.nesting[self.depth - 1];
        }

        /// Records that one value of the enclosing container is written.
        fn valueDone(self: *Self) Error!void {
            const container = self.top() orelse return;
            if (container.remaining == 0) return error.ExtraValues;
            container.remaining -= 1;
        }

        /// Records that payload bytes of the enclosing extension are written.
        fn rawDone(self: *Self, len: usize) Error!void {
            const container = self.top() orelse return;
            if (len > container.remaining) return error.ExtraValues;
            container.remaining -= len;
        }

        fn push(self: *Self, container: Container) Error!void {
            if (self.depth == max_depth) return error.NestingTooDeep;
            self.nesting[self.depth] = container;
            self.depth += 1;
        }

        fn pop(self: *Self, kind: Kind) Error!void {
            if (self.depth == 0) return error.UnbalancedContainer;
            const container = &self.nesting[self.depth - 1];
            if (container.kind != kind) return error.UnbalancedContainer;
            if (container.remaining != 0) return error.MissingValues;
            self.depth -= 1;
            try self.valueDone();
        }

        fn writeLength(self: *Self, fix_base: u8, marker16: Marker, marker32: Marker, length: u64) Error!void {
            if (length < 16) {
                try self.stream.writeByte(fix_base | @as(u8, @intCast(length)));
            } else if (length < (1 << 16)) {
                try self.stream.writeByte(@backingInt(marker16));
                try self.stream.writeInt(u16, @intCast(length), big_endian);
            } else {
                try self.stream.writeByte(@backingInt(marker32));
                try self.stream.writeInt(u32, @intCast(length), big_endian);
            }
        }

        // Containers

        pub fn beginArray(self: *Self, length: usize) Error!void {
            if (length > std.math.maxInt(u32)) return error.ValueTooLong;
            try self.writeLength(@backingInt(Marker.fixArray), .array16, .array32, length);
            try self.push(.{ .remaining = length, .kind = .array });
        }

        pub fn endArray(self: *Self) Error!void {
            try self.pop(.array);
        }

        /// Begins a map of `length` key-value pairs. Write each key, then its
        /// value.
        pub fn beginMap(self: *Self, length: usize) Error!void {
            if (length > std.math.maxInt(u32)) return error.ValueTooLong;
            try self.writeLength(@backingInt(Marker.fixMap), .map16, .map32, length);
            try self.push(.{ .remaining = 2 * @as(u64, length), .kind = .map });
        }

        pub fn endMap(self: *Self) Error!void {
            try self.pop(.map);
        }

        /// Writes one map key. Follow it with the associated value.
        pub fn objectField(self: *Self, key: []const u8) Error!void {
            try self.writeString(key);
        }

        /// Begins an extension payload of `length` bytes. Write the bytes with
        /// `writeRaw`, then call `endExt`.
        pub fn beginExt(self: *Self, length: u64, code: i8) Error!void {
            if (self.options.compatible_mode) {
                if (code < 0 and code != @backingInt(ExtMarker.timestamp)) return error.NotMsgpackCompatible;
                if (code == @backingInt(ExtMarker.timestamp)) {
                    // MessagePack has its own layout for timestamps.
                    switch (length) {
                        4 => try self.stream.writeAll(&.{ 0xd6, 0xff }),
                        8 => try self.stream.writeAll(&.{ 0xd7, 0xff }),
                        12 => try self.stream.writeAll(&.{ 0xc7, 0x0c, 0xff }),
                        else => return error.NotMsgpackCompatible,
                    }
                    try self.push(.{ .remaining = length, .kind = .ext });
                    return;
                }
            } else if (length < 16 and code >= -8 and code < 8) {
                const nibbles: u8 = (@as(u8, @intCast(length)) << 4) | (@as(u8, @bitCast(code)) & 0x0f);
                try self.stream.writeAll(&.{ @backingInt(Marker.fixExt), nibbles });
                try self.push(.{ .remaining = length, .kind = .ext });
                return;
            }

            if (length < 0x100) {
                try self.stream.writeAll(&.{ @backingInt(Marker.ext8), @intCast(length), @bitCast(code) });
            } else if (length < 0x10000) {
                try self.stream.writeByte(@backingInt(Marker.ext16));
                try self.stream.writeInt(u16, @intCast(length), big_endian);
                try self.stream.writeByte(@bitCast(code));
            } else if (length <= std.math.maxInt(u32)) {
                try self.stream.writeByte(@backingInt(Marker.ext32));
                try self.stream.writeInt(u32, @intCast(length), big_endian);
                try self.stream.writeByte(@bitCast(code));
            } else {
                if (self.options.compatible_mode) return error.NotMsgpackCompatible;
                try self.stream.writeByte(@backingInt(Marker.ext64));
                try self.stream.writeInt(u64, length, big_endian);
                try self.stream.writeByte(@bitCast(code));
            }
            try self.push(.{ .remaining = length, .kind = .ext });
        }

        pub fn endExt(self: *Self) Error!void {
            try self.pop(.ext);
        }

        /// Writes extension payload bytes, or raw bytes outside an extension.
        pub fn writeRaw(self: *Self, bytes: []const u8) Error!void {
            if (self.top()) |container| {
                if (container.kind == .ext) try self.rawDone(bytes.len);
            }
            try self.stream.writeAll(bytes);
        }

        fn rawByte(self: *Self, byte: u8) Error!void {
            if (self.top()) |container| {
                if (container.kind == .ext) try self.rawDone(1);
            }
            try self.stream.writeByte(byte);
        }

        pub fn writeExt(self: *Self, code: i8, data: []const u8) Error!void {
            try self.beginExt(data.len, code);
            try self.writeRaw(data);
            try self.endExt();
        }

        // Strings and binary

        pub fn writeString(self: *Self, string: []const u8) Error!void {
            const length = string.len;
            if (length < 32) {
                try self.stream.writeByte(@backingInt(Marker.fixStr) | @as(u8, @intCast(length)));
            } else if (length < 0x100) {
                try self.stream.writeAll(&.{ @backingInt(Marker.str8), @intCast(length) });
            } else if (length < 0x10000) {
                try self.stream.writeByte(@backingInt(Marker.str16));
                try self.stream.writeInt(u16, @intCast(length), big_endian);
            } else if (length <= std.math.maxInt(u32)) {
                try self.stream.writeByte(@backingInt(Marker.str32));
                try self.stream.writeInt(u32, @intCast(length), big_endian);
            } else {
                return error.ValueTooLong;
            }
            try self.stream.writeAll(string);
            try self.valueDone();
        }

        pub fn writeBinary(self: *Self, bytes: []const u8) Error!void {
            const length = bytes.len;
            if (length < 0x100) {
                try self.stream.writeAll(&.{ @backingInt(Marker.bin8), @intCast(length) });
            } else if (length < 0x10000) {
                try self.stream.writeByte(@backingInt(Marker.bin16));
                try self.stream.writeInt(u16, @intCast(length), big_endian);
            } else if (length <= std.math.maxInt(u32)) {
                try self.stream.writeByte(@backingInt(Marker.bin32));
                try self.stream.writeInt(u32, @intCast(length), big_endian);
            } else {
                if (self.options.compatible_mode) return error.NotMsgpackCompatible;
                try self.stream.writeByte(@backingInt(Marker.bin64));
                try self.stream.writeInt(u64, length, big_endian);
            }
            try self.stream.writeAll(bytes);
            try self.valueDone();
        }

        fn writeBytes(self: *Self, bytes: []const u8) Error!void {
            switch (self.options.bytes) {
                .string => return self.writeString(bytes),
                .binary => return self.writeBinary(bytes),
                .array => {
                    try self.beginArray(bytes.len);
                    for (bytes) |byte| try self.write(byte);
                    return self.endArray();
                },
                .auto => return if (std.unicode.utf8ValidateSlice(bytes))
                    self.writeString(bytes)
                else
                    self.writeBinary(bytes),
            }
        }

        // Zig values

        /// Encodes a Zig value, a type from `ext.zig`, or any type that has a
        /// `pub fn msgPack(self, stream: anytype) !void` method.
        pub fn write(self: *Self, value: anytype) Error!void {
            const T = @TypeOf(value);

            if (comptime std.meta.hasFn(T, "msgPack")) return value.msgPack(self);
            if (comptime T == Ext) return self.writeExt(value.code, value.data);
            if (comptime T == Timestamp) return self.writeTimestamp(value);
            if (comptime T == ApFloat or T == ApDecimal) return self.writeApNumber(T, value);
            if (comptime @typeInfo(T) == .@"struct") {
                if (comptime @hasDecl(T, "is_msgpackpp_typed_array")) return self.writeTypedArray(T, value);
                if (comptime isComplex(T)) return self.writeComplex(T, value);
            }

            switch (@typeInfo(T)) {
                .int => return self.writeInt(T, value),
                .comptime_int => {
                    // The upper bound keeps the type at least one bit wide.
                    const Narrowest = std.math.IntFittingRange(value, value + 1);
                    return self.writeInt(Narrowest, value);
                },
                .float => return self.writeFloat(T, value),
                .comptime_float => return self.writeFloat(f64, value),
                .bool => {
                    try self.stream.writeByte(if (value) @backingInt(Marker.true) else @backingInt(Marker.false));
                    try self.valueDone();
                },
                .null => {
                    try self.stream.writeByte(@backingInt(Marker.null));
                    try self.valueDone();
                },
                .optional => {
                    if (value) |payload| return self.write(payload);
                    try self.stream.writeByte(@backingInt(Marker.null));
                    try self.valueDone();
                },
                .pointer => |ptr_info| switch (ptr_info.size) {
                    .slice => {
                        if (ptr_info.child == u8) return self.writeBytes(value);
                        try self.beginArray(value.len);
                        for (value) |item| try self.write(item);
                        return self.endArray();
                    },
                    .one => switch (@typeInfo(ptr_info.child)) {
                        .array => {
                            const Slice = []const std.meta.Elem(ptr_info.child);
                            return self.write(@as(Slice, value));
                        },
                        else => return self.write(value.*),
                    },
                    .many => {
                        if (comptime ptr_info.sentinel() == null) {
                            @compileError("unable to pack type '" ++ @typeName(T) ++ "' without a sentinel");
                        }
                        const length = std.mem.len(value);
                        return self.write(value[0..length]);
                    },
                    .c => @compileError("unable to pack a C pointer: '" ++ @typeName(T) ++ "'"),
                },
                .array => |info| {
                    const array: [info.len]info.child = value;
                    return self.write(@as([]const info.child, &array));
                },
                .vector => |info| {
                    const array: [info.len]info.child = value;
                    return self.write(@as([]const info.child, &array));
                },
                .@"enum" => {
                    const info = @typeInfo(T).@"enum";
                    if (info.mode == .exhaustive) return self.writeString(@tagName(value));
                    const name = std.enums.tagName(T, value) orelse
                        return self.writeInt(info.tag_type, @backingInt(value));
                    return self.writeString(name);
                },
                .@"union" => |info| {
                    if (info.tag_type == null) {
                        @compileError("unable to pack an untagged union: '" ++ @typeName(T) ++ "'");
                    }
                    // A tagged union becomes a map with one field named after
                    // the active tag.
                    switch (value) {
                        inline else => |payload, tag| {
                            try self.beginMap(1);
                            try self.objectField(@tagName(tag));
                            if (@TypeOf(payload) == void) {
                                try self.stream.writeByte(@backingInt(Marker.null));
                                try self.valueDone();
                            } else {
                                try self.write(payload);
                            }
                            return self.endMap();
                        },
                    }
                },
                .@"struct" => |info| {
                    if (comptime isHashMap(T)) return self.writeHashMap(T, value);

                    // A tuple becomes an array. Any other struct becomes a map
                    // keyed by field name.
                    const emit_nulls = self.options.emit_null_optional_fields;
                    if (info.is_tuple) {
                        try self.beginArray(info.field_types.len);
                        inline for (info.field_names) |name| try self.write(@field(value, name));
                        return self.endArray();
                    }
                    var count: usize = 0;
                    inline for (info.field_names, info.field_types) |name, field_type| {
                        if (comptime isOptional(field_type)) {
                            if (emit_nulls or @field(value, name) != null) count += 1;
                        } else {
                            count += 1;
                        }
                    }
                    try self.beginMap(count);
                    inline for (info.field_names, info.field_types) |name, field_type| {
                        if (comptime isOptional(field_type)) {
                            if (!emit_nulls and @field(value, name) == null) {
                                // An option drops the field; the loop is
                                // unrolled, so this is not a `continue`.
                            } else {
                                try self.objectField(name);
                                try self.write(@field(value, name));
                            }
                        } else {
                            try self.objectField(name);
                            try self.write(@field(value, name));
                        }
                    }
                    return self.endMap();
                },
                else => @compileError("unable to pack type '" ++ @typeName(T) ++ "'"),
            }
        }

        fn isOptional(comptime T: type) bool {
            return @typeInfo(T) == .optional;
        }

        /// Whether `T` is a `std.HashMap`, a `std.ArrayHashMap`, or one of their
        /// variants.
        fn isHashMap(comptime T: type) bool {
            return @hasDecl(T, "KV") and @hasDecl(T, "iterator") and @hasDecl(T, "count");
        }

        /// Encodes a hash map. The order of the entries is the map's iteration
        /// order.
        fn writeHashMap(self: *Self, comptime T: type, map: T) Error!void {
            try self.beginMap(map.count());
            var iterator = map.iterator();
            while (iterator.next()) |entry| {
                if (comptime @hasField(@TypeOf(entry), "key")) {
                    try self.write(entry.key);
                    try self.write(entry.value);
                } else {
                    try self.write(entry.key_ptr.*);
                    try self.write(entry.value_ptr.*);
                }
            }
            return self.endMap();
        }

        /// Whether `T` is a `std.math.Complex(F)`.
        fn isComplex(comptime T: type) bool {
            if (@typeInfo(T) != .@"struct") return false;
            const fields = @typeInfo(T).@"struct".field_types;
            if (fields.len != 2) return false;
            return T == Complex(fields[0]);
        }

        fn writeInt(self: *Self, comptime T: type, value: T) Error!void {
            const Magnitude = @Int(.unsigned, @bitSizeOf(T));
            const signed = @typeInfo(T).int.signedness == .signed;
            const negative = signed and value < 0;
            const magnitude: Magnitude = if (signed) @abs(value) else value;
            const leading_zeros: usize = @clz(magnitude);
            const magnitude_bytes = (@as(usize, @bitSizeOf(T)) - leading_zeros + 7) / 8;

            const family_size: usize = if (negative)
                if (magnitude <= 32) 1 else if (magnitude <= 0x80) 2 else if (magnitude <= 0x8000) 3 else if (magnitude <= 0x80000000) 5 else 9
            else if (magnitude < 0x80) 1 else if (magnitude < 0x100) 2 else if (magnitude < 0x10000) 3 else if (magnitude <= 0xffffffff) 5 else 9;

            // int64 stops at -2^63 and uint64 at 2^64 - 1.
            const beyond_64_bits = magnitude_bytes > 8 or (negative and magnitude > 0x8000000000000000);
            if (beyond_64_bits) {
                if (self.options.compatible_mode) return error.NotMsgpackCompatible;
                return self.writeApInt(negative, magnitude_bytes, magnitude);
            }
            if (self.options.compact and !self.options.compatible_mode and magnitude_bytes >= 5) {
                const ap_size = extOverhead(magnitude_bytes) + magnitude_bytes;
                if (ap_size < family_size) return self.writeApInt(negative, magnitude_bytes, magnitude);
            }

            if (!negative) {
                if (magnitude < 0x80) {
                    try self.stream.writeByte(@intCast(magnitude));
                } else if (magnitude < 0x100) {
                    try self.stream.writeAll(&.{ @backingInt(Marker.uint8), @intCast(magnitude) });
                } else if (magnitude < 0x10000) {
                    try self.stream.writeByte(@backingInt(Marker.uint16));
                    try self.stream.writeInt(u16, @intCast(magnitude), big_endian);
                } else if (magnitude <= 0xffffffff) {
                    try self.stream.writeByte(@backingInt(Marker.uint32));
                    try self.stream.writeInt(u32, @intCast(magnitude), big_endian);
                } else {
                    try self.stream.writeByte(@backingInt(Marker.uint64));
                    try self.stream.writeInt(u64, @intCast(magnitude), big_endian);
                }
            } else {
                // The two's complement of -magnitude in the smallest field
                // that holds it. It is computed in 64 bits, because a
                // narrower Magnitude would drop the sign bits.
                const complement: u64 = ~(@as(u64, @intCast(magnitude)) - 1);
                if (magnitude <= 32) {
                    try self.stream.writeByte(@truncate(complement));
                } else if (magnitude <= 0x80) {
                    try self.stream.writeAll(&.{ @backingInt(Marker.int8), @truncate(complement) });
                } else if (magnitude <= 0x8000) {
                    try self.stream.writeByte(@backingInt(Marker.int16));
                    try self.stream.writeInt(u16, @truncate(complement), big_endian);
                } else if (magnitude <= 0x80000000) {
                    try self.stream.writeByte(@backingInt(Marker.int32));
                    try self.stream.writeInt(u32, @truncate(complement), big_endian);
                } else {
                    try self.stream.writeByte(@backingInt(Marker.int64));
                    try self.stream.writeInt(u64, @truncate(complement), big_endian);
                }
            }
            try self.valueDone();
        }

        /// Writes an int beyond the 64-bit formats as an apint extension.
        fn writeApInt(self: *Self, negative: bool, magnitude_bytes: usize, magnitude: anytype) Error!void {
            const code: i8 = if (negative) @backingInt(ExtMarker.ap_neg_int) else @backingInt(ExtMarker.ap_pos_int);
            try self.beginExt(magnitude_bytes, code);
            var i = magnitude_bytes;
            while (i > 0) {
                i -= 1;
                try self.rawByte(@truncate(magnitude >> @intCast(8 * i)));
            }
            try self.endExt();
        }

        fn writeFloat(self: *Self, comptime F: type, value: F) Error!void {
            const bits = @typeInfo(F).float.bits;
            if (comptime bits == 32 or bits == 64) {
                if (self.options.compact and !self.options.compatible_mode) {
                    var buf: [16]u8 = undefined;
                    if (ApFloat.fromFloat(F, value, &buf)) |ap| {
                        const float_size: usize = if (bits == 32) 5 else 9;
                        if (2 + ap.payloadSize() < float_size) return self.writeApNumber(ApFloat, ap);
                    }
                }
                if (comptime bits == 32) {
                    try self.stream.writeByte(@backingInt(Marker.float32));
                    try self.stream.writeInt(u32, @bitCast(value), big_endian);
                } else {
                    try self.stream.writeByte(@backingInt(Marker.float64));
                    try self.stream.writeInt(u64, @bitCast(value), big_endian);
                }
                try self.valueDone();
                return;
            }

            // No float format has this width. A finite f16, f80, or f128 is
            // exact as ap_float; NaN and infinities are exact as float64.
            if (std.math.isNan(value) or std.math.isInf(value)) return self.writeFloat(f64, @floatCast(value));
            if (self.options.compatible_mode) {
                const narrowed: f64 = @floatCast(value);
                if (@as(F, @floatCast(narrowed)) != value) return error.NotMsgpackCompatible;
                return self.writeFloat(f64, narrowed);
            }
            var buf: [16]u8 = undefined;
            const ap = ApFloat.fromFloat(F, value, &buf) orelse return error.InvalidValue;
            return self.writeApNumber(ApFloat, ap);
        }

        fn writeComplex(self: *Self, comptime T: type, value: T) Error!void {
            if (self.options.compatible_mode) return error.NotMsgpackCompatible;
            const F = @typeInfo(T).@"struct".field_types[0];
            switch (@typeInfo(F).float.bits) {
                // complex64 holds two f32, which a narrower float widens exactly.
                16, 32 => {
                    try self.stream.writeByte(@backingInt(Marker.complex64));
                    try self.stream.writeInt(u32, @bitCast(@as(f32, @floatCast(value.re))), big_endian);
                    try self.stream.writeInt(u32, @bitCast(@as(f32, @floatCast(value.im))), big_endian);
                },
                64 => {
                    try self.stream.writeByte(@backingInt(Marker.complex128));
                    try self.stream.writeInt(u64, @bitCast(value.re), big_endian);
                    try self.stream.writeInt(u64, @bitCast(value.im), big_endian);
                },
                else => @compileError("complex128 is the widest complex format: '" ++ @typeName(T) ++ "'"),
            }
            try self.valueDone();
        }

        fn writeTimestamp(self: *Self, timestamp: Timestamp) Error!void {
            const encoded = timestamp.encode() orelse return error.InvalidValue;
            try self.beginExt(encoded.len, @backingInt(ExtMarker.timestamp));
            try self.writeRaw(encoded.bytes[0..encoded.len]);
            try self.endExt();
        }

        fn writeApNumber(self: *Self, comptime T: type, number: T) Error!void {
            if (self.options.compatible_mode) return error.NotMsgpackCompatible;
            var start: usize = 0;
            while (start < number.mantissa.len and number.mantissa[start] == 0) : (start += 1) {}
            const mantissa = number.mantissa[start..];
            const exponent_size = ext.exponentSize(number.exponent);

            try self.beginExt(1 + exponent_size + mantissa.len, T.ext_code);
            try self.rawByte(number.flag());
            if (exponent_size > 0) {
                var buf: [8]u8 = undefined;
                try self.writeRaw(number.exponentBytes(&buf));
            }
            try self.writeRaw(mantissa);
            try self.endExt();
        }

        fn writeTypedArray(self: *Self, comptime T: type, array: T) Error!void {
            const E = T.Element;
            const elem = T.elem;
            const dims = if (array.dims.len == 0) &[_]u64{array.data.len} else array.dims;

            var count: u64 = 1;
            var largest_dim: u64 = 0;
            for (dims) |d| {
                count = std.math.mul(u64, count, d) catch return error.ValueTooLong;
                largest_dim = @max(largest_dim, d);
            }
            if (count != array.data.len) return error.InvalidValue;
            if (dims.len > 255) return error.ValueTooLong;
            if (self.options.compatible_mode) return error.NotMsgpackCompatible;

            const dim_code: u2 = if (largest_dim <= 0xff)
                0
            else if (largest_dim <= 0xffff)
                1
            else if (largest_dim <= 0xffffffff)
                2
            else
                3;
            const dim_size: usize = @as(usize, 1) << dim_code;
            const is_nd = dims.len > 3;
            const data_len = if (E == bool) (array.data.len + 7) / 8 else array.data.len * elem.size();
            const payload_len = 1 + @as(usize, @intFromBool(is_nd)) + dims.len * dim_size + data_len;
            const code: i8 = switch (dims.len) {
                1 => @backingInt(ExtMarker.num_1d_array),
                2 => @backingInt(ExtMarker.num_2d_array),
                3 => @backingInt(ExtMarker.num_3d_array),
                else => @backingInt(ExtMarker.num_nd_array),
            };

            var flag: u8 = (@as(u8, @backingInt(elem.kind)) << 6) | (@as(u8, elem.sizeCode().?) << 4);
            // uint8 and sint8 carry no byte order. uint8 with the
            // little-endian flag marks an array of booleans.
            if (E == bool) {
                flag |= 0x08;
            } else if (array.endian == .little and elem.size() > 1) {
                flag |= 0x08;
            }
            if (array.column_major) flag |= 0x04;
            flag |= dim_code;

            try self.beginExt(payload_len, code);
            try self.rawByte(flag);
            if (is_nd) try self.rawByte(@intCast(dims.len));
            for (dims) |d| {
                switch (dim_size) {
                    1 => try self.rawByte(@intCast(d)),
                    2 => try self.writeDim(u16, @intCast(d)),
                    4 => try self.writeDim(u32, @intCast(d)),
                    else => try self.writeDim(u64, d),
                }
            }

            if (E == bool) {
                var packed_bits: u8 = 0;
                var bit: usize = 0;
                for (array.data) |b| {
                    if (b) packed_bits |= @as(u8, 1) << @intCast(bit);
                    bit += 1;
                    if (bit == 8) {
                        try self.rawByte(packed_bits);
                        packed_bits = 0;
                        bit = 0;
                    }
                }
                if (bit > 0) try self.rawByte(packed_bits);
            } else {
                // Elements already in the wanted byte order are written in
                // one go.
                const swap = array.endian != native_endian;
                if (comptime isComplex(E)) {
                    for (array.data) |item| {
                        try self.writeScalar(item.re, swap);
                        try self.writeScalar(item.im, swap);
                    }
                } else if (!swap) {
                    try self.writeRaw(std.mem.sliceAsBytes(array.data));
                } else {
                    for (array.data) |item| try self.writeScalar(item, swap);
                }
            }
            try self.endExt();
        }

        /// Writes one dimension as a bare big-endian integer.
        fn writeDim(self: *Self, comptime T: type, dim: T) Error!void {
            try self.rawDone(@sizeOf(T));
            try self.stream.writeInt(T, dim, big_endian);
        }

        fn writeScalar(self: *Self, scalar: anytype, swap: bool) Error!void {
            if (!swap) {
                try self.writeRaw(std.mem.asBytes(&scalar));
                return;
            }
            var bytes = std.mem.toBytes(scalar);
            std.mem.reverse(u8, &bytes);
            try self.writeRaw(&bytes);
        }
    };
}
