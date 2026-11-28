//! Tests for the serializer.
//!
//! Expected bytes for the vanilla formats were produced by msgpack-python
//! 1.2.4. The bytes MessagePack++ adds were derived from the specification.

const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;
const pack = @import("pack.zig");
const ext = @import("ext.zig");
const Ext = ext.Ext;
const Timestamp = ext.Timestamp;
const TypedArray = ext.TypedArray;
const Complex = std.math.Complex;

/// Compares `expected_hex` with the encoding of `v`. An expected string that
/// ends in "..." only has to match the start of the encoding.
fn expectPackedOptions(expected_hex: []const u8, v: anytype, options: pack.PackOptions) !void {
    const bytes = try pack.packAlloc(std.testing.allocator, v, options);
    defer std.testing.allocator.free(bytes);

    const hex = try std.testing.allocator.alloc(u8, bytes.len * 2);
    defer std.testing.allocator.free(hex);
    const got = try std.fmt.bufPrint(hex, "{X}", .{bytes});

    if (std.mem.endsWith(u8, expected_hex, "...")) {
        const prefix = expected_hex[0 .. expected_hex.len - 3];
        try expect(got.len >= prefix.len);
        try expectEqualStrings(prefix, got[0..prefix.len]);
    } else {
        try expectEqualStrings(expected_hex, got);
    }
}

fn expectPacked(expected_hex: []const u8, v: anytype) !void {
    return expectPackedOptions(expected_hex, v, .{});
}

/// `byte` repeated `count` times.
fn repeated(comptime byte: u8, comptime count: usize) *const [count]u8 {
    const bytes: [count]u8 = @splat(byte);
    return &bytes;
}

/// Uppercase hex digits of `byte`, repeated `count` times.
fn hexRepeat(byte: u8, count: usize) ![]u8 {
    const hex = try std.testing.allocator.alloc(u8, 2 * count);
    const digits = "0123456789ABCDEF";
    for (0..count) |i| {
        hex[2 * i] = digits[byte >> 4];
        hex[2 * i + 1] = digits[byte & 0xf];
    }
    return hex;
}

/// Like `expectPacked` for an encoding made of `prefix_hex` followed by `byte`
/// repeated `count` times.
fn expectPackedRepeat(prefix_hex: []const u8, byte: u8, count: usize, v: anytype) !void {
    return expectPackedRepeatOptions(prefix_hex, byte, count, v, .{});
}

fn expectPackedRepeatOptions(prefix_hex: []const u8, byte: u8, count: usize, v: anytype, options: pack.PackOptions) !void {
    const run = try hexRepeat(byte, count);
    defer std.testing.allocator.free(run);
    const expected = try std.testing.allocator.alloc(u8, prefix_hex.len + run.len);
    defer std.testing.allocator.free(expected);
    @memcpy(expected[0..prefix_hex.len], prefix_hex);
    @memcpy(expected[prefix_hex.len..], run);
    try expectPackedOptions(expected, v, options);
}

/// A writer over a fixed buffer, for tests that expect errors.
const Sink = struct {
    buf: [4096]u8 = undefined,
    writer: std.Io.Writer = undefined,

    fn init(sink: *Sink) *std.Io.Writer {
        sink.writer = std.Io.Writer.fixed(&sink.buf);
        return &sink.writer;
    }
};

test "pack: integers" {
    const cases = [_]struct { u2049, []const u8 }{
        .{ 0, "00" },
        .{ 1, "01" },
        .{ 2, "02" },
        .{ 10, "0A" },
        .{ 100, "64" },
        .{ 127, "7F" },
        .{ 128, "CC80" },
        .{ (1 << 8) - 1, "CCFF" },
        .{ 1 << 8, "CD0100" },
        .{ (1 << 8) + 1, "CD0101" },
        .{ (1 << 16) - 1, "CDFFFF" },
        .{ 1 << 16, "CE00010000" },
        .{ (1 << 16) + 1, "CE00010001" },
        .{ (1 << 32) - 1, "CEFFFFFFFF" },
        .{ 1 << 32, "CF0000000100000000" },
        .{ (1 << 32) + 1, "CF0000000100000001" },
        .{ (1 << 64) - 1, "CFFFFFFFFFFFFFFFFF" },

        // Beyond 64 bits the value becomes an apint.
        .{ 1 << 64, "D89E010000000000000000" },
        .{ (1 << 64) + 1, "D89E010000000000000001" },
        .{ (1 << 120) - 1, "D8FEFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" },
        .{ 1 << 120, "C710FE01000000000000000000000000000000" },
        .{ (1 << 120) + 1, "C710FE01000000000000000000000000000001" },
        .{ (1 << 128) - 1, "C710FEFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" },
    };
    for (cases) |case| try expectPacked(case[1], @as(u2049, case[0]));

    const negative = [_]struct { i2049, []const u8 }{
        .{ -1, "FF" },
        .{ -2, "FE" },
        .{ -10, "F6" },
        .{ -32, "E0" },
        .{ -33, "D0DF" },
        .{ -(1 << 7) + 1, "D081" },
        .{ -(1 << 7), "D080" },
        .{ -(1 << 7) - 1, "D1FF7F" },
        .{ -(1 << 15) + 1, "D18001" },
        .{ -(1 << 15), "D18000" },
        .{ -(1 << 15) - 1, "D2FFFF7FFF" },
        .{ -(1 << 31) + 1, "D280000001" },
        .{ -(1 << 31), "D280000000" },
        .{ -(1 << 31) - 1, "D3FFFFFFFF7FFFFFFF" },
        .{ -(1 << 63) + 1, "D38000000000000001" },
        .{ -(1 << 63), "D38000000000000000" },

        // Beyond 64 bits the value becomes an apint.
        .{ -(1 << 63) - 1, "D88D8000000000000001" },
        .{ -(1 << 120) + 1, "D8FDFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" },
        .{ -(1 << 120), "C710FD01000000000000000000000000000000" },
        .{ -(1 << 120) - 1, "C710FD01000000000000000000000000000001" },
        .{ -(1 << 128) + 1, "C710FDFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" },
    };
    for (negative) |case| try expectPacked(case[1], @as(i2049, case[0]));

    // Every integer width picks the same formats.
    try expectPacked("7F", @as(i8, 127));
    try expectPacked("7F", @as(i16, 127));
    try expectPacked("CC80", @as(u8, 128));
    try expectPacked("D080", @as(i8, -128));
    try expectPacked("D18000", @as(i32, -32768));
    try expectPacked("CF8000000000000000", @as(u64, 1 << 63));
    try expectPacked("D88D8000000000000001", @as(i128, -(1 << 63) - 1));
    try expectPacked("01", @as(u1, 1));
    try expectPacked("00", @as(u0, 0));
    try expectPacked("01", 1);
    try expectPacked("00", 0);
    try expectPacked("E0", -32);
    try expectPacked("2A", @as(usize, 42));
}

test "pack: floats" {
    try expectPacked("CB0000000000000000", 0.0);
    try expectPacked("CB8000000000000000", -0.0);
    try expectPacked("CB3FF8000000000000", 1.5);
    try expectPacked("CB7E37E43C8800759C", 1e300);
    try expectPacked("CB4028AE147AE147AE", 12.34);
    try expectPacked("CB7FF8000000000000", std.math.nan(f64));
    try expectPacked("CB7FF0000000000000", std.math.inf(f64));
    try expectPacked("CBFFF0000000000000", -std.math.inf(f64));
    try expectPacked("CA414570A4", @as(f32, 12.34));
    try expectPacked("CAC14570A4", @as(f32, -12.34));
    try expectPacked("CA7FC00000", std.math.nan(f32));
    try expectPacked("CAFF800000", -std.math.inf(f32));

    // f16, f80, and f128 have no float format. A finite value is an exact
    // ap_float; NaN and infinities become float64.
    // The mantissa is odd, so 1.5 is 3 * 2^-1 whatever the float width.
    try expectPacked("D82C3F03", @as(f16, 1.5));
    try expectPacked("D82C3F03", @as(f80, 1.5));
    try expectPacked("D82C3F03", @as(f128, 1.5));
    try expectPacked("CB7FF8000000000000", std.math.nan(f128));
    try expectPacked("CBFFF0000000000000", -std.math.inf(f128));
}

test "pack: strings" {
    try expectPacked("A0", "");
    try expectPacked("A161", "a");
    try expectPacked("A568656C6C6F", "hello");
    try expectPacked("A668C3A96C6C6F", "héllo");
    try expectPacked("A3610062", "a\x00b");
    try expectPackedRepeat("BF", 0x78, 31, repeated('x', 31));
    try expectPackedRepeat("D920", 0x78, 32, repeated('x', 32));
    try expectPackedRepeat("D9FF", 0x78, 255, repeated('x', 255));
    try expectPackedRepeat("DA0100", 0x78, 256, repeated('x', 256));
    try expectPackedRepeat("DAFFFF", 0x78, 65535, repeated('x', 65535));
    try expectPackedRepeat("DB00010000", 0x78, 65536, repeated('x', 65536));

    // Arrays, mutable slices, and sentinel pointers of u8 take the same path.
    try expectPacked("A568656C6C6F", "hello".*);
    var mutable = "hello".*;
    try expectPacked("A568656C6C6F", &mutable);
    try expectPacked("A568656C6C6F", @as([]u8, &mutable));
    try expectPacked("A568656C6C6F", @as([*:0]const u8, "hello"));
}

test "pack: binary" {
    // Content that is not valid UTF-8 is binary.
    try expectPacked("C402FFFE", "\xff\xfe");
    try expectPacked("C403AABBCC", [_]u8{ 0xaa, 0xbb, 0xcc });
    // So is everything, when the option asks for it.
    const binary = pack.PackOptions{ .bytes = .binary };
    try expectPackedOptions("C400", "", binary);
    try expectPackedOptions("C403616263", "abc", binary);
    try expectPackedRepeatOptions("C4FF", 0x61, 255, repeated('a', 255), binary);
    try expectPackedRepeatOptions("C50100", 0x61, 256, repeated('a', 256), binary);
    try expectPackedRepeatOptions("C600010000", 0x61, 65536, repeated('a', 65536), binary);
}

test "pack: nil, bool, arrays, and maps" {
    try expectPacked("C0", null);
    try expectPacked("C0", @as(?u8, null));
    try expectPacked("2A", @as(?u8, 42));
    try expectPacked("C3", true);
    try expectPacked("C2", false);

    try expectPacked("90", &[_]i32{});
    try expectPacked("9101", &[_]i32{1});
    try expectPacked("93010203", &[_]i32{ 1, 2, 3 });
    try expectPacked("DC001000000000000000000000000000000000", @as([16]i32, @splat(0)));
    try expectPackedRepeat("DCFFFF", 0x00, 65535, @as([65535]i32, @splat(0)));

    var seventeen: [17]i32 = undefined;
    for (&seventeen, 0..) |*item, i| item.* = @intCast(i);
    try expectPacked("DC0011000102030405060708090A0B0C0D0E0F10", seventeen);

    var large: [65536]i32 = undefined;
    for (&large, 0..) |*item, i| item.* = @intCast(i);
    try expectPacked("DD0001000000010203...", large);

    // Tuples are arrays.
    try expectPacked("920162", .{ 1, 98 });
    try expectPacked("920162", @as([2]i32, .{ 1, 98 }));
    try expectPacked("92C3C0", .{ true, @as(?u8, null) });

    const Empty = struct {};
    try expectPacked("80", Empty{});
    try expectPacked("81A16101", .{ .a = 1 });
    try expectPacked("83A16101A162920203A163C0", .{ .a = 1, .b = [_]i32{ 2, 3 }, .c = @as(?u8, null) });
    try expectPacked("920181A16B93C3C0CB4004000000000000", .{ 1, .{ .k = .{ true, @as(?u8, null), 2.5 } } });
}

test "pack: enums and unions" {
    const Color = enum { red, green };
    const Value = union(enum) {
        number: f64,
        text: []const u8,
        nothing,
    };
    const Code = enum(u8) { ok = 0, _ };

    try expectPacked("A3726564", Color.red);
    // A tag the enum declares is written by name, any other by value.
    try expectPacked("A26F6B", Code.ok);
    try expectPacked("7F", @as(Code, @fromBackingInt(@intCast(127))));
    try expectPacked("81A66E756D626572CB3FF8000000000000", Value{ .number = 1.5 });
    try expectPacked("81A474657874A161", Value{ .text = "a" });
    try expectPacked("81A76E6F7468696E67C0", Value{ .nothing = {} });
}

test "pack: struct fields" {
    const S = struct { a: u8, b: ?u8 };
    const s = S{ .a = 1, .b = null };
    try expectPacked("82A16101A162C0", s);
    try expectPackedOptions("81A16101", s, .{ .emit_null_optional_fields = false });

    const Custom = struct {
        pub fn msgPack(self: @This(), stream: anytype) !void {
            _ = self;
            try stream.writeString("custom");
        }
    };
    try expectPacked("A6637573746F6D", Custom{});
}

test "pack: the bytes option" {
    try expectPackedOptions("C40568656C6C6F", "hello", .{ .bytes = .binary });
    try expectPackedOptions("A568656C6C6F", "hello", .{ .bytes = .string });
    // .string does not validate the content.
    try expectPackedOptions("A2FFFE", "\xff\xfe", .{ .bytes = .string });
    try expectPackedOptions("93616263", "abc", .{ .bytes = .array });
    try expectPackedOptions("C40568656C6C6F", @as([]const u8, "hello"), .{ .bytes = .binary });
}

test "pack: ext" {
    try expectPacked("D807", Ext.init(7, ""));
    try expectPacked("D831616263", Ext.init(1, "abc"));
    // Only codes -8 to 7 fit fixext, so 127 always takes ext 8 or larger.
    try expectPackedRepeat("C70F7F", 0x61, 15, Ext.init(127, repeated('a', 15)));
    try expectPackedRepeat("C7107F", 0x61, 16, Ext.init(127, repeated('a', 16)));
    try expectPackedRepeat("C7FF00", 0x61, 255, Ext.init(0, repeated('a', 255)));
    try expectPackedRepeat("C8010005", 0x61, 256, Ext.init(5, repeated('a', 256)));
    try expectPackedRepeat("C90001000064", 0x61, 65536, Ext.init(100, repeated('a', 65536)));
    // Only codes -8 to 7 fit fixext.
    try expectPacked("C701F7FF", Ext.init(-9, "\xff"));
    try expectPacked("D818FF", Ext.init(-8, "\xff"));
    // MessagePack++ bytes can be wrapped without copying.
    try expectPacked("C701F701", Ext.packedMsg("\x01"));
}

test "pack: timestamp" {
    try expectPacked("D84F00000001", Timestamp.fromUnix(1));
    try expectPacked("D88F0000001400000001", Timestamp.init(1, 5).?);
    // 12 bytes fit the fixext of MessagePack++, which has a variable length.
    try expectPacked("D8CF00000000FFFFFFFFFFFFFFFF", Timestamp.fromUnix(-1));
    // The 32-bit format ends in 2106, the 64-bit format in the year 2514.
    try expectPacked("D84FFFFFFFFF", Timestamp.fromUnix(Timestamp.max_seconds32));
    try expectPacked("D88F00000003FFFFFFFF", Timestamp.fromUnix(Timestamp.max_seconds64));

    try expectPackedOptions("D6FF00000001", Timestamp.fromUnix(1), .{ .compatible_mode = true });
    try expectPackedOptions("D7FF0000001400000001", Timestamp.init(1, 5).?, .{ .compatible_mode = true });
    try expectPackedOptions("C70CFF00000000FFFFFFFFFFFFFFFF", Timestamp.fromUnix(-1), .{ .compatible_mode = true });

    const encoded = Timestamp.init(-5, 123456789).?.encode().?;
    const round_trip = Timestamp.decode(encoded.bytes[0..encoded.len]).?;
    try expectEqual(@as(i64, -5), round_trip.seconds);
    try expectEqual(@as(u32, 123456789), round_trip.nanoseconds);
    try expect(Timestamp.init(0, Timestamp.max_nanoseconds + 1) == null);
    try expectEqual(@as(i128, -500000000), Timestamp.init(-1, 500000000).?.toUnixNano());
    const back = Timestamp.fromUnixNano(-500000000).?;
    try expectEqual(@as(i64, -1), back.seconds);
    try expectEqual(@as(u32, 500000000), back.nanoseconds);
}

test "pack: ap numbers" {
    // 150 * 10^-2: the 1.50 from the decision to preserve trailing zeros.
    const decimal = ext.ApDecimal{ .negative = false, .mantissa = &.{0x96}, .exponent = -2 };
    try expectPacked("D82B3E96", decimal);
    try expectPacked("D82BBE96", ext.ApDecimal{ .negative = true, .mantissa = &.{0x96}, .exponent = -2 });
    // An exponent outside -32..31 takes its own field.
    try expectPacked("D83B412801", ext.ApDecimal{ .negative = false, .mantissa = &.{1}, .exponent = 40 });
    try expectPacked("D84C4200C801", ext.ApFloat{ .negative = false, .mantissa = &.{1}, .exponent = 200 });
    try expectPacked("D84CC2FF3801", ext.ApFloat{ .negative = true, .mantissa = &.{1}, .exponent = -200 });
    // Leading zero bytes are not part of the value.
    try expectPacked("D82B3E96", ext.ApDecimal{ .negative = false, .mantissa = &.{ 0, 0x96 }, .exponent = -2 });
    // Zero and negative zero have an empty mantissa.
    try expectPacked("D81B00", ext.ApDecimal{ .negative = false, .mantissa = &.{ 0, 0 }, .exponent = 0 });
    try expectPacked("D81B80", ext.ApDecimal{ .negative = true, .mantissa = &.{}, .exponent = 0 });

    // A float decomposes exactly, and converts back only when that is exact.
    var buf: [16]u8 = undefined;
    const tenth = ext.ApFloat.fromFloat(f64, 0.1, &buf).?;
    try expectPacked("D89C41C90CCCCCCCCCCCCD", tenth);
    try expectEqual(@as(f64, 0.1), tenth.toFloat(f64).?);
    try expect(tenth.toFloat(f32) == null);
    try expect(tenth.toInt(i64) == null);
    try expect(ext.ApFloat.fromFloat(f64, std.math.nan(f64), &buf) == null);
    try expect(ext.ApFloat.fromFloat(f64, std.math.inf(f64), &buf) == null);

    const exact = ext.ApFloat{ .negative = false, .mantissa = &.{3}, .exponent = -1 };
    try expectEqual(@as(f64, 1.5), exact.toFloat(f64).?);
    try expectEqual(@as(f16, 1.5), exact.toFloat(f16).?);
    try expect(exact.toInt(i64) == null);
    const wide = ext.ApFloat{ .negative = false, .mantissa = "\xff\xff\xff\xff\xff\xff\xff\xff", .exponent = -64 };
    try expect(wide.toFloat(f64) == null);
    const whole = ext.ApDecimal{ .negative = true, .mantissa = &.{ 0x01, 0x00 }, .exponent = 3 };
    try expectEqual(@as(i64, -256000), whole.toInt(i64).?);

    for ([_][]const u8{
        "\x3c\x18",
        "\x42\x00\xc8\x01",
        "\xc2\xff\x38\x01",
        "\x41\x28\x01",
        "\xbe\x96",
        "\x00",
        "\x80",
        "\x3f\x01",
    }) |payload| {
        const decoded = ext.ApFloat.decode(payload) orelse return error.TestUnexpectedResult;
        try expect(decoded.mantissa.len <= 1);
        // Encoding the fields again gives the same payload.
        const number = ext.ApFloat{ .negative = decoded.negative, .mantissa = decoded.mantissa, .exponent = decoded.exponent };
        var expn: [8]u8 = undefined;
        var rebuilt: [25]u8 = undefined;
        rebuilt[0] = number.flag();
        const expn_bytes = number.exponentBytes(&expn);
        @memcpy(rebuilt[1..][0..expn_bytes.len], expn_bytes);
        @memcpy(rebuilt[1 + expn_bytes.len ..][0..number.mantissa.len], number.mantissa);
        try expectEqualSlices(u8, payload, rebuilt[0 .. 1 + expn_bytes.len + number.mantissa.len]);
    }
    // The sign of a wide exponent is the top bit of its first byte.
    try expectEqual(@as(i64, 200), ext.ApFloat.decode("\x42\x00\xc8\x01").?.exponent);
    try expectEqual(@as(i64, -200), ext.ApFloat.decode("\xc2\xff\x38\x01").?.exponent);
    try expectEqual(@as(i64, 0), ext.ApFloat.decode("\x41\x00\x01").?.exponent);
    try expect(ext.ApFloat.decode("") == null);
    try expect(ext.ApFloat.decode("\x42\x00") == null);
}

test "pack: complex" {
    try expectPacked("D53FF00000000000004000000000000000", Complex(f64){ .re = 1.0, .im = 2.0 });
    try expectPacked("D43F800000C0000000", Complex(f32){ .re = 1.0, .im = -2.0 });
    // A narrower complex widens exactly into complex64.
    try expectPacked("D43F80000040000000", Complex(f16){ .re = 1.0, .im = 2.0 });
}

test "pack: typed arrays" {
    try expectPacked("C70AF5600200000001FFFFFFFF", TypedArray(i32){ .data = &.{ 1, -1 } });
    try expectPacked("C70AF5680201000000FFFFFFFF", TypedArray(i32){ .data = &.{ 1, -1 }, .endian = .little });
    try expectPacked("C708F51803010002000300", TypedArray(u16){ .data = &.{ 1, 2, 3 }, .endian = .little });
    try expectPacked("C8012FF501012C30...", TypedArray(u8){ .data = repeated('0', 300), .dims = &.{300} });
    try expectPacked("C713F49002023F800000400000004040000040800000", TypedArray(f32){ .data = &.{ 1, 2, 3, 4 }, .dims = &.{ 2, 2 } });
    try expectPacked("C716F2000402020202...", TypedArray(u8){ .data = repeated('0', 16), .dims = &.{ 2, 2, 2, 2 } });
    try expectPacked("C70AF5D0013F80000040000000", TypedArray(Complex(f32)){ .data = &.{.{ .re = 1, .im = 2 }} });
    // Booleans are bit-packed, starting from the least significant bit.
    // Typed arrays do not fit fixext: their codes are below -8.
    try expectPacked("C703F5080305", TypedArray(bool){ .data = &.{ true, false, true } });
    const ten: [10]bool = .{ true, true, true, true, true, true, true, true, true, false };
    try expectPacked("C704F5080AFF01", TypedArray(bool){ .data = &ten });

    // The dimensions must account for every element.
    var sink = Sink{};
    const writer = sink.init();
    try expectError(error.InvalidValue, pack.pack(TypedArray(u8){ .data = "00", .dims = &.{3} }, .{}, writer));
    // More than 255 dimensions have no encoding.
    try expectError(error.ValueTooLong, pack.pack(TypedArray(u8){ .data = "0", .dims = &@as([256]u64, @splat(1)) }, .{}, writer));
}

test "pack: hash maps" {
    var words: std.StringArrayHashMapUnmanaged(u8) = .empty;
    defer {
        for (words.keys()) |key| std.testing.allocator.free(key);
        words.deinit(std.testing.allocator);
    }
    for (0..16) |i| {
        const key = try std.fmt.allocPrint(std.testing.allocator, "{d}", .{i});
        try words.put(std.testing.allocator, key, @intCast(i));
    }
    // Keys come out in insertion order, which matches what msgpack-python
    // writes for a dict with the same insertion order.
    try expectPacked(
        "DE0010" ++
            "A13000A13101A13202A13303A13404A13505A13606A13707A13808A13909" ++
            "A231300AA231310BA231320CA231330DA231340EA231350F",
        words,
    );

    var numbers: std.AutoArrayHashMapUnmanaged(i32, []const u8) = .empty;
    defer numbers.deinit(std.testing.allocator);
    try numbers.put(std.testing.allocator, 1, "a");
    try numbers.put(std.testing.allocator, 2, "b");
    try expectPacked("8201A16102A162", numbers);
}

test "pack: stream errors are errors, not panics" {
    var sink = Sink{};
    const writer = sink.init();

    {
        var stream = pack.writeStream(writer, .{});
        try expectError(error.UnbalancedContainer, stream.endArray());
    }
    {
        var stream = pack.writeStream(writer, .{});
        try stream.beginArray(2);
        try stream.write(1);
        try expectError(error.MissingValues, stream.endArray());
    }
    {
        var stream = pack.writeStream(writer, .{});
        try stream.beginArray(1);
        try stream.write(1);
        try expectError(error.ExtraValues, stream.write(2));
    }
    {
        var stream = pack.writeStream(writer, .{});
        try stream.beginMap(0);
        try expectError(error.UnbalancedContainer, stream.endArray());
    }
    {
        var stream = pack.writeStream(writer, .{});
        try stream.beginExt(2, 1);
        try expectError(error.ExtraValues, stream.writeRaw("abc"));
    }
    {
        var stream = pack.writeStream(writer, .{});
        try stream.beginExt(2, 1);
        try stream.writeRaw("a");
        try expectError(error.MissingValues, stream.endExt());
    }
}

test "pack: nesting depth" {
    // The default stream tracks 256 levels.
    {
        var sink = Sink{};
        const writer = sink.init();
        var stream = pack.writeStream(writer, .{});
        for (0..256) |_| try stream.beginArray(1);
        try stream.write(@as(u8, 7));
        for (0..256) |_| try stream.endArray();
        try expectEqual(@as(usize, 0), stream.depth);
        try expectEqual(@as(usize, 257), writer.end);
    }
    {
        var sink = Sink{};
        const writer = sink.init();
        var stream = pack.writeStream(writer, .{});
        for (0..256) |_| try stream.beginArray(1);
        try expectError(error.NestingTooDeep, stream.beginArray(1));
    }
    // writeStreamMaxDepth lifts the limit.
    {
        var sink = Sink{};
        const writer = sink.init();
        var stream = pack.writeStreamMaxDepth(writer, .{}, 1024);
        for (0..300) |_| try stream.beginArray(1);
        try stream.write(@as(u8, 7));
        for (0..300) |_| try stream.endArray();
        try expectEqual(@as(usize, 301), writer.end);
    }
}

test "pack: a full writer reports WriteFailed" {
    var buf: [4]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try expectError(error.WriteFailed, pack.pack("hello", .{}, &writer));
}

test "pack: compatible mode" {
    const compat = pack.PackOptions{ .compatible_mode = true };

    // The vanilla formats are unchanged.
    try expectPackedOptions("CF0000000100000000", @as(u64, 1) << 32, compat);
    try expectPackedOptions("9201A161", .{ 1, "a" }, compat);

    // Everything MessagePack++ adds is an error.
    var sink = Sink{};
    const writer = sink.init();
    try expectError(error.NotMsgpackCompatible, pack.pack(@as(u128, 1) << 100, compat, writer));
    try expectError(error.NotMsgpackCompatible, pack.pack(Complex(f64){ .re = 1, .im = 0 }, compat, writer));
    try expectError(error.NotMsgpackCompatible, pack.pack(ext.ApDecimal{ .negative = false, .mantissa = &.{1}, .exponent = 0 }, compat, writer));
    try expectError(error.NotMsgpackCompatible, pack.pack(TypedArray(u8){ .data = "a" }, compat, writer));
    try expectError(error.NotMsgpackCompatible, pack.pack(Ext.init(-2, "x"), compat, writer));

    // Application extensions never use fixext.
    try expectPackedOptions("C7010761", Ext.init(7, "a"), compat);

    // A float wider than 64 bits is float64 when that is exact.
    try expectPackedOptions("CB3FF8000000000000", @as(f128, 1.5), compat);
    try expectPackedOptions("CB7FF8000000000000", std.math.nan(f128), compat);
    try expectError(error.NotMsgpackCompatible, pack.pack(@as(f128, 1.0) + @as(f128, 1e-30), compat, writer));
}

test "pack: compact mode" {
    const compact = pack.PackOptions{ .compact = true };

    // 2^40 takes 8 bytes as an apint and 9 as uint 64.
    try expectPackedOptions("D86E010000000000", @as(u64, 1) << 40, compact);
    try expectPacked("CF0000010000000000", @as(u64, 1) << 40);
    // 2^56 takes 9 bytes either way, so the int format wins.
    try expectPackedOptions("CF0100000000000000", @as(u64, 1) << 56, compact);

    // 1.5 takes 4 bytes as an ap_float and 9 as float 64.
    try expectPackedOptions("D82C3F03", 1.5, compact);
    try expectPackedOptions("D82C3F03", @as(f32, 1.5), compact);
    // A float with a long mantissa stays a float.
    try expectPackedOptions("CB3FB999999999999A", 0.1, compact);

    // Compatible mode never uses apint or ap_float.
    const both = pack.PackOptions{ .compact = true, .compatible_mode = true };
    try expectPackedOptions("CF0000010000000000", @as(u64, 1) << 40, both);
    try expectPackedOptions("CB3FF8000000000000", 1.5, both);
}

test "deflate and inflate" {
    // A raw deflate stream made by zlib, and the document it holds.
    const zlib_doc = try hexBytes("9BB434233527275F0B00");
    defer std.testing.allocator.free(zlib_doc);
    const plain = try ext.inflate(std.testing.allocator, zlib_doc);
    defer std.testing.allocator.free(plain);
    try expectEqualStrings("\x92\xa5hello*", plain);

    // The same document through this implementation's compressor.
    for ([_]ext.DeflateLevel{ .fastest, .default, .best }) |level| {
        const compressed = try ext.deflate(std.testing.allocator, plain, level);
        defer std.testing.allocator.free(compressed);
        const restored = try ext.inflate(std.testing.allocator, compressed);
        defer std.testing.allocator.free(restored);
        try expectEqualStrings(plain, restored);
    }

    // zlib's stream for the array 0..99, which is long enough to compress.
    const numbers = try hexBytes(
        "BBC390C2C0C8C4CCC2CAC6CEC1C9C5CDC3CBC72F2028242C222A262E2129252D232B27" ++
            "AFA0A8A4ACA2AAA6AEA1A9A5ADA3ABA76F6068646C626A666E6169656D636B67" ++
            "EFE0E8E4ECE2EAE6EEE1E9E5EDE3EBE71F1018141C121A161E1119151D131B17" ++
            "9F9098940C00",
    );
    defer std.testing.allocator.free(numbers);
    const expanded = try ext.inflate(std.testing.allocator, numbers);
    defer std.testing.allocator.free(expanded);
    try expectEqual(@as(usize, 103), expanded.len);
    try expectEqualStrings("\xdc\x00\x64", expanded[0..3]);
    for (expanded[3..], 0..) |byte, i| try expectEqual(@as(u8, @intCast(i)), byte);

    // A stream that is not deflate fails.
    const garbage = [_]u8{ 0xff, 0xff, 0xff, 0xff, 0xff };
    if (ext.inflate(std.testing.allocator, &garbage)) |bad| {
        std.testing.allocator.free(bad);
        return error.TestUnexpectedResult;
    } else |err| {
        try expect(err != error.OutOfMemory);
    }
    // The empty stream inflates to nothing.
    const empty_stream = try hexBytes("03 00");
    defer std.testing.allocator.free(empty_stream);
    const nothing = try ext.inflate(std.testing.allocator, empty_stream);
    defer std.testing.allocator.free(nothing);
    try expectEqual(@as(usize, 0), nothing.len);
}

/// Decodes a hex string. Spaces are ignored.
fn hexBytes(hex: []const u8) ![]u8 {
    var digits: std.ArrayList(u8) = .empty;
    defer digits.deinit(std.testing.allocator);
    for (hex) |c| {
        if (c != ' ') try digits.append(std.testing.allocator, c);
    }
    const out = try std.testing.allocator.alloc(u8, digits.items.len / 2);
    errdefer std.testing.allocator.free(out);
    _ = try std.fmt.hexToBytes(out, digits.items);
    return out;
}

test "packed and deflated messages" {
    const unpack = @import("unpack.zig");
    const value = .{ "hello", 42 };
    const plain = try pack.packAlloc(std.testing.allocator, value, .{});
    defer std.testing.allocator.free(plain);

    // A packed_msg extension holds the bytes as they are.
    const wrapped = try pack.packAlloc(std.testing.allocator, Ext.packedMsg(plain), .{});
    defer std.testing.allocator.free(wrapped);
    {
        const parsed = try unpack.parseFromSlice(Ext, std.testing.allocator, wrapped, .{});
        defer parsed.deinit();
        try expectEqual(@as(i8, @backingInt(ext.ExtMarker.packed_msg)), parsed.value.code);
        const inner = try unwrap(parsed.value);
        defer inner.deinit();
        const reencoded = try again(inner.value);
        defer std.testing.allocator.free(reencoded);
        try expectEqualStrings(plain, reencoded);
    }

    // A deflated_msg extension holds them compressed.
    const deflated = try pack.packDeflatedAlloc(std.testing.allocator, value, .{}, .default);
    defer std.testing.allocator.free(deflated);
    {
        const parsed = try unpack.parseFromSlice(Ext, std.testing.allocator, deflated, .{});
        defer parsed.deinit();
        try expectEqual(@as(i8, @backingInt(ext.ExtMarker.deflated_msg)), parsed.value.code);
        const inner = try unwrap(parsed.value);
        defer inner.deinit();
        const reencoded = try again(inner.value);
        defer std.testing.allocator.free(reencoded);
        try expectEqualStrings(plain, reencoded);
    }
    // A document that compresses well does get smaller.
    const zeros: [300]u16 = @splat(0);
    const big = try pack.packDeflatedAlloc(std.testing.allocator, &zeros, .{}, .best);
    defer std.testing.allocator.free(big);
    {
        const parsed = try unpack.parseFromSlice(Ext, std.testing.allocator, big, .{});
        defer parsed.deinit();
        try expect(parsed.value.data.len < zeros.len);
        const inner = try unwrap(parsed.value);
        defer inner.deinit();
        const typed = try unpack.parseFromValue([]const u16, inner.arena.allocator(), inner.value, .{});
        try expectEqual(@as(usize, 300), typed.len);
    }
    // Compatible mode has no deflated_msg.
    try expectError(error.NotMsgpackCompatible, pack.packDeflatedAlloc(std.testing.allocator, value, .{ .compatible_mode = true }, .default));
    // Any other extension does not unwrap.
    {
        const other = try unpack.parseFromSlice(Ext, std.testing.allocator, "\xd8\x31abc", .{});
        defer other.deinit();
        try expectError(error.UnexpectedToken, unpack.unwrap(std.testing.allocator, other.value, .{}));
    }
}

fn unwrap(wrapped: Ext) !@import("unpack.zig").Value.Parsed {
    return @import("unpack.zig").unwrap(std.testing.allocator, wrapped, .{});
}

fn again(v: @import("unpack.zig").Value) ![]u8 {
    return pack.packAlloc(std.testing.allocator, v, .{});
}
