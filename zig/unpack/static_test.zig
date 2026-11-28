//! Tests for decoding into Zig types.
//!
//! Most cases round-trip: a value is encoded, decoded as its own type, and
//! compared with the original. Documents written as hex come from
//! msgpack-python 1.2.4 or from the specification.

const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;
const unpack = @import("../unpack.zig");
const pack = @import("../pack.zig");
const ext = @import("../ext.zig");
const Complex = std.math.Complex;
const TypedArray = ext.TypedArray;
const Options = unpack.ParseOptions;

const allocator = std.testing.allocator;

fn decode(hex: []const u8) ![]u8 {
    const doc = try allocator.alloc(u8, hex.len / 2);
    errdefer allocator.free(doc);
    _ = try std.fmt.hexToBytes(doc, hex);
    return doc;
}

/// Compares two values of the same type by what they hold. Slices and arrays
/// compare by their elements, and so do pointers to arrays.
fn same(a: anytype, b: @TypeOf(a)) bool {
    switch (@typeInfo(@TypeOf(a))) {
        .pointer => |ptr_info| switch (ptr_info.size) {
            .slice => {
                if (a.len != b.len) return false;
                for (a, b) |x, y| {
                    if (!same(x, y)) return false;
                }
                return true;
            },
            .one => return switch (@typeInfo(ptr_info.child)) {
                .array => same(a.*, b.*),
                else => a == b,
            },
            else => return a == b,
        },
        .optional => {
            if (a == null or b == null) return a == null and b == null;
            return same(a.?, b.?);
        },
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (!same(@field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            switch (a) {
                inline else => |payload, tag| return same(payload, @field(b, @tagName(tag))),
            }
        },
        .array => {
            for (a, b) |x, y| {
                if (!same(x, y)) return false;
            }
            return true;
        },
        .vector => return @reduce(.And, a == b),
        // The sign of a zero survives a round trip.
        .float => return a == b and std.math.signbit(a) == std.math.signbit(b),
        .void => return true,
        else => return a == b,
    }
}

/// Encodes a typed array, decodes it, and compares the data, and the
/// dimensions when the original states them.
fn expectArrayRoundTrip(comptime T: type, v: T) !void {
    const bytes = try pack.packAlloc(allocator, v, .{});
    defer allocator.free(bytes);
    const parsed = try unpack.parseFromSlice(T, allocator, bytes, .{});
    defer parsed.deinit();
    try expectEqualSlices(T.Element, v.data, parsed.value.data);
    if (v.dims.len > 0) try expectEqualSlices(u64, v.dims, parsed.value.dims);
}

/// Encodes `v`, decodes it as `T`, and compares the two.
fn expectRoundTrip(comptime T: type, v: T) !void {
    const bytes = try pack.packAlloc(allocator, v, .{});
    defer allocator.free(bytes);
    const parsed = try unpack.parseFromSlice(T, allocator, bytes, .{});
    defer parsed.deinit();
    if (!same(v, parsed.value)) {
        std.debug.print("\nround trip of {any} gave {any}\n", .{ v, parsed.value });
        return error.TestUnexpectedResult;
    }
}

fn expectDocOptions(comptime T: type, doc_hex: []const u8, options: Options, expected: T) !void {
    const doc = try decode(doc_hex);
    defer allocator.free(doc);
    const parsed = try unpack.parseFromSlice(T, allocator, doc, options);
    defer parsed.deinit();
    if (!same(expected, parsed.value)) {
        std.debug.print("\ndecoding {s} as {s} gave {any}, expected {any}\n", .{ doc_hex, @typeName(T), parsed.value, expected });
        return error.TestUnexpectedResult;
    }
}

fn expectDoc(comptime T: type, doc_hex: []const u8, expected: T) !void {
    return expectDocOptions(T, doc_hex, .{}, expected);
}

fn expectErrorDoc(comptime T: type, doc_hex: []const u8, options: Options, expected: anyerror) !void {
    const doc = try decode(doc_hex);
    defer allocator.free(doc);
    try expectError(expected, unpack.parseFromSlice(T, allocator, doc, options));
}

test "parse: integers" {
    try expectRoundTrip(i8, std.math.minInt(i8));
    try expectRoundTrip(i8, -1);
    try expectRoundTrip(i8, 127);
    try expectRoundTrip(u8, 0);
    try expectRoundTrip(u8, 255);
    try expectRoundTrip(i16, std.math.minInt(i16));
    try expectRoundTrip(u16, 65535);
    try expectRoundTrip(i32, std.math.minInt(i32));
    try expectRoundTrip(u32, 4294967295);
    try expectRoundTrip(i64, std.math.minInt(i64));
    try expectRoundTrip(i64, std.math.maxInt(i64));
    try expectRoundTrip(u64, std.math.maxInt(u64));
    try expectRoundTrip(u64, 1 << 63);
    try expectRoundTrip(usize, 12345);
    try expectRoundTrip(isize, -12345);
    try expectRoundTrip(u1, 1);
    try expectRoundTrip(u7, 100);

    // Beyond 64 bits the value travels as an apint.
    try expectRoundTrip(i128, @as(i128, 1) << 100);
    try expectRoundTrip(i128, -(1 << 100) - 5);
    try expectRoundTrip(u128, std.math.maxInt(u128));
    try expectRoundTrip(i2049, -(1 << 2000) + 7);
    try expectRoundTrip(u2049, (1 << 2048) + 1);
    try expectDoc(i128, "D89E010000000000000000", @as(i128, 1) << 64);

    // Any int format decodes into any int type that holds the value.
    try expectDoc(i32, "CCFF", 255);
    try expectDoc(i64, "D0FF", -1);
    try expectDoc(u16, "CDFFFF", 65535);
    try expectDoc(i128, "CFFFFFFFFFFFFFFFFF", @as(i128, 0xffffffffffffffff));
    // A negative value never fits an unsigned type.
    try expectErrorDoc(u32, "D2FFFFFFFF", .{}, error.Overflow);
    try expectErrorDoc(u64, "D38000000000000000", .{}, error.Overflow);

    try expectErrorDoc(i8, "CC80", .{}, error.Overflow);
    try expectErrorDoc(u8, "D0FF", .{}, error.Overflow);
    try expectErrorDoc(u8, "CD0100", .{}, error.Overflow);
    try expectErrorDoc(i64, "CF8000000000000000", .{}, error.Overflow);
    try expectErrorDoc(i32, "D88D8000000000000001", .{}, error.Overflow);
    try expectErrorDoc(i32, "CB3FF0000000000000", .{}, error.UnexpectedToken);
    try expectErrorDoc(i32, "C0", .{}, error.UnexpectedToken);
    try expectErrorDoc(i32, "A131", .{}, error.UnexpectedToken);
}

test "parse: floats" {
    try expectRoundTrip(f16, 1.5);
    try expectRoundTrip(f32, 12.34);
    try expectRoundTrip(f64, 12.34);
    try expectRoundTrip(f128, 1.5);
    try expectRoundTrip(f64, 0.1);
    try expectRoundTrip(f32, std.math.inf(f32));
    try expectRoundTrip(f64, -0.0);

    // A float 32 is widened exactly and a float 64 is narrowed by rounding.
    try expectDoc(f64, "CA414570A4", @as(f64, @as(f32, 12.34)));
    try expectDoc(f32, "CB4028AE147AE147AE", @as(f32, 12.34));
    try expectDoc(f64, "CB8000000000000000", -0.0);

    // An ap_float decodes only when that is exact.
    try expectDoc(f64, "D82C3F03", 1.5);
    try expectDoc(f16, "D82C3F03", 1.5);
    const tenth = try pack.packAlloc(allocator, @as(f128, 0.1), .{});
    defer allocator.free(tenth);
    {
        const parsed = try unpack.parseFromSlice(f128, allocator, tenth, .{});
        defer parsed.deinit();
        try expectEqual(@as(f128, 0.1), parsed.value);
    }
    try expectError(error.LossyConversion, unpack.parseFromSlice(f64, allocator, tenth, .{}));
    try expectErrorDoc(i64, "D82C3F03", .{}, error.UnexpectedToken);
}

test "parse: bool, optional, and null" {
    try expectDoc(bool, "C3", true);
    try expectDoc(bool, "C2", false);
    try expectErrorDoc(bool, "01", .{}, error.UnexpectedToken);
    try expectDoc(?u8, "C0", null);
    try expectDoc(?u8, "2A", 42);
    try expectRoundTrip(?u8, null);
    try expectRoundTrip(?u8, 42);
    try expectRoundTrip(?[]const u8, "text");
    // void skips the value.
    try expectDoc(void, "920102", {});
    try expectDoc(void, "C0", {});
}

test "parse: strings and binary" {
    try expectRoundTrip([]const u8, "hello");
    try expectRoundTrip([]const u8, "");
    try expectRoundTrip([]const u8, "héllo");
    var mutable_text = "hello".*;
    try expectRoundTrip([]u8, &mutable_text);
    try expectRoundTrip([:0]const u8, "hello");
    try expectRoundTrip([:0]u8, &mutable_text);
    // Binary reads as bytes too.
    try expectDoc([]const u8, "C403616263", "abc");

    // A const slice references the input, unless the options ask for a copy.
    const doc = try decode("A568656C6C6F");
    defer allocator.free(doc);
    {
        const parsed = try unpack.parseFromSlice([]const u8, allocator, doc, .{});
        defer parsed.deinit();
        try expect(parsed.value.ptr == doc[1..].ptr);
    }
    {
        const parsed = try unpack.parseFromSlice([]const u8, allocator, doc, .{ .allocate = .alloc_always });
        defer parsed.deinit();
        try expect(parsed.value.ptr != doc[1..].ptr);
    }
    {
        // A mutable slice is always a copy.
        const parsed = try unpack.parseFromSlice([]u8, allocator, doc, .{});
        defer parsed.deinit();
        try expect(parsed.value.ptr != doc[1..].ptr);
    }

    try expectDoc([5]u8, "A568656C6C6F", "hello".*);
    try expectDoc([3]u8, "C403616263", "abc".*);
    try expectErrorDoc([4]u8, "A3616263", .{}, error.UnexpectedToken);
    try expectDoc(*const [5]u8, "A568656C6C6F", "hello");
    try expectDoc(*const [5:0]u8, "A568656C6C6F", "hello");

    {
        const parsed = try unpack.parseFromSlice(*u8, allocator, "\x2a", .{});
        defer parsed.deinit();
        try expectEqual(@as(u8, 42), parsed.value.*);
    }
}

test "parse: arrays, slices, and tuples" {
    try expectRoundTrip([3]i32, .{ 1, 2, 3 });
    try expectRoundTrip([0]i32, .{});
    try expectRoundTrip([]const i32, &.{ 1, 2, 3 });
    try expectRoundTrip([]const i32, &.{});
    try expectRoundTrip([]const u32, &.{ 1, 2, 3 });
    try expectRoundTrip([]const []const u8, &.{ "a", "bc" });
    try expectRoundTrip([]const [2]u8, &.{ .{ 1, 2 }, .{ 3, 4 } });
    try expectRoundTrip([]const ?u8, &.{ 1, null, 3 });
    try expectRoundTrip(struct { i32, []const u8, bool }, .{ 1, "a", true });
    try expectDoc([2]i32, "92012A", .{ 1, 42 });

    var mutable = [_]i32{ 1, 2, 3 };
    try expectRoundTrip([]i32, &mutable);

    const vector = try unpack.parseFromSlice(@Vector(3, u16), allocator, "\x93\x01\x02\x03", .{});
    defer vector.deinit();
    try expectEqual(@Vector(3, u16){ 1, 2, 3 }, vector.value);

    try expectErrorDoc([2]i32, "93010203", .{}, error.UnexpectedToken);
    try expectErrorDoc([]i32, "C0", .{}, error.UnexpectedToken);
    try expectErrorDoc([]i32, "92A16201", .{}, error.UnexpectedToken);

    // A length that lies must not make the decoder allocate for it.
    try expectErrorDoc([]i32, "DDFFFFFFFF0102", .{}, error.UnexpectedEndOfInput);
    // A nested array takes a slice of slices.
    const nested = [_][]const u8{ &.{}, "x" };
    try expectRoundTrip([]const []const u8, &nested);
}

const Point = struct {
    x: i32,
    y: i32,
    name: []const u8 = "origin",
    tag: ?u8 = null,
};

test "parse: structs" {
    try expectDoc(Point, "82A17801A17902", .{ .x = 1, .y = 2 });
    try expectDoc(Point, "84A17801A17902A46E616D65A26162A374616705", .{ .x = 1, .y = 2, .name = "ab", .tag = 5 });
    // The order of the fields does not matter.
    try expectDoc(Point, "82A17902A17801", .{ .x = 1, .y = 2 });
    try expectDoc(Point, "83A17801A374616705A17900", .{ .x = 1, .y = 0, .tag = 5 });
    try expectRoundTrip(Point, .{ .x = -5, .y = 9, .name = "p", .tag = 3 });

    // A field without a default value must be there.
    try expectErrorDoc(Point, "81A17801", .{}, error.MissingField);
    try expectErrorDoc(Point, "80", .{}, error.MissingField);
    // A key that names no field is an error unless it is ignored.
    try expectErrorDoc(Point, "83A17801A17902A17A00", .{}, error.UnknownField);
    try expectDocOptions(Point, "83A17801A17902A17A00", .{ .ignore_unknown_fields = true }, .{ .x = 1, .y = 2 });
    try expectDocOptions(Point, "83A17801A17902A17A810102", .{ .ignore_unknown_fields = true }, .{ .x = 1, .y = 2 });
    // A key that is not a string names no field.
    try expectErrorDoc(Point, "8201A161", .{}, error.UnknownField);

    // A key that comes twice.
    try expectErrorDoc(Point, "82A17801A17802", .{}, error.DuplicateField);
    try expectDocOptions(Point, "83A17801A17802A17900", .{ .duplicate_field_behavior = .use_first }, .{ .x = 1, .y = 0 });
    try expectDocOptions(Point, "83A17801A17802A17900", .{ .duplicate_field_behavior = .use_last }, .{ .x = 2, .y = 0 });

    try expectErrorDoc(Point, "9301", .{}, error.UnexpectedToken);
    const Empty = struct {};
    try expectDoc(Empty, "80", Empty{});
}

test "parse: enums and unions" {
    const Code = enum(u8) { ok = 0, _ };
    const Value = union(enum) { number: f64, text: []const u8, nothing };

    try expectDoc(Color, "A3726564", .red);
    try expectDoc(Code, "A26F6B", .ok);
    try expectDoc(Code, "01", @fromBackingInt(@intCast(1)));
    try expectErrorDoc(Color, "A478626C75", .{}, error.UnknownEnumTag);
    try expectErrorDoc(Color, "05", .{}, error.InvalidEnumTag);

    try expectRoundTrip(Value, .{ .number = 1.5 });
    try expectRoundTrip(Value, .{ .text = "a" });
    try expectRoundTrip(Value, .{ .nothing = {} });
    try expectDoc(Value, "81A76E6F7468696E67C0", .{ .nothing = {} });
    try expectErrorDoc(Value, "80", .{}, error.UnexpectedToken);
    try expectErrorDoc(Value, "81A478626C75C0", .{}, error.UnknownField);
    try expectErrorDoc(Value, "81A66E756D626572C0", .{}, error.UnexpectedToken);
}

test "parse: hash maps" {
    {
        const parsed = try unpack.parseFromSlice(std.StringHashMap(u32), allocator, "\x82\xa1a\x01\xa1b\x02", .{});
        defer parsed.deinit();
        try expectEqual(@as(usize, 2), parsed.value.count());
        try expectEqual(@as(u32, 2), parsed.value.get("b").?);
    }
    {
        const parsed = try unpack.parseFromSlice(std.AutoArrayHashMapUnmanaged(i32, bool), allocator, "\x82\x01\xc3\x02\xc2", .{});
        defer parsed.deinit();
        try expectEqual(@as(usize, 2), parsed.value.count());
        try expectEqual(true, parsed.value.get(1).?);
        try expectEqual(false, parsed.value.get(2).?);
    }
    {
        // A map of structs, with enum keys.
        const parsed = try unpack.parseFromSlice(std.AutoHashMapUnmanaged(Color, Point), allocator, "\x81\xa3red" ++ "\x82\xa1x\x7b\xa1y\x2a", .{});
        defer parsed.deinit();
        try expectEqual(@as(i32, 123), parsed.value.get(.red).?.x);
    }
    try expectErrorDoc(std.StringHashMap(u32), "82A16101A16102", .{}, error.DuplicateField);
    {
        const parsed = try unpack.parseFromSlice(std.StringHashMap(u32), allocator, "\x82\xa1a\x01\xa1a\x02", .{ .duplicate_field_behavior = .use_last });
        defer parsed.deinit();
        try expectEqual(@as(u32, 2), parsed.value.get("a").?);
    }
    try expectErrorDoc(std.StringHashMap(u32), "9301", .{}, error.UnexpectedToken);
}

const Color = enum { red, green };

test "parse: official extension types" {
    try expectRoundTrip(ext.Ext, .{ .code = 7, .data = "abc" });
    try expectRoundTrip(ext.Ext, .{ .code = -9, .data = "" });
    try expectErrorDoc(ext.Ext, "A131", .{}, error.UnexpectedToken);

    try expectRoundTrip(ext.Timestamp, ext.Timestamp.fromUnix(1600000000));
    try expectRoundTrip(ext.Timestamp, ext.Timestamp.init(-5, 123456789).?);
    try expectDoc(ext.Timestamp, "C70CFF00000000FFFFFFFFFFFFFFFF", ext.Timestamp.fromUnix(-1));
    // A timestamp with a wrong length or too many nanoseconds is not one.
    try expectErrorDoc(ext.Timestamp, "C703FF616263", .{}, error.UnexpectedToken);
    // 1073741823 nanoseconds is a second too many.
    try expectErrorDoc(ext.Timestamp, "C708FF" ++ "FFFFFFFF" ++ "00000000", .{}, error.UnexpectedToken);

    try expectRoundTrip(ext.ApDecimal, .{ .negative = true, .mantissa = &.{0x96}, .exponent = -2 });
    try expectRoundTrip(ext.ApFloat, .{ .negative = false, .mantissa = &.{3}, .exponent = -1 });
    try expectRoundTrip(ext.ApFloat, .{ .negative = false, .mantissa = &.{}, .exponent = 0 });
    // The type has to match: this is an ap_decimal, read as an ap_float.
    try expectErrorDoc(ext.ApFloat, "D82B3E96", .{}, error.UnexpectedToken);

    try expectRoundTrip(Complex(f64), .{ .re = 1, .im = 2 });
    try expectRoundTrip(Complex(f32), .{ .re = 1.5, .im = -2.5 });
    try expectDoc(Complex(f32), "D53FF00000000000004000000000000000", Complex(f32){ .re = 1, .im = 2 });
    try expectErrorDoc(Complex(f64), "CB3FF8000000000000", .{}, error.UnexpectedToken);
}

test "parse: typed arrays" {
    try expectArrayRoundTrip(TypedArray(i32), .{ .data = &.{ 1, -1, 3 } });
    try expectArrayRoundTrip(TypedArray(bool), .{ .data = &.{ true, false, true } });
    try expectArrayRoundTrip(TypedArray(f32), .{ .data = &.{ 1, 2.5, -3 }, .dims = &.{ 3, 1 } });
    try expectArrayRoundTrip(TypedArray(Complex(f32)), .{ .data = &.{.{ .re = 1, .im = 2 }} });
    try expectArrayRoundTrip(TypedArray(i8), .{ .data = &.{ @as(i8, 1), -2 } });
    try expectErrorDoc(TypedArray(i32), "9301", .{}, error.UnexpectedToken);

    // A little-endian array decodes to the same native values.
    {
        const bytes = try pack.packAlloc(allocator, TypedArray(u16){ .data = &.{ 1, 0x0203, 65535 }, .endian = .little }, .{});
        defer allocator.free(bytes);
        const parsed = try unpack.parseFromSlice(TypedArray(u16), allocator, bytes, .{});
        defer parsed.deinit();
        try expectEqualSlices(u16, &.{ 1, 0x0203, 65535 }, parsed.value.data);
        try expectEqualSlices(u64, &.{3}, parsed.value.dims);
    }

    // A slice reads a one-dimensional typed array of its element type.
    {
        const bytes = try pack.packAlloc(allocator, TypedArray(i32){ .data = &.{ 1, -1, 3 }, .endian = .little }, .{});
        defer allocator.free(bytes);
        const parsed = try unpack.parseFromSlice([]const i32, allocator, bytes, .{});
        defer parsed.deinit();
        try expectEqualSlices(i32, &.{ 1, -1, 3 }, parsed.value);
    }
    {
        const flags = [10]bool{ true, true, true, true, true, true, true, true, true, false };
        const bytes = try pack.packAlloc(allocator, TypedArray(bool){ .data = &flags }, .{});
        defer allocator.free(bytes);
        const parsed = try unpack.parseFromSlice([]const bool, allocator, bytes, .{});
        defer parsed.deinit();
        try expectEqualSlices(bool, &flags, parsed.value);
    }
    // The element type has to match exactly, and so does the number of dimensions.
    {
        const bytes = try pack.packAlloc(allocator, TypedArray(u16){ .data = &.{ 1, 2 } }, .{});
        defer allocator.free(bytes);
        try expectError(error.UnexpectedToken, unpack.parseFromSlice([]const i32, allocator, bytes, .{}));
    }
    {
        const bytes = try pack.packAlloc(allocator, TypedArray(u16){ .data = &.{ 1, 2, 3, 4 }, .dims = &.{ 2, 2 } }, .{});
        defer allocator.free(bytes);
        try expectError(error.UnexpectedToken, unpack.parseFromSlice([]const u16, allocator, bytes, .{}));
        const parsed = try unpack.parseFromSlice(TypedArray(u16), allocator, bytes, .{});
        defer parsed.deinit();
        try expectEqualSlices(u64, &.{ 2, 2 }, parsed.value.dims);
    }
}

test "parse: what follows the document" {
    try expectErrorDoc(i32, "0102", .{}, error.UnexpectedToken);
    try expectErrorDoc(i32, "", .{}, error.UnexpectedEndOfInput);
    try expectErrorDoc(i32, "C1", .{}, error.SyntaxError);
    try expectErrorDoc(i32, "CD00", .{}, error.UnexpectedEndOfInput);
}

test "parse: compatible mode" {
    const compat = Options{ .scanner = .{ .compatible_mode = true } };
    // Vanilla timestamps are ext values that compatible mode accepts.
    try expectDocOptions(ext.Timestamp, "C70CFF00000000FFFFFFFFFFFFFFFF", compat, ext.Timestamp.fromUnix(-1));
    try expectDocOptions(i32, "CCFF", compat, 255);
    // The vanilla timestamp layouts are read.
    try expectDocOptions(ext.Timestamp, "D6FF5F5E1000", compat, ext.Timestamp.fromUnix(1600000000));
    try expectDocOptions(ext.Timestamp, "D7FF773594005F5E1000", compat, ext.Timestamp.init(1600000000, 500000000).?);
    // The other bytes of the MessagePack++ formats are rejected.
    try expectErrorDoc(ext.Timestamp, "D84F5F5E1000", compat, error.SyntaxError);
    try expectErrorDoc(i32, "D500000000000000000000000000000000", compat, error.SyntaxError);
    try expectErrorDoc(i32, "D800", compat, error.SyntaxError);
    // Outside compatible mode the same bytes mean something else.
    try expectErrorDoc(ext.Timestamp, "D6FF5F5E1000", .{}, error.UnexpectedEndOfInput);
}

test "parse: limits" {
    // The length limits of the scanner apply to typed decoding too.
    try expectErrorDoc([]const u8, "A568656C6C6F", .{ .scanner = .{ .max_string_len = 4 } }, error.ValueTooLong);
    try expectErrorDoc([]i32, "DC0010", .{ .scanner = .{ .max_array_len = 15 } }, error.ValueTooLong);
    try expectDocOptions([]const u8, "A568656C6C6F", .{ .scanner = .{ .max_string_len = 5 } }, "hello");
}

const Node = struct {
    child: ?*Node,
    value: u8 = 0,
};

test "parse: recursion stops at the depth limit" {
    // 300 nested maps, each holding the next in its "child" field.
    var doc: std.ArrayList(u8) = .empty;
    defer doc.deinit(allocator);
    for (0..300) |_| try doc.appendSlice(allocator, "\x81\xa5child");
    try doc.append(allocator, 0xc0);

    try expectError(error.ExceededDepthLimit, unpack.parseFromSlice(Node, allocator, doc.items, .{}));

    const parsed = try unpack.parseFromSlice(Node, allocator, doc.items, .{ .scanner = .{ .max_depth = 1000 } });
    defer parsed.deinit();
    var depth: usize = 1;
    var node = parsed.value;
    while (node.child) |child| : (depth += 1) node = child.*;
    try expectEqual(@as(usize, 300), depth);

    // 256 levels fit the default limit.
    var shorter: std.ArrayList(u8) = .empty;
    defer shorter.deinit(allocator);
    for (0..256) |_| try shorter.appendSlice(allocator, "\x81\xa5child");
    try shorter.append(allocator, 0xc0);
    const parsed_short = try unpack.parseFromSlice(Node, allocator, shorter.items, .{});
    defer parsed_short.deinit();
    try expect(parsed_short.value.value == 0);
}

const Wrapped = struct {
    value: u32,

    pub fn msgUnpack(gpa: std.mem.Allocator, source: anytype, options: Options) !@This() {
        return .{ .value = (try unpack.innerParse(u32, gpa, source, options)) * 2 };
    }

    pub fn msgUnpackFromValue(gpa: std.mem.Allocator, tree: unpack.Value, options: Options) !@This() {
        _ = gpa;
        _ = options;
        const inner = tree.getInt() orelse return error.UnexpectedToken;
        return .{ .value = @intCast(inner * 2) };
    }
};

test "parse: custom types" {
    try expectDoc(Wrapped, "05", .{ .value = 10 });
    const from_tree = try unpack.parseFromValue(Wrapped, allocator, .{ .int = 21 }, .{});
    try expectEqual(@as(u32, 42), from_tree.value);
}

test "parse: from a tree" {
    // { "x": 1, "y": 2, 1: [2, 3] }
    const tree = try unpack.parseFromSlice(unpack.Value, allocator, "\x83\xa1x\x01\xa1y\x02\x01\x92\x02\x03", .{});
    defer tree.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const point = try unpack.parseFromValue(Point, a, tree.value, .{ .ignore_unknown_fields = true });
    try expectEqual(@as(i32, 2), point.y);
    const pair = try unpack.parseFromValue([2]i32, a, tree.value.get(.{ .int = 1 }).?, .{});
    try expectEqualSlices(i32, &.{ 2, 3 }, &pair);
    const text = try unpack.parseFromValue([]const u8, a, .{ .string = "tree" }, .{});
    try expectEqualStrings("tree", text);

    try expectError(error.UnexpectedToken, unpack.parseFromValue(Point, a, .{ .int = 1 }, .{}));
    try expectError(error.MissingField, unpack.parseFromValue(Point, a, .{ .map = .empty }, .{}));
    // The typed decoder enforces the tree's shape as strictly as the scanner's.
    try expectError(error.UnexpectedToken, unpack.parseFromValue(Wrapped, a, .nil, .{}));
}

test "parse: from a reader" {
    const Pair = struct { i32, []const u8 };
    var io_reader = std.Io.Reader.fixed("\x92\x01\xa1b");
    var reader = unpack.Scanner.Reader.init(allocator, &io_reader);
    defer reader.deinit();
    const parsed = try unpack.parseFromTokenSource(Pair, allocator, &reader, .{});
    defer parsed.deinit();
    try expectEqual(@as(i32, 1), parsed.value[0]);
    try expectEqualStrings("b", parsed.value[1]);
}

test "parse: a reader hands out strings that outlive its buffer" {
    // A reader reuses its buffer. The string must be a copy.
    var allocating = std.Io.Writer.Allocating.init(allocator);
    defer allocating.deinit();
    try pack.pack("hello", .{}, &allocating.writer);
    var io_reader = std.Io.Reader.fixed(allocating.written());
    var reader = unpack.Scanner.Reader.init(allocator, &io_reader);
    defer reader.deinit();
    const parsed = try unpack.parseFromTokenSource([]const u8, allocator, &reader, .{});
    defer parsed.deinit();
    try expectEqualStrings("hello", parsed.value);
    // Overwrite what the reader had buffered.
    @memset(allocating.written(), 0);
    try expectEqualStrings("hello", parsed.value);
}

test "parse: a stream of documents" {
    // Several values follow each other with nothing between them. One scanner
    // reads them all, from a slice or from a reader.
    const stream = "\x01\xa5hello\x92\x01\x02\xc0";
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var io_reader = std.Io.Reader.fixed(stream);
    var reader = unpack.Scanner.Reader.init(allocator, &io_reader);
    defer reader.deinit();
    var scanner = unpack.Scanner.initCompleteInput(allocator, stream);
    defer scanner.deinit();

    inline for (.{ &scanner, &reader }) |source| {
        _ = arena.reset(.retain_capacity);
        var count: usize = 0;
        while (true) : (count += 1) {
            if (try source.peekNextTokenType() == .end_of_document) break;
            const value = try unpack.Value.parse(source, a, .{});
            switch (count) {
                0 => try expectEqual(@as(i64, 1), value.getInt().?),
                1 => try expectEqualStrings("hello", value.getString().?),
                2 => {
                    try expectEqual(@as(usize, 2), value.array.items.len);
                    try expectEqual(@as(i64, 2), value.getItem(1).?.getInt().?);
                },
                3 => try expect(value == .nil),
                else => return error.TestUnexpectedResult,
            }
        }
        try expectEqual(@as(usize, 4), count);
    }
}

test "parse: a document that stops inside a stream" {
    // An int, then an array whose string stops after three of its five bytes.
    const stream = "\x01\x92\x01\xa5hel";
    var scanner = unpack.Scanner.initCompleteInput(allocator, stream);
    defer scanner.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try expectEqual(@as(i64, 1), (try unpack.Value.parse(&scanner, arena.allocator(), .{})).getInt().?);
    // The array is cut short. What follows it is not looked at.
    try expectError(error.UnexpectedEndOfInput, unpack.Value.parse(&scanner, arena.allocator(), .{}));
}
