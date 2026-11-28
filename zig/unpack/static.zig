//! Decoding into a Zig type.
//!
//! A map decodes into a struct, a tuple, a tagged union, or a hash map. An
//! array decodes into a slice, an array, a vector, or a tuple. The types in
//! `ext.zig` decode from their extension formats.
//!
//! Custom types take part with two optional methods:
//! ```
//! pub fn msgUnpack(allocator: Allocator, source: anytype, options: ParseOptions) !MyType
//! pub fn msgUnpackFromValue(allocator: Allocator, tree: Value, options: ParseOptions) !MyType
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const native_endian = @import("builtin").target.cpu.arch.endian();
const common = @import("../common.zig");
const ExtMarker = common.ExtMarker;
const ext = @import("../ext.zig");
const Ext = ext.Ext;
const Timestamp = ext.Timestamp;
const Complex = std.math.Complex;
const dynamic = @import("dynamic.zig");
const Value = dynamic.Value;
const ValueSource = dynamic.ValueSource;
const scanner_mod = @import("Scanner.zig");
const Scanner = scanner_mod.Scanner;
const Token = scanner_mod.Token;
const TokenType = scanner_mod.TokenType;
const AllocWhen = scanner_mod.AllocWhen;

/// A decoded value together with the arena that holds its allocations.
pub fn Parsed(comptime T: type) type {
    return struct {
        arena: *std.heap.ArenaAllocator,
        value: T,

        pub fn deinit(self: @This()) void {
            const arena = self.arena;
            arena.deinit();
            arena.child_allocator.destroy(arena);
        }
    };
}

pub const DuplicateFieldBehavior = enum {
    /// Keep the value of the first key.
    use_first,
    /// Let the last key win, as a Python dict does.
    use_last,
    @"error",
};

pub const ParseOptions = struct {
    /// What to do when a map has a key twice while decoding into a struct or
    /// a hash map.
    duplicate_field_behavior: DuplicateFieldBehavior = .@"error",

    /// Whether map keys that do not name a struct field are ignored.
    ignore_unknown_fields: bool = false,

    /// Whether payloads are copied into the result. `alloc_if_needed` lets a
    /// string reference the input, which is valid as long as the input
    /// outlives the result. A `Scanner.Reader` always copies, because its
    /// buffer is reused.
    allocate: AllocWhen = .alloc_if_needed,

    /// Limits and mode of the scanner that reads the bytes.
    scanner: Scanner.Options = .{},
};

/// The type of the scanner that a pointer to it refers to.
pub fn SourceOf(comptime Pointer: type) type {
    return @typeInfo(Pointer).pointer.child;
}

/// The errors of decoding from `Source`: a `Scanner`, a `Scanner.Reader`,
/// or a `ValueSource`.
pub fn ParseError(comptime Source: type) type {
    return Source.NextError || Source.AllocError || error{
        /// The next value is not of a type that `T` takes.
        UnexpectedToken,
        /// An int does not fit `T`.
        Overflow,
        /// A struct field without a default value is missing.
        MissingField,
        /// A map key does not name a struct field.
        UnknownField,
        /// A map has a key twice.
        DuplicateField,
        /// An ap_float is not exactly representable in the float type.
        LossyConversion,
        /// A string is not the name of a tag of the enum.
        UnknownEnumTag,
        /// An int is not a tag of the enum.
        InvalidEnumTag,
    };
}

/// How `source` delivers payloads. A `Scanner.Reader` reuses its buffer, so
/// its payloads are always copied.
pub fn allocWhen(source: anytype, options: ParseOptions) AllocWhen {
    if (@TypeOf(source) == *Scanner.Reader) return .alloc_always;
    return options.allocate;
}

/// Decodes one document. Nothing may follow it.
pub fn parseFromSlice(comptime T: type, allocator: Allocator, s: []const u8, options: ParseOptions) ParseError(Scanner)!Parsed(T) {
    var scanner = Scanner.initCompleteInput(allocator, s);
    defer scanner.deinit();
    return parseFromTokenSource(T, allocator, &scanner, options);
}

/// Decodes one document from a scanner. Nothing may follow it.
pub fn parseFromTokenSource(comptime T: type, allocator: Allocator, source: anytype, options: ParseOptions) ParseError(SourceOf(@TypeOf(source)))!Parsed(T) {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    source.setOptions(options.scanner);
    const value = try innerParse(T, arena.allocator(), source, options);
    const token = try source.nextAlloc(arena.allocator(), allocWhen(source, options));
    if (token != .end_of_document) return error.UnexpectedToken;

    return .{ .arena = arena, .value = value };
}

/// Decodes a tree into `T`. Allocations come from `allocator`, which is
/// usually an arena.
pub fn parseFromValue(comptime T: type, allocator: Allocator, tree: Value, options: ParseOptions) ParseError(ValueSource)!T {
    var source = ValueSource.init(allocator, tree);
    defer source.deinit();
    return innerParse(T, allocator, &source, options);
}

/// Decodes the next value of `source` into `T`. Types call it from their
/// `msgUnpack` method.
pub fn innerParse(comptime T: type, allocator: Allocator, source: anytype, options: ParseOptions) ParseError(SourceOf(@TypeOf(source)))!T {
    const when = allocWhen(source, options);

    if (comptime T == Value) return Value.parse(source, allocator, options);
    if (comptime T == Ext) {
        const token = try take(source, allocator, when);
        const payload = extPayload(token) orelse return error.UnexpectedToken;
        return .{ .code = payload.code, .data = try ownedCopy(allocator, payload.data, payload.owned, options) };
    }
    if (comptime T == Timestamp) {
        const token = try take(source, allocator, when);
        const data = officialExt(token, @backingInt(ExtMarker.timestamp)) orelse return error.UnexpectedToken;
        return Timestamp.decode(data) orelse return error.UnexpectedToken;
    }
    if (comptime T == ext.ApFloat or T == ext.ApDecimal) {
        const token = try take(source, allocator, when);
        const data = officialExt(token, T.ext_code) orelse return error.UnexpectedToken;
        const decoded = T.decode(data) orelse return error.UnexpectedToken;
        const owned = switch (token) {
            .allocated_ext => true,
            else => false,
        };
        return .{
            .negative = decoded.negative,
            .exponent = decoded.exponent,
            .mantissa = try ownedCopy(allocator, decoded.mantissa, owned, options),
        };
    }
    if (comptime isComplexType(T)) {
        const token = try take(source, allocator, when);
        return switch (token) {
            .complex => |c| .{ .re = @floatCast(c.re), .im = @floatCast(c.im) },
            else => error.UnexpectedToken,
        };
    }
    if (comptime ext.isTypedArray(T)) return parseTypedArray(T, allocator, source, options);

    if (comptime @TypeOf(source) == *ValueSource) {
        if (comptime std.meta.hasFn(T, "msgUnpackFromValue")) {
            const tree = (try source.nextValue()) orelse return error.UnexpectedToken;
            return T.msgUnpackFromValue(allocator, tree, options);
        }
    }
    if (comptime std.meta.hasFn(T, "msgUnpack")) return T.msgUnpack(allocator, source, options);

    switch (@typeInfo(T)) {
        .bool => return switch (try take(source, allocator, when)) {
            .boolean => |b| b,
            else => error.UnexpectedToken,
        },
        .int => return parseInt(T, try take(source, allocator, when)),
        .float => return parseFloat(T, try take(source, allocator, when)),
        .optional => |info| {
            if (try source.peekNextTokenType() == .nil) {
                _ = try take(source, allocator, when);
                return null;
            }
            return try innerParse(info.child, allocator, source, options);
        },
        .null => {
            if (try take(source, allocator, when) != .nil) return error.UnexpectedToken;
            return {};
        },
        .void => {
            try source.skipValue();
            return {};
        },
        .@"enum" => return parseEnum(T, try take(source, allocator, when)),
        .@"union" => return parseUnion(T, allocator, source, options),
        .@"struct" => |info| {
            if (comptime isHashMap(T)) return parseHashMap(T, allocator, source, options);
            if (info.is_tuple) return parseTuple(T, allocator, source, options);
            return parseStruct(T, allocator, source, options);
        },
        .pointer => |ptr_info| switch (ptr_info.size) {
            .slice => {
                if (ptr_info.child == u8) {
                    return stringSlice(T, allocator, try take(source, allocator, when), options);
                }
                return parseSlice(T, allocator, source, options);
            },
            .one => switch (@typeInfo(ptr_info.child)) {
                .array => return parseArrayPointer(T, allocator, source, options),
                else => {
                    const result = try allocator.create(ptr_info.child);
                    result.* = try innerParse(ptr_info.child, allocator, source, options);
                    return result;
                },
            },
            .many, .c => @compileError("unable to decode into a many-pointer or a C pointer: '" ++ @typeName(T) ++ "'"),
        },
        .array => return parseArray(T, allocator, source, options),
        .vector => return parseVector(T, allocator, source, options),
        else => @compileError("unable to decode into type '" ++ @typeName(T) ++ "'"),
    }
}

// Tokens

/// Reads the token of the next value. The end of the input is not a value.
fn take(source: anytype, allocator: Allocator, when: AllocWhen) !Token {
    const token = try source.nextAlloc(allocator, when);
    if (token == .end_of_document) return error.UnexpectedEndOfInput;
    return token;
}

/// Reads the token that closes a container.
fn expectEnd(source: anytype, allocator: Allocator, options: ParseOptions, comptime want: TokenType) !void {
    const token = try source.nextAlloc(allocator, allocWhen(source, options));
    if (token != want) return error.UnexpectedToken;
}

/// The payload of an ext token.
const ExtPayload = struct {
    code: i8,
    data: []const u8,
    owned: bool,
};

fn extPayload(token: Token) ?ExtPayload {
    return switch (token) {
        .ext => |e| .{ .code = e.code, .data = e.data, .owned = false },
        .allocated_ext => |e| .{ .code = e.code, .data = e.data, .owned = true },
        else => null,
    };
}

/// The data of an ext token with the official type `code`.
fn officialExt(token: Token, code: i8) ?[]const u8 {
    const payload = extPayload(token) orelse return null;
    return if (payload.code == code) payload.data else null;
}

/// The bytes of a str, bin, or ext token and whether they already belong to
/// the allocator.
const Bytes = struct {
    bytes: []const u8,
    owned: bool,
};

fn bytesOf(token: Token) ?Bytes {
    return switch (token) {
        .string => |s| .{ .bytes = s, .owned = false },
        .allocated_string => |s| .{ .bytes = s, .owned = true },
        .binary => |s| .{ .bytes = s, .owned = false },
        .allocated_binary => |s| .{ .bytes = s, .owned = true },
        .ext => |e| .{ .bytes = e.data, .owned = false },
        .allocated_ext => |e| .{ .bytes = e.data, .owned = true },
        else => null,
    };
}

/// Copies bytes into the result unless they already belong to the allocator
/// or the options allow a reference to the input.
fn ownedCopy(allocator: Allocator, bytes: []const u8, owned: bool, options: ParseOptions) Allocator.Error![]const u8 {
    if (owned or options.allocate == .alloc_if_needed) return bytes;
    return allocator.dupe(u8, bytes);
}

fn stringSlice(comptime T: type, allocator: Allocator, token: Token, options: ParseOptions) !T {
    const ptr_info = @typeInfo(T).pointer;
    const payload = bytesOf(token) orelse return error.UnexpectedToken;
    if (ptr_info.sentinel()) |sentinel| {
        // The sentinel takes a byte after the payload, so the result is a copy.
        const result = try allocator.allocSentinel(ptr_info.child, payload.bytes.len, sentinel);
        @memcpy(result, payload.bytes);
        return result;
    }
    // A mutable slice is always a copy, because the input is not writable.
    if (comptime !ptr_info.attrs.@"const") return allocator.dupe(ptr_info.child, payload.bytes);
    // A const slice references the input unless the options ask for a copy.
    // Bytes that the allocator already owns are returned as they are.
    if (!payload.owned and options.allocate == .alloc_always) return allocator.dupe(ptr_info.child, payload.bytes);
    return payload.bytes;
}

// Numbers

fn parseInt(comptime T: type, token: Token) !T {
    return switch (token) {
        .int => |n| std.math.cast(T, n) orelse error.Overflow,
        .uint => |n| std.math.cast(T, n) orelse error.Overflow,
        // An int beyond the 64-bit formats arrives as an apint.
        .ext, .allocated_ext => |e| blk: {
            const positive = e.code == @backingInt(ExtMarker.ap_pos_int);
            const is_apint = positive or e.code == @backingInt(ExtMarker.ap_neg_int);
            if (!is_apint) break :blk error.UnexpectedToken;
            break :blk ext.apintToInt(T, !positive, e.data) orelse error.Overflow;
        },
        else => error.UnexpectedToken,
    };
}

fn parseFloat(comptime T: type, token: Token) !T {
    return switch (token) {
        .float => |f| @floatCast(f),
        // A float wider than 64 bits arrives as an ap_float.
        .ext, .allocated_ext => blk: {
            const data = officialExt(token, ext.ApFloat.ext_code) orelse break :blk error.UnexpectedToken;
            const decoded = ext.ApFloat.decode(data) orelse break :blk error.UnexpectedToken;
            const number = ext.ApFloat{ .negative = decoded.negative, .exponent = decoded.exponent, .mantissa = decoded.mantissa };
            break :blk number.toFloat(T) orelse error.LossyConversion;
        },
        else => error.UnexpectedToken,
    };
}

fn parseEnum(comptime T: type, token: Token) !T {
    return switch (token) {
        .string, .allocated_string => |s| std.meta.stringToEnum(T, s) orelse error.UnknownEnumTag,
        .int => |n| parseEnumTag(T, n),
        .uint => |n| parseEnumTag(T, n),
        else => error.UnexpectedToken,
    };
}

// Containers

fn isComplexType(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct") return false;
    const fields = @typeInfo(T).@"struct".field_types;
    return fields.len == 2 and T == Complex(fields[0]);
}

fn isHashMap(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "KV") and @hasDecl(T, "getOrPut") and @hasDecl(T, "count");
}

/// Whether a map carries its allocator, as `std.StringHashMap` does.
fn isManagedMap(comptime H: type) bool {
    return @hasField(H, "allocator");
}

/// Reads an enum from the int value of its tag.
fn parseEnumTag(comptime T: type, value: anytype) !T {
    const Tag = @typeInfo(T).@"enum".tag_type;
    const narrowed = std.math.cast(Tag, value) orelse return error.InvalidEnumTag;
    return std.enums.fromInt(T, narrowed) orelse error.InvalidEnumTag;
}

fn parseUnion(comptime T: type, allocator: Allocator, source: anytype, options: ParseOptions) ParseError(SourceOf(@TypeOf(source)))!T {
    const info = @typeInfo(T).@"union";
    if (info.tag_type == null) {
        @compileError("unable to decode into an untagged union: '" ++ @typeName(T) ++ "'");
    }
    const when = allocWhen(source, options);
    const token = try take(source, allocator, when);
    if (token != .map_begin or token.map_begin != 1) return error.UnexpectedToken;
    const key_token = try take(source, allocator, when);
    const key: []const u8 = switch (key_token) {
        .string, .allocated_string => |s| s,
        else => return error.UnexpectedToken,
    };
    inline for (info.field_names, info.field_types) |name, field_type| {
        if (std.mem.eql(u8, key, name)) {
            if (field_type == void) {
                if (try take(source, allocator, when) != .nil) return error.UnexpectedToken;
                try expectEnd(source, allocator, options, .map_end);
                return @unionInit(T, name, {});
            }
            const field = try innerParse(field_type, allocator, source, options);
            try expectEnd(source, allocator, options, .map_end);
            return @unionInit(T, name, field);
        }
    }
    return error.UnknownField;
}

fn parseStruct(comptime T: type, allocator: Allocator, source: anytype, options: ParseOptions) ParseError(SourceOf(@TypeOf(source)))!T {
    const info = @typeInfo(T).@"struct";
    const when = allocWhen(source, options);
    const token = try take(source, allocator, when);
    if (token != .map_begin) return error.UnexpectedToken;
    const len = token.map_begin;

    var result: T = undefined;
    var seen: [info.field_types.len]bool = @splat(false);
    var count: usize = 0;
    while (count < len) : (count += 1) {
        const key_token = try take(source, allocator, when);
        // A key of another type than str names no field.
        const key: []const u8 = switch (key_token) {
            .string, .allocated_string => |s| s,
            else => "",
        };
        var matched = false;
        inline for (info.field_names, info.field_types, 0..) |name, field_type, index| {
            if (!matched and std.mem.eql(u8, key, name)) {
                matched = true;
                const duplicate = seen[index];
                if (duplicate) {
                    switch (options.duplicate_field_behavior) {
                        .@"error" => return error.DuplicateField,
                        .use_first => try source.skipValue(),
                        .use_last => @field(result, name) = try innerParse(field_type, allocator, source, options),
                    }
                } else {
                    @field(result, name) = try innerParse(field_type, allocator, source, options);
                    seen[index] = true;
                }
            }
        }
        if (!matched) {
            if (!options.ignore_unknown_fields) return error.UnknownField;
            try source.skipValue();
        }
    }
    try expectEnd(source, allocator, options, .map_end);

    // A field that is missing takes its default value, if it has one.
    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, field_type, attrs, index| {
        if (!seen[index]) {
            @field(result, name) = attrs.defaultValue(field_type) orelse return error.MissingField;
        }
    }
    return result;
}

fn parseTuple(comptime T: type, allocator: Allocator, source: anytype, options: ParseOptions) ParseError(SourceOf(@TypeOf(source)))!T {
    const info = @typeInfo(T).@"struct";
    const token = try take(source, allocator, allocWhen(source, options));
    if (token != .array_begin or token.array_begin != info.field_types.len) return error.UnexpectedToken;

    var result: T = undefined;
    inline for (info.field_names, info.field_types) |name, field_type| {
        @field(result, name) = try innerParse(field_type, allocator, source, options);
    }
    try expectEnd(source, allocator, options, .array_end);
    return result;
}

fn parseHashMap(comptime H: type, allocator: Allocator, source: anytype, options: ParseOptions) ParseError(SourceOf(@TypeOf(source)))!H {
    const kv_fields = @typeInfo(H.KV).@"struct".field_types;
    const K = kv_fields[0];
    const V = kv_fields[1];
    const token = try take(source, allocator, allocWhen(source, options));
    if (token != .map_begin) return error.UnexpectedToken;
    const len = token.map_begin;

    var map: H = if (comptime isManagedMap(H)) H.init(allocator) else .empty;
    errdefer deinitMap(H, &map, allocator);

    var count: usize = 0;
    while (count < len) : (count += 1) {
        const key = try innerParse(K, allocator, source, options);
        const value = try innerParse(V, allocator, source, options);
        if (comptime isManagedMap(H)) {
            if (options.duplicate_field_behavior == .use_last) {
                try map.put(key, value);
            } else {
                const slot = try map.getOrPut(key);
                if (slot.found_existing) {
                    if (options.duplicate_field_behavior == .@"error") return error.DuplicateField;
                    continue;
                }
                slot.value_ptr.* = value;
            }
        } else {
            if (options.duplicate_field_behavior == .use_last) {
                try map.put(allocator, key, value);
            } else {
                const slot = try map.getOrPut(allocator, key);
                if (slot.found_existing) {
                    if (options.duplicate_field_behavior == .@"error") return error.DuplicateField;
                    continue;
                }
                slot.value_ptr.* = value;
            }
        }
    }
    try expectEnd(source, allocator, options, .map_end);
    return map;
}

fn deinitMap(comptime H: type, map: *H, allocator: Allocator) void {
    if (comptime isManagedMap(H)) map.deinit() else map.deinit(allocator);
}

fn parseSlice(comptime T: type, allocator: Allocator, source: anytype, options: ParseOptions) ParseError(SourceOf(@TypeOf(source)))!T {
    const ptr_info = @typeInfo(T).pointer;
    const E = ptr_info.child;
    const token = try take(source, allocator, allocWhen(source, options));

    // A typed-array extension is a dense sequence of numbers.
    if (try typedArraySlice(T, token, allocator)) |slice| return slice;

    if (token != .array_begin) return error.UnexpectedToken;
    const len = token.array_begin;

    var items: std.ArrayList(E) = .empty;
    errdefer items.deinit(allocator);
    // The list grows with the values. A length that lies must not make the
    // decoder allocate for values that never come.
    var count: usize = 0;
    while (count < len) : (count += 1) {
        try items.append(allocator, try innerParse(E, allocator, source, options));
    }
    try expectEnd(source, allocator, options, .array_end);
    if (ptr_info.sentinel()) |sentinel| return items.toOwnedSliceSentinel(allocator, sentinel);
    return items.toOwnedSlice(allocator);
}

fn parseElements(comptime E: type, out: anytype, token: Token, allocator: Allocator, source: anytype, options: ParseOptions) ParseError(SourceOf(@TypeOf(source)))!void {
    if (token != .array_begin or token.array_begin != out.len) return error.UnexpectedToken;
    for (out) |*item| item.* = try innerParse(E, allocator, source, options);
    try expectEnd(source, allocator, options, .array_end);
}

fn parseArray(comptime T: type, allocator: Allocator, source: anytype, options: ParseOptions) ParseError(SourceOf(@TypeOf(source)))!T {
    const info = @typeInfo(T).array;
    if (comptime info.sentinel() != null) {
        @compileError("unable to decode into a sentinel-terminated array; use a slice: '" ++ @typeName(T) ++ "'");
    }
    const token = try take(source, allocator, allocWhen(source, options));

    // A fixed array of u8 also takes a str or a bin of the same length.
    if (info.child == u8) {
        if (bytesOf(token)) |payload| {
            if (payload.bytes.len != info.len) return error.UnexpectedToken;
            var result: T = undefined;
            @memcpy(result[0..info.len], payload.bytes);
            return result;
        }
    }

    var result: T = undefined;
    try parseElements(info.child, result[0..info.len], token, allocator, source, options);
    return result;
}

fn parseArrayPointer(comptime T: type, allocator: Allocator, source: anytype, options: ParseOptions) ParseError(SourceOf(@TypeOf(source)))!T {
    const ptr_info = @typeInfo(T).pointer;
    const Child = ptr_info.child;
    const info = @typeInfo(Child).array;
    const token = try take(source, allocator, allocWhen(source, options));

    if (info.child == u8) {
        if (bytesOf(token)) |payload| {
            if (payload.bytes.len != info.len) return error.UnexpectedToken;
            if (info.sentinel()) |sentinel| {
                const copy = try allocator.allocSentinel(u8, info.len, sentinel);
                @memcpy(copy, payload.bytes);
                return copy[0..info.len :sentinel];
            }
            // The array must stand on its own, so it is always a copy.
            const copy = try allocator.dupe(u8, payload.bytes);
            return copy[0..info.len];
        }
    }

    const result = try allocator.create(Child);
    try parseElements(info.child, result[0..info.len], token, allocator, source, options);
    return result;
}

fn parseVector(comptime T: type, allocator: Allocator, source: anytype, options: ParseOptions) ParseError(SourceOf(@TypeOf(source)))!T {
    const info = @typeInfo(T).vector;
    const token = try take(source, allocator, allocWhen(source, options));
    var result: [info.len]info.child = undefined;
    try parseElements(info.child, &result, token, allocator, source, options);
    return result;
}

// Typed arrays

fn parseTypedArray(comptime T: type, allocator: Allocator, source: anytype, options: ParseOptions) ParseError(SourceOf(@TypeOf(source)))!T {
    const token = try take(source, allocator, allocWhen(source, options));
    const payload = extPayload(token) orelse return error.UnexpectedToken;
    const header = ext.TypedArrayHeader.decode(payload.code, payload.data) orelse return error.UnexpectedToken;
    const data = try decodeElements(T.Element, header, allocator);
    const dims = try allocator.alloc(u64, header.ndim);
    for (dims, 0..) |*dim, index| dim.* = header.dim(index);
    // The data is in native order now, so it is written big-endian by default.
    return .{ .data = data, .dims = dims, .column_major = header.column_major };
}

/// Decodes the elements of a typed array into native values. Returns null when
/// `T` is not an element type or the array does not hold exactly that type.
fn typedArraySlice(comptime T: type, token: Token, allocator: Allocator) !?T {
    const ptr_info = @typeInfo(T).pointer;
    const E = ptr_info.child;
    const elem = comptime ext.elemInfo(E);
    const want = elem orelse return null;
    if (ptr_info.sentinel() != null) return null;
    const payload = extPayload(token) orelse return null;
    const header = ext.TypedArrayHeader.decode(payload.code, payload.data) orelse return null;
    // Only a one-dimensional array of exactly this element type reads as a slice.
    if (header.ndim != 1) return null;
    if (E != bool and (header.bools or header.elem.kind != want.kind or header.elem.bits != want.bits)) return null;
    if (E == bool and !header.bools) return null;
    return try decodeElements(E, header, allocator);
}

/// Reads the elements of a typed-array payload into native values.
pub fn decodeElements(comptime E: type, header: ext.TypedArrayHeader, allocator: Allocator) error{ OutOfMemory, UnexpectedToken }![]E {
    const elem = comptime ext.elemInfo(E);
    const want = elem orelse return error.UnexpectedToken;
    const count = std.math.cast(usize, header.elemCount() orelse return error.UnexpectedToken) orelse return error.UnexpectedToken;
    const out = try allocator.alloc(E, count);

    if (E == bool) {
        if (!header.bools) return error.UnexpectedToken;
        for (out, 0..) |*item, index| {
            item.* = header.data[index / 8] & (@as(u8, 1) << @intCast(index % 8)) != 0;
        }
        return out;
    }
    if (header.bools) return error.UnexpectedToken;
    if (header.elem.kind != want.kind or header.elem.bits != want.bits) return error.UnexpectedToken;

    const swap = header.endian != native_endian;
    const scalar_size = want.bits / 8;
    const item_size = header.elem.size();
    for (out, 0..) |*item, index| {
        const bytes = header.data[index * item_size ..][0..item_size];
        if (want.kind == .complex) {
            const F = @typeInfo(E).@"struct".field_types[0];
            item.re = readScalar(F, bytes[0..scalar_size], swap);
            item.im = readScalar(F, bytes[scalar_size..][0..scalar_size], swap);
        } else {
            item.* = readScalar(E, bytes[0..scalar_size], swap);
        }
    }
    return out;
}

/// Reads one scalar, which the wire stores in `@sizeOf(F)` bytes.
fn readScalar(comptime F: type, bytes: []const u8, swap: bool) F {
    var buf: [@sizeOf(F)]u8 = undefined;
    @memcpy(&buf, bytes);
    if (swap) std.mem.reverse(u8, &buf);
    const Bits = @Int(.unsigned, @bitSizeOf(F));
    return @bitCast(std.mem.readInt(Bits, buf[0..@sizeOf(Bits)], .native));
}
