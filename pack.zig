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

/// The errors of packing. `WriteFailed` is the only one that a writer
/// reports; the writer holds the cause.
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

/// Options of `pack`, of `packAlloc`, and of a `WriteStream`.
pub const PackOptions = struct {
    /// How byte slices are encoded. With `.auto` a slice is checked for
    /// UTF-8 first, which costs about half a nanosecond per byte.
    bytes: BytesFormat = .auto,

    /// Emit apint or ap_float when that takes fewer bytes than the int or
    /// float format. Off by default, so output stays byte-identical to
    /// MessagePack.
    compact: bool = false,

    /// Restrict the output to what vanilla MessagePack understands:
    /// - `0xd4`, `0xd5`, and `0xd8` are never written. `0xd6` and `0xd7`
    ///   appear only as the fixext 4 and fixext 8 of MessagePack.
    /// - Timestamps use the MessagePack layout.
    /// - Ints beyond 64 bits, complex numbers, ap_float, ap_decimal, and
    ///   typed arrays are errors.
    /// - A float wider than 64 bits is written as float64 when that is exact.
    /// - An extension with a negative type code is an error unless it is a
    ///   timestamp. Any other extension is written as ext 8 or larger.
    compatible_mode: bool = false,

    /// Whether struct fields that hold `null` optionals are written.
    emit_null_optional_fields: bool = true,

    /// Use the str 8 format for strings of 32 to 255 bytes. The first
    /// MessagePack specification has no str 8; there such a string is str
    /// 16.
    str8: bool = true,
};

/// Number of container levels a stream from `writeStream` can track.
pub const default_max_depth: usize = 256;

/// Bytes an extension header takes for a payload of `len` bytes.
fn extOverhead(len: usize) usize {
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
///
/// Fails with `error.OutOfMemory` when the buffer cannot grow.
pub fn packAlloc(allocator: Allocator, v: anytype, options: PackOptions) (Error || Allocator.Error)![]u8 {
    var allocating = Writer.Allocating.init(allocator);
    errdefer allocating.deinit();
    pack(v, options, &allocating.writer) catch |err| switch (err) {
        // An allocating writer fails only when it cannot grow.
        error.WriteFailed => return error.OutOfMemory,
        else => |other| return other,
    };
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
/// `WriteStream(n).init` creates one that tracks `n`.
pub fn writeStream(writer: *Writer, options: PackOptions) WriteStream(default_max_depth) {
    return WriteStream(default_max_depth).init(writer, options);
}

/// Writes MessagePack++ values to a `std.Io.Writer`.
///
/// The calls must follow this grammar:
/// ```
///  <value> = nil | bool | number | string | binary
///          | beginArray ( <value> )* endArray
///          | beginMap ( mapKey <value> )* endMap
///          | beginExt ( writeRaw )* endExt
///          | write
/// ```
/// A mistake is reported as an error, never as a panic, because this code also
/// runs inside the Python extension. The error comes before anything of the
/// value at fault is written.
///
/// A stream keeps its open containers on the stack: `WriteStream(n)` is
/// `16 * n` bytes large, and `write` of a value that is nested `d` deep uses
/// `d` stack frames. `writeStream` tracks 256 levels, as the deserializer
/// allows by default.
pub fn WriteStream(comptime max_depth: usize) type {
    comptime {
        if (max_depth == 0) @compileError("a WriteStream has to be able to track a container");
    }
    return WriteStreamOver([max_depth]Container);
}

/// What is left to write in an open container: elements for arrays, keys
/// and values for maps, and bytes for extensions.
pub const Container = struct {
    remaining: u64,
    kind: Kind,
};

/// The kind of an open container.
pub const Kind = enum { array, map, ext };

/// A stream like `WriteStream(n)` keeps its open containers in an array of
/// `n`. A stream whose record is a slice, `WriteStreamOver([]Container)`,
/// takes the depth from the caller, who sets `nesting` before the first
/// container and may hand it a longer slice as the nesting grows. The
/// Python wrapper does that, so that a Python structure is never too deep
/// for the stream itself.
pub fn WriteStreamOver(comptime Stack: type) type {
    comptime {
        if (@typeInfo(Stack) != .array and @typeInfo(Stack) != .pointer) @compileError("the record of a WriteStream is an array or a slice of Container");
    }
    return struct {
        const Self = @This();

        options: PackOptions,
        stream: *Writer,
        /// Open containers, innermost last. A stream that tracks a slice
        /// tracks nothing until the slice is set.
        nesting: Stack = if (@typeInfo(Stack) == .array) undefined else &.{},
        depth: usize = 0,

        /// Creates a stream that writes to `stream`.
        pub fn init(stream: *Writer, options: PackOptions) Self {
            return .{ .options = options, .stream = stream };
        }

        fn top(self: *Self) ?*Container {
            return if (self.depth == 0) null else &self.nesting[self.depth - 1];
        }

        /// Accounts for a value of the enclosing container, before anything
        /// of the value is written.
        fn valueStart(self: *Self) Error!void {
            const container = self.top() orelse return;
            if (container.remaining == 0) return error.ExtraValues;
            container.remaining -= 1;
        }

        /// Accounts for payload bytes of the enclosing extension.
        fn rawDone(self: *Self, len: usize) Error!void {
            const container = self.top() orelse return;
            if (len > container.remaining) return error.ExtraValues;
            container.remaining -= len;
        }

        /// Opens a container, before its header is written. Nothing changes
        /// when the record is full.
        fn push(self: *Self, container: Container) Error!void {
            self.nesting[self.depth] = container;
            self.depth += 1;
        }

        /// Closes the innermost container, which has to be of `kind` and
        /// complete.
        fn pop(self: *Self, kind: Kind) Error!void {
            if (self.depth == 0) return error.UnbalancedContainer;
            const container = &self.nesting[self.depth - 1];
            if (container.kind != kind) return error.UnbalancedContainer;
            if (container.remaining != 0) return error.MissingValues;
            self.depth -= 1;
        }

        /// Accounts for a container of the enclosing one and opens it.
        fn open(self: *Self, container: Container) Error!void {
            // The count is not taken unless the container can be opened.
            if (self.depth == self.nesting.len) return error.NestingTooDeep;
            try self.valueStart();
            self.push(container) catch unreachable;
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

        /// Begins an array of `length` elements. Write them, then call
        /// `endArray`.
        pub fn beginArray(self: *Self, length: usize) Error!void {
            if (length > std.math.maxInt(u32)) return error.ValueTooLong;
            try self.open(.{ .remaining = length, .kind = .array });
            try self.writeLength(@backingInt(Marker.fixArray), .array16, .array32, length);
        }

        /// Ends the innermost array, which must hold all its elements.
        pub fn endArray(self: *Self) Error!void {
            try self.pop(.array);
        }

        /// Begins a map of `length` key-value pairs. Write each key with
        /// `mapKey`, then the value of that key, and call `endMap` at the end.
        pub fn beginMap(self: *Self, length: usize) Error!void {
            if (length > std.math.maxInt(u32)) return error.ValueTooLong;
            try self.open(.{ .remaining = 2 * @as(u64, length), .kind = .map });
            try self.writeLength(@backingInt(Marker.fixMap), .map16, .map32, length);
        }

        /// Ends the innermost map, which must hold all its keys and values.
        pub fn endMap(self: *Self) Error!void {
            try self.pop(.map);
        }

        /// Writes a key of the map. Follow it with the value of the key.
        pub fn mapKey(self: *Self, key: []const u8) Error!void {
            try self.writeString(key);
        }

        /// Begins an extension of `length` payload bytes with type `code`.
        /// Write the bytes with `writeRaw`, then call `endExt`.
        pub fn beginExt(self: *Self, length: u64, code: i8) Error!void {
            const timestamp = @backingInt(ExtMarker.timestamp);
            var header: [10]u8 = undefined;
            var len: usize = 0;
            if (self.options.compatible_mode) {
                if (code < 0 and code != timestamp) return error.NotMsgpackCompatible;
                // MessagePack has its own layout for timestamps.
                if (code == timestamp) switch (length) {
                    2 => {
                        // The 16-bit format has no vanilla layout of its
                        // own; ext 8 is the shape that vanilla reads.
                        header[0..3].* = .{ 0xc7, 0x02, 0xff };
                        len = 3;
                    },
                    4 => {
                        header[0..2].* = .{ 0xd6, 0xff };
                        len = 2;
                    },
                    8 => {
                        header[0..2].* = .{ 0xd7, 0xff };
                        len = 2;
                    },
                    12 => {
                        header[0..3].* = .{ 0xc7, 0x0c, 0xff };
                        len = 3;
                    },
                    else => return error.NotMsgpackCompatible,
                };
            } else if (length < 16 and code >= -8 and code < 8) {
                // fixext, which MessagePack++ gives a variable length.
                const nibbles: u8 = (@as(u8, @intCast(length)) << 4) | (@as(u8, @bitCast(code)) & 0x0f);
                header[0..2].* = .{ @backingInt(Marker.fixExt), nibbles };
                len = 2;
            }
            if (len == 0) {
                const type_byte: u8 = @bitCast(code);
                if (length < 0x100) {
                    header[0..3].* = .{ @backingInt(Marker.ext8), @intCast(length), type_byte };
                    len = 3;
                } else if (length < 0x10000) {
                    header[0] = @backingInt(Marker.ext16);
                    std.mem.writeInt(u16, header[1..3], @intCast(length), big_endian);
                    header[3] = type_byte;
                    len = 4;
                } else if (length <= std.math.maxInt(u32)) {
                    header[0] = @backingInt(Marker.ext32);
                    std.mem.writeInt(u32, header[1..5], @intCast(length), big_endian);
                    header[5] = type_byte;
                    len = 6;
                } else {
                    if (self.options.compatible_mode) return error.NotMsgpackCompatible;
                    header[0] = @backingInt(Marker.ext64);
                    std.mem.writeInt(u64, header[1..9], length, big_endian);
                    header[9] = type_byte;
                    len = 10;
                }
            }
            try self.open(.{ .remaining = length, .kind = .ext });
            try self.stream.writeAll(header[0..len]);
        }

        /// Ends the innermost extension, which must hold all its bytes.
        pub fn endExt(self: *Self) Error!void {
            try self.pop(.ext);
        }

        /// Writes payload bytes of the extension that is open. Outside an
        /// extension it writes bytes that are not counted as a value.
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

        /// Writes an extension of `code` with `data` as its payload.
        pub fn writeExt(self: *Self, code: i8, data: []const u8) Error!void {
            try self.beginExt(data.len, code);
            try self.writeRaw(data);
            try self.endExt();
        }

        // Strings and binary

        /// Writes a str of `string`. The bytes are not validated as UTF-8.
        pub fn writeString(self: *Self, string: []const u8) Error!void {
            const length = string.len;
            if (length > std.math.maxInt(u32)) return error.ValueTooLong;
            try self.valueStart();
            if (length < 32) {
                try self.stream.writeByte(@backingInt(Marker.fixStr) | @as(u8, @intCast(length)));
            } else if (length < 0x100 and self.options.str8) {
                try self.stream.writeAll(&.{ @backingInt(Marker.str8), @intCast(length) });
            } else if (length < 0x10000) {
                try self.stream.writeByte(@backingInt(Marker.str16));
                try self.stream.writeInt(u16, @intCast(length), big_endian);
            } else {
                try self.stream.writeByte(@backingInt(Marker.str32));
                try self.stream.writeInt(u32, @intCast(length), big_endian);
            }
            try self.stream.writeAll(string);
        }

        /// Writes a bin of `bytes`.
        pub fn writeBinary(self: *Self, bytes: []const u8) Error!void {
            const length = bytes.len;
            if (self.options.compatible_mode and length > std.math.maxInt(u32)) return error.NotMsgpackCompatible;
            try self.valueStart();
            if (length < 0x100) {
                try self.stream.writeAll(&.{ @backingInt(Marker.bin8), @intCast(length) });
            } else if (length < 0x10000) {
                try self.stream.writeByte(@backingInt(Marker.bin16));
                try self.stream.writeInt(u16, @intCast(length), big_endian);
            } else if (length <= std.math.maxInt(u32)) {
                try self.stream.writeByte(@backingInt(Marker.bin32));
                try self.stream.writeInt(u32, @intCast(length), big_endian);
            } else {
                try self.stream.writeByte(@backingInt(Marker.bin64));
                try self.stream.writeInt(u64, length, big_endian);
            }
            try self.stream.writeAll(bytes);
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
                    try self.valueStart();
                    try self.stream.writeByte(if (value) @backingInt(Marker.true) else @backingInt(Marker.false));
                },
                .null => {
                    try self.valueStart();
                    try self.stream.writeByte(@backingInt(Marker.null));
                },
                .optional => {
                    if (value) |payload| return self.write(payload);
                    try self.valueStart();
                    try self.stream.writeByte(@backingInt(Marker.null));
                },
                // A value of type `void` holds nothing. A field of that type
                // is left out of a map; anywhere else it is nil.
                .void => {
                    try self.valueStart();
                    try self.stream.writeByte(@backingInt(Marker.null));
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
                // An enum literal is written by name, like a tag that an enum declares.
                .enum_literal => return self.writeString(@tagName(value)),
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
                            try self.mapKey(@tagName(tag));
                            if (@TypeOf(payload) == void) {
                                try self.valueStart();
                                try self.stream.writeByte(@backingInt(Marker.null));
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
                        // A field of type `void` holds nothing and is left out.
                        if (comptime field_type == void) continue;
                        if (comptime isOptional(field_type)) {
                            if (emit_nulls or @field(value, name) != null) count += 1;
                        } else {
                            count += 1;
                        }
                    }
                    try self.beginMap(count);
                    inline for (info.field_names, info.field_types) |name, field_type| {
                        if (comptime field_type == void) continue;
                        if (comptime isOptional(field_type)) {
                            if (!emit_nulls and @field(value, name) == null) {
                                // An option drops the field; the loop is
                                // unrolled, so this is not a `continue`.
                            } else {
                                try self.mapKey(name);
                                try self.write(@field(value, name));
                            }
                        } else {
                            try self.mapKey(name);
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
                try self.write(entry.key_ptr.*);
                try self.write(entry.value_ptr.*);
            }
            return self.endMap();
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
            try self.valueStart();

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
                try self.valueStart();
                if (comptime bits == 32) {
                    try self.stream.writeByte(@backingInt(Marker.float32));
                    try self.stream.writeInt(u32, @bitCast(value), big_endian);
                } else {
                    try self.stream.writeByte(@backingInt(Marker.float64));
                    try self.stream.writeInt(u64, @bitCast(value), big_endian);
                }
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
            try self.valueStart();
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
        }

        fn writeTimestamp(self: *Self, timestamp: Timestamp) Error!void {
            const encoded = timestamp.encode() orelse return error.InvalidValue;
            try self.beginExt(encoded.len, @backingInt(ExtMarker.timestamp));
            try self.writeRaw(encoded.bytes[0..encoded.len]);
            try self.endExt();
        }

        /// Writes the timestamp in a format of the caller's choosing, for a
        /// value whose type asks for one, like a date. Returns
        /// `error.InvalidValue` when the timestamp does not fit the format.
        pub fn writeTimestampAs(self: *Self, timestamp: Timestamp, format: Timestamp.Format) Error!void {
            const encoded = timestamp.encodeAs(format) orelse return error.InvalidValue;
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
                // Elements of one byte have no byte order. Any others are
                // written in one go when they already have the wanted order,
                // and byte-swapped a block at a time otherwise.
                const swap = array.endian != native_endian and comptime elem.size() > 1;
                if (!swap) {
                    try self.writeRaw(std.mem.sliceAsBytes(array.data));
                } else {
                    var block: SwapBlock(E) = .{};
                    var i: usize = 0;
                    while (i < array.data.len) {
                        const n = @min(array.data.len - i, block.capacity());
                        try self.writeRaw(block.fill(array.data[i..], n));
                        i += n;
                    }
                }
            }
            try self.endExt();
        }

        /// Writes one dimension as a bare big-endian integer.
        fn writeDim(self: *Self, comptime T: type, dim: T) Error!void {
            try self.rawDone(@sizeOf(T));
            try self.stream.writeInt(T, dim, big_endian);
        }
    };
}

/// Whether `T` is a `std.math.Complex(F)`.
fn isComplex(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    const fields = @typeInfo(T).@"struct".field_types;
    if (fields.len != 2) return false;
    return T == Complex(fields[0]);
}

/// A block of elements in the byte order of the wire, for writing an array
/// whose elements need a byte swap. Swapping a block and writing it in one
/// go is much faster than a writer call per element.
fn SwapBlock(comptime E: type) type {
    return struct {
        const Self = @This();

        bytes: [4096]u8 align(@alignOf(E)) = undefined,

        /// How many elements fit in the block.
        fn capacity(self: *const Self) usize {
            return self.bytes.len / @sizeOf(E);
        }

        /// Copies the first `n` elements of `data` into the block in the
        /// other byte order, and returns their bytes.
        fn fill(self: *Self, data: []const E, n: usize) []const u8 {
            const out: []E = @alignCast(std.mem.bytesAsSlice(E, self.bytes[0 .. n * @sizeOf(E)]));
            @memcpy(out, data[0..n]);
            if (comptime isComplex(E)) {
                // The real and the imaginary part swap separately.
                for (out) |*item| {
                    item.re = byteSwap(item.re);
                    item.im = byteSwap(item.im);
                }
            } else {
                for (out) |*item| item.* = byteSwap(item.*);
            }
            return self.bytes[0 .. n * @sizeOf(E)];
        }
    };
}

fn byteSwap(scalar: anytype) @TypeOf(scalar) {
    const T = @TypeOf(scalar);
    return switch (@typeInfo(T)) {
        .float => @bitCast(@byteSwap(@as(@Int(.unsigned, @bitSizeOf(T)), @bitCast(scalar)))),
        else => @byteSwap(scalar),
    };
}
