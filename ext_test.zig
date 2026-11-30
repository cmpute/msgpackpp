//! Tests for the extension types: their payloads and their conversions.
//!
//! Payloads written as hex were derived from the specification.

const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const ext = @import("ext.zig");
const ExtMarker = @import("common.zig").ExtMarker;
const Timestamp = ext.Timestamp;

const allocator = std.testing.allocator;

test "ext: timestamp" {
    const cases = [_]Timestamp{
        Timestamp.fromUnix(0),
        Timestamp.fromUnix(Timestamp.max_seconds32),
        Timestamp.fromUnix(Timestamp.max_seconds32 + 1),
        Timestamp.fromUnix(Timestamp.max_seconds64),
        Timestamp.fromUnix(Timestamp.max_seconds64 + 1),
        Timestamp.fromUnix(-1),
        Timestamp.fromUnix(std.math.minInt(i64)),
        Timestamp.fromUnix(std.math.maxInt(i64)),
        Timestamp.init(1, 5).?,
        Timestamp.init(-5, 123456789).?,
        Timestamp.init(0, Timestamp.max_nanoseconds).?,
        Timestamp.init(std.math.maxInt(i64), Timestamp.max_nanoseconds).?,
    };
    for (cases) |want| {
        // The smallest format that holds the timestamp is what encode picks.
        const smallest = want.smallestFormat();
        const encoded = want.encode().?;
        try expectEqual(smallest, encoded.format);
        try expectEqual(smallest.size(), encoded.len);
        // Every format that can hold it does, and the others refuse it.
        for ([_]Timestamp.Format{ .bits16, .bits32, .bits64, .bits96 }) |format| {
            const fits = switch (format) {
                .bits16 => want.nanoseconds == 0 and @mod(want.seconds, 86_400) == 0 and
                    want.seconds >= 0 and want.seconds <= 65_535 * 86_400,
                .bits32 => want.nanoseconds == 0 and want.seconds >= 0 and want.seconds <= Timestamp.max_seconds32,
                .bits64 => want.seconds >= 0 and want.seconds <= Timestamp.max_seconds64,
                .bits96 => true,
            };
            if (want.encodeAs(format)) |as| {
                try expect(fits);
                try expectEqual(format, as.format);
                const got = Timestamp.decode(as.bytes[0..as.len]).?;
                try expectEqual(want.seconds, got.seconds);
                try expectEqual(want.nanoseconds, got.nanoseconds);
            } else {
                try expect(!fits);
            }
        }
        const again = Timestamp.fromUnixNano(want.toUnixNano()).?;
        try expectEqual(want.toUnixNano(), again.toUnixNano());
    }
    // A timestamp with nanoseconds has no 32-bit format.
    try expect(Timestamp.init(1, 5).?.encodeAs(.bits32) == null);
    try expectEqual(Timestamp.Format.bits64, Timestamp.init(1, 5).?.smallestFormat());

    // Nanoseconds beyond a second are not a timestamp, made up or on the wire.
    try expect(Timestamp.init(0, Timestamp.max_nanoseconds + 1) == null);
    try expect(Timestamp.decode("\xff\xff\xff\xff" ++ "\x00\x00\x00\x00\x00\x00\x00\x00") == null);
    // Nor is a payload of another length.
    try expect(Timestamp.decode("") == null);
    try expect(Timestamp.decode("abc") == null);

    try expectEqual(@as(i128, -500_000_000), Timestamp.init(-1, 500_000_000).?.toUnixNano());
    const split = Timestamp.fromUnixNano(-500_000_000).?;
    try expectEqual(@as(i64, -1), split.seconds);
    try expectEqual(@as(u32, 500_000_000), split.nanoseconds);
    // Outside the range of the seconds field there is no timestamp.
    try expect(Timestamp.fromUnixNano((@as(i128, std.math.maxInt(i64)) + 1) * 1_000_000_000) == null);
}

test "ext: timestamp 16, the days" {
    // The midnight of a day encodes to the day number, and decodes back.
    const encoded = (Timestamp.fromDays(18_262) orelse unreachable).encodeAs(.bits16) orelse unreachable;
    try expectEqual(@as(usize, 2), encoded.len);
    try expectEqual([2]u8{ 0x47, 0x56 }, encoded.bytes[0..2].*);
    const decoded = Timestamp.decode(encoded.bytes[0..2]).?;
    try expectEqual(@as(i64, 18_262 * 86_400), decoded.seconds);
    try expectEqual(@as(u32, 0), decoded.nanoseconds);
    // The days of the format: none before the epoch, and 65,535 is the last.
    try expect((Timestamp.fromDays(-1) orelse unreachable).encodeAs(.bits16) == null);
    try expect((Timestamp.fromDays(65_535) orelse unreachable).encodeAs(.bits16) != null);
    try expect((Timestamp.fromDays(65_536) orelse unreachable).encodeAs(.bits16) == null);
    // A value with a time of day is not a whole day.
    try expect((Timestamp.init(1, 0) orelse unreachable).encodeAs(.bits16) == null);
    try expect((Timestamp.init(86_400, 5) orelse unreachable).encodeAs(.bits16) == null);
    // The smallest-format choice keeps an instant in the wider formats: an
    // instant that falls on a midnight is still an instant.
    try expectEqual(Timestamp.Format.bits32, Timestamp.fromDays(0).?.smallestFormat());
}

test "ext: ap numbers" {
    var buf: [16]u8 = undefined;

    // A float decomposes exactly, and converts back only when that is exact.
    const tenth = ext.ApFloat.fromFloat(f64, 0.1, &buf).?;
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

    // The sign travels with the value.
    const negative = ext.ApFloat{ .negative = true, .mantissa = &.{3}, .exponent = -1 };
    try expectEqual(@as(f64, -1.5), negative.toFloat(f64).?);
    try expectEqual(@as(f16, -1.5), negative.toFloat(f16).?);
    try expectEqual(@as(f80, -1.5), negative.toFloat(f80).?);
    try expectEqual(@as(f128, -1.5), negative.toFloat(f128).?);
    const negative_zero = ext.ApFloat{ .negative = true, .mantissa = &.{}, .exponent = 0 };
    try expect(std.math.signbit(negative_zero.toFloat(f64).?));
    const min = ext.ApFloat{ .negative = true, .mantissa = "\x80\x00\x00\x00\x00\x00\x00\x00", .exponent = 0 };
    try expectEqual(@as(i64, std.math.minInt(i64)), min.toInt(i64).?);
    try expect(min.toInt(u64) == null);

    // Zero bytes at the end of a base-2 mantissa only raise its exponent:
    // 2^128 * 2^-128 is 1, written with 17 bytes or with one.
    const padded = ext.ApFloat{ .negative = false, .mantissa = "\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00", .exponent = -128 };
    try expectEqual(@as(f64, 1), padded.toFloat(f64).?);
    try expectEqual(@as(u8, 1), padded.toInt(u8).?);
    // A negative exponent is fine while nothing is lost: 6 * 2^-1 is 3, and
    // 3 * 2^-1 is not an integer.
    try expectEqual(@as(i64, 3), (ext.ApFloat{ .negative = false, .mantissa = &.{6}, .exponent = -1 }).toInt(i64).?);
    try expect((ext.ApFloat{ .negative = false, .mantissa = &.{3}, .exponent = -1 }).toInt(i64) == null);
    // In base 10 a zero byte is 256, which is part of the value: this is 2560.
    // What an exponent can remove are digits: 200 * 10^-2 is Python's Decimal("2.00").
    try expectEqual(@as(i64, 2560), (ext.ApDecimal{ .negative = false, .mantissa = "\x01\x00", .exponent = 1 }).toInt(i64).?);
    try expect((ext.ApDecimal{ .negative = false, .mantissa = "\x01\x00", .exponent = -2 }).toInt(i64) == null);
    const two = ext.ApDecimal{ .negative = false, .mantissa = "\xc8", .exponent = -2 };
    try expectEqual(@as(i64, 2), two.toInt(i64).?);
    try expectEqual(@as(i8, 2), two.toInt(i8).?);
    try expect((ext.ApDecimal{ .negative = false, .mantissa = "\xc9", .exponent = -1 }).toInt(i64) == null);

    // An exponent at either end of its range is refused at once, without an
    // overflow and without a long loop.
    const top = std.math.maxInt(i64);
    const bottom = std.math.minInt(i64);
    try expect((ext.ApFloat{ .negative = false, .mantissa = &.{2}, .exponent = top }).toFloat(f64) == null);
    try expect((ext.ApFloat{ .negative = false, .mantissa = &.{3}, .exponent = top }).toFloat(f64) == null);
    try expect((ext.ApFloat{ .negative = false, .mantissa = &.{1}, .exponent = top }).toInt(i64) == null);
    try expect((ext.ApFloat{ .negative = false, .mantissa = &.{1}, .exponent = bottom }).toInt(i64) == null);
    try expect((ext.ApDecimal{ .negative = false, .mantissa = &.{1}, .exponent = bottom }).toInt(i64) == null);
    // An exponent in range converts.
    try expectEqual(@as(f64, 0.5), (ext.ApFloat{ .negative = false, .mantissa = &.{1}, .exponent = -1 }).toFloat(f64).?);
    try expectEqual(@as(u64, 1 << 63), (ext.ApFloat{ .negative = false, .mantissa = &.{1}, .exponent = 63 }).toInt(u64).?);

    // Payloads.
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
        const number = ext.ApFloat.decode(payload) orelse return error.TestUnexpectedResult;
        try expect(number.mantissa.len <= 1);
        // Encoding the fields again gives the same payload.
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
    // Leading zero bytes of the mantissa are not part of the value.
    try expectEqualSlices(u8, "\x96", ext.ApDecimal.decode("\x3e\x00\x00\x96").?.mantissa);
    // A malformed payload: none, an exponent field cut off, of no byte, or
    // of more than eight bytes.
    try expect(ext.ApFloat.decode("") == null);
    try expect(ext.ApFloat.decode("\x42\x00") == null);
    try expect(ext.ApFloat.decode("\x40") == null);
    try expect(ext.ApFloat.decode("\x4f\x01\x02\x03\x04\x05\x06\x07\x08\x09\x01") == null);
}

test "ext: apint" {
    // Leading zero bytes are not part of the value, whatever the width of
    // the type.
    try expectEqual(@as(u8, 5), ext.apintToInt(u8, false, "\x00\x00\x05").?);
    try expectEqual(@as(u8, 5), ext.apintToInt(u8, false, "\x05").?);
    try expectEqual(@as(u3, 5), ext.apintToInt(u3, false, "\x00\x00\x00\x05").?);
    try expectEqual(@as(u128, 0x0100), ext.apintToInt(u128, false, "\x00\x00\x01\x00").?);
    try expect(ext.apintToInt(u8, false, "\x00\x01\x00") == null);
    try expect(ext.apintToInt(u8, false, "\x01\x00") == null);

    // The sign is the type code, and the payload is the magnitude: -1 is 1.
    try expectEqual(@as(i8, -128), ext.apintToInt(i8, true, "\x80").?);
    try expect(ext.apintToInt(i8, true, "\x81") == null);
    try expectEqual(@as(i8, -1), ext.apintToInt(i8, true, "\x01").?);
    try expect(ext.apintToInt(i8, true, "\xff") == null);
    try expectEqual(@as(i16, -255), ext.apintToInt(i16, true, "\xff").?);
    try expect(ext.apintToInt(u8, true, "\x01") == null);
    try expectEqual(@as(u8, 0), ext.apintToInt(u8, true, "\x00").?);

    // Any width.
    const zeros: [256]u8 = @splat(0);
    const big = [_]u8{1} ++ zeros;
    try expectEqual(@as(u2049, 1) << 2048, ext.apintToInt(u2049, false, &big).?);
    try expectEqual(@as(i2049, -(1 << 2048)), ext.apintToInt(i2049, true, &big).?);
}

const zeros_24: [24]u8 = @splat(0);

test "ext: typed array headers" {
    // The column-major bit is the third one. It must not widen the dimensions.
    {
        const header = ext.TypedArrayHeader.decode(-11, "\x04\x02ab").?;
        try expect(header.column_major);
        try expectEqual(@as(usize, 1), header.ndim);
        try expectEqual(@as(u64, 2), header.dim(0));
        try expectEqual(ext.DimSize.one, header.dim_size);
        try expectEqualSlices(u8, "ab", header.data);
    }
    {
        // sint32, column-major, with dimensions of eight bytes: 2 by 3.
        const payload = "\x67" ++ "\x00\x00\x00\x00\x00\x00\x00\x02" ++ "\x00\x00\x00\x00\x00\x00\x00\x03" ++ zeros_24;
        const header = ext.TypedArrayHeader.decode(@backingInt(ExtMarker.num_2d_array), payload).?;
        try expect(header.column_major);
        try expectEqual(@as(usize, 2), header.ndim);
        try expectEqual(@as(u64, 2), header.dim(0));
        try expectEqual(@as(u64, 3), header.dim(1));
        try expectEqual(ext.DimSize.eight, header.dim_size);
        try expectEqual(@as(?u64, 6), header.elemCount());
        try expectEqual(@as(usize, 24), (ext.TypedArrayHeader.byteCount(header, 6) orelse return error.TestUnexpectedResult));
        try expectEqual(@as(u16, 32), header.elem.bits);
    }
    // The lowest two bits give the width of a dimension: 1, 2, 4, or 8 bytes.
    for ([_]u8{ 0x00, 0x01, 0x02, 0x03 }) |width_bits| {
        const width = @as(usize, 1) << @intCast(width_bits);
        var payload: [1 + 8 + 1]u8 = @splat(0);
        payload[0] = width_bits;
        payload[1 + width - 1] = 1;
        const header = ext.TypedArrayHeader.decode(-11, payload[0 .. 1 + width + 1]).?;
        try expectEqual(@as(u64, 1), header.dim(0));
        try expectEqual(width, header.dim_size.bytes());
    }

    // A bool array whose dimension claims 2^64 - 1 elements is malformed,
    // and so is one that claims a length the data does not have.
    try expect(ext.TypedArrayHeader.decode(-11, "\x0b" ++ "\xff\xff\xff\xff\xff\xff\xff\xff") == null);
    try expect(ext.TypedArrayHeader.decode(-11, "\x00\x03ab") == null);
    try expect(ext.TypedArrayHeader.decode(-11, "\x00\x03abc") != null);
    // Not a typed array, no payload, or no dimensions.
    try expect(ext.TypedArrayHeader.decode(0, "\x00\x01a") == null);
    try expect(ext.TypedArrayHeader.decode(-11, "") == null);
    try expect(ext.TypedArrayHeader.decode(-14, "\x00\x00") == null);
    try expect(ext.TypedArrayHeader.decode(-14, "") == null);
}

/// Decodes a hex string. Spaces are ignored.
fn hexBytes(hex: []const u8) ![]u8 {
    var digits: std.ArrayList(u8) = .empty;
    defer digits.deinit(allocator);
    for (hex) |c| {
        if (c != ' ') try digits.append(allocator, c);
    }
    const out = try allocator.alloc(u8, digits.items.len / 2);
    errdefer allocator.free(out);
    _ = try std.fmt.hexToBytes(out, digits.items);
    return out;
}

test "ext: deflate and inflate" {
    // A raw deflate stream made by zlib, and the document it holds.
    const zlib_doc = try hexBytes("9BB434233527275F0B00");
    defer allocator.free(zlib_doc);
    const plain = try ext.inflate(allocator, zlib_doc);
    defer allocator.free(plain);
    try expectEqualStrings("\x92\xa5hello*", plain);

    // The same document through this implementation's compressor, at every
    // level.
    for ([_]ext.DeflateLevel{ .fastest, .default, .best }) |level| {
        const compressed = try ext.deflate(allocator, plain, level);
        defer allocator.free(compressed);
        const restored = try ext.inflate(allocator, compressed);
        defer allocator.free(restored);
        try expectEqualStrings(plain, restored);
    }

    // zlib's stream for the array 0..99, which is long enough to compress.
    const numbers = try hexBytes(
        "BBC390C2C0C8C4CCC2CAC6CEC1C9C5CDC3CBC72F2028242C222A262E2129252D232B27" ++
            "AFA0A8A4ACA2AAA6AEA1A9A5ADA3ABA76F6068646C626A666E6169656D636B67" ++
            "EFE0E8E4ECE2EAE6EEE1E9E5EDE3EBE71F1018141C121A161E1119151D131B17" ++
            "9F9098940C00",
    );
    defer allocator.free(numbers);
    const expanded = try ext.inflate(allocator, numbers);
    defer allocator.free(expanded);
    try expectEqual(@as(usize, 103), expanded.len);
    try expectEqualStrings("\xdc\x00\x64", expanded[0..3]);
    for (expanded[3..], 0..) |byte, i| try expectEqual(@as(u8, @intCast(i)), byte);

    // The empty stream inflates to nothing.
    const empty_stream = try hexBytes("03 00");
    defer allocator.free(empty_stream);
    const nothing = try ext.inflate(allocator, empty_stream);
    defer allocator.free(nothing);
    try expectEqual(@as(usize, 0), nothing.len);

    // A stream that is not deflate fails with the reason, not with the
    // reader's blanket error.
    const garbage = [_]u8{ 0xff, 0xff, 0xff, 0xff, 0xff };
    try expectError(error.InvalidBlockType, ext.inflate(allocator, &garbage));
    // A stream that stops inside a block.
    try expectError(error.EndOfStream, ext.inflate(allocator, "\x05"));
    try expectError(error.EndOfStream, ext.inflate(allocator, ""));

    // Running out of memory is reported as such, at whichever allocation.
    for (0..6) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        if (ext.deflate(failing.allocator(), plain, .default)) |compressed| {
            allocator.free(compressed);
        } else |err| {
            try expectEqual(error.OutOfMemory, err);
        }
    }
    var failing_inflate = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try expectError(error.OutOfMemory, ext.inflate(failing_inflate.allocator(), zlib_doc));
}
