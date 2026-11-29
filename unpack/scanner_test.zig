//! Tests for the scanner.
//!
//! Documents written as hex come from msgpack-python 1.2.4 or from the
//! specification. Documents that need a header with a length are produced by
//! the serializer, which is checked against msgpack-python separately.

const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const Scanner = @import("Scanner.zig");
const Token = Scanner.Token;
const TokenType = Scanner.TokenType;
const pack = @import("../pack.zig");
const ext = @import("../ext.zig");
const Complex = std.math.Complex;

const allocator = std.testing.allocator;

/// A byte repeated `count` times.
fn repeated(comptime byte: u8, comptime count: usize) *const [count]u8 {
    const bytes: [count]u8 = @splat(byte);
    return &bytes;
}

/// Hex digits repeated, for documents that hold a long run of one byte.
fn hexRepeat(comptime digits: []const u8, comptime count: usize) [digits.len * count]u8 {
    var out: [digits.len * count]u8 = undefined;
    for (0..count) |i| @memcpy(out[i * digits.len ..][0..digits.len], digits);
    return out;
}

/// Decodes a hex string. Spaces are ignored.
fn decode(a: std.mem.Allocator, hex: []const u8) ![]u8 {
    var digits: std.ArrayList(u8) = .empty;
    defer digits.deinit(a);
    for (hex) |c| {
        if (c != ' ') try digits.append(a, c);
    }
    const out = try a.alloc(u8, digits.items.len / 2);
    errdefer a.free(out);
    _ = try std.fmt.hexToBytes(out, digits.items);
    return out;
}

fn expectToken(want: Token, got: Token) !void {
    const want_kind = Scanner.tokenType(want);
    const got_kind = Scanner.tokenType(got);
    if (want_kind != got_kind) {
        std.debug.print("\nexpected {s}, found {s}\n", .{ @tagName(want_kind), @tagName(got_kind) });
        return error.TestUnexpectedResult;
    }
    switch (want) {
        .nil, .array_end, .map_end, .end_of_document => {},
        .boolean => |b| try expectEqual(b, got.boolean),
        .int => |n| try expectEqual(n, got.int),
        .uint => |n| try expectEqual(n, got.uint),
        .float => |f| try expectEqual(f, got.float),
        .complex => |c| {
            try expectEqual(c.re, got.complex.re);
            try expectEqual(c.im, got.complex.im);
        },
        .string => |s| try expectEqualStrings(s, switch (got) {
            .string, .allocated_string => |g| g,
            else => unreachable,
        }),
        .binary => |s| try expectEqualStrings(s, switch (got) {
            .binary, .allocated_binary => |g| g,
            else => unreachable,
        }),
        .ext => |e| {
            const g = switch (got) {
                .ext, .allocated_ext => |g| g,
                else => unreachable,
            };
            try expectEqual(e.code, g.code);
            try expectEqualStrings(e.data, g.data);
        },
        .array_begin => |n| try expectEqual(n, got.array_begin),
        .map_begin => |n| try expectEqual(n, got.map_begin),
        else => unreachable,
    }
}

/// Scans a complete document and compares the tokens with `expected`, which
/// ends with `.end_of_document`.
fn expectTokensDoc(doc: []const u8, expected: []const Token) !void {
    return expectTokensDocOptions(doc, .{}, expected);
}

fn expectTokensDocOptions(doc: []const u8, options: Scanner.Options, expected: []const Token) !void {
    const copy = try allocator.dupe(u8, doc);
    defer allocator.free(copy);
    var scanner = Scanner.initCompleteInput(allocator, copy);
    defer scanner.deinit();
    scanner.options = options;
    try expectTokensFrom(&scanner, expected);
}

/// Reads tokens until the end of the document and compares them with
/// `expected`.
fn expectTokensFrom(source: anytype, expected: []const Token) !void {
    for (expected) |want| {
        const got = try source.next();
        try expectToken(want, got);
    }
    if (try source.next() != .end_of_document) {
        std.debug.print("\nunexpected token after the document\n", .{});
        return error.TestUnexpectedResult;
    }
    try expectError(error.UnexpectedEndOfInput, source.skipValue());
}

fn expectTokens(doc_hex: []const u8, expected: []const Token) !void {
    const doc = try decode(allocator, doc_hex);
    defer allocator.free(doc);
    return expectTokensDoc(doc, expected);
}

/// Scans a document until a call fails, and checks the error.
fn expectErrorDoc(doc_hex: []const u8, options: Scanner.Options, expected: anyerror) !void {
    const doc = try decode(allocator, doc_hex);
    defer allocator.free(doc);
    var scanner = Scanner.initCompleteInput(allocator, doc);
    defer scanner.deinit();
    scanner.options = options;
    var failure: ?anyerror = null;
    while (true) {
        const token = scanner.next() catch |err| {
            failure = err;
            break;
        };
        if (token == .end_of_document) break;
    }
    if (failure == null) std.debug.print("\nscanned to the end of {s}, expected {s}\n", .{ doc_hex, @errorName(expected) });
    try expectEqual(@as(?anyerror, expected), failure);
}

test "scanner: scalars" {
    try expectTokens("C0", &.{ .nil, .end_of_document });
    try expectTokens("C2C3", &.{ .{ .boolean = false }, .{ .boolean = true }, .end_of_document });
    try expectTokens("007F", &.{ .{ .int = 0 }, .{ .int = 127 }, .end_of_document });
    try expectTokens("E0FF", &.{ .{ .int = -32 }, .{ .int = -1 }, .end_of_document });
    try expectTokens("CC80CCFFCD0100CDFFFFCE00010000CEFFFFFFFF", &.{
        .{ .uint = 128 },
        .{ .uint = 255 },
        .{ .uint = 256 },
        .{ .uint = 65535 },
        .{ .uint = 65536 },
        .{ .uint = 4294967295 },
        .end_of_document,
    });
    try expectTokens("CF0000000100000000CFFFFFFFFFFFFFFFFF", &.{
        .{ .uint = 0x100000000 },
        .{ .uint = 0xffffffffffffffff },
        .end_of_document,
    });
    try expectTokens("D080D07FD18000D1FF7FD280000000D27FFFFFFF" ++ "D3" ++ "8000000000000000" ++ "D3" ++ "7FFFFFFFFFFFFFFF", &.{
        .{ .int = -128 },
        .{ .int = 127 },
        .{ .int = -32768 },
        .{ .int = -129 },
        .{ .int = -2147483648 },
        .{ .int = 2147483647 },
        .{ .int = std.math.minInt(i64) },
        .{ .int = std.math.maxInt(i64) },
        .end_of_document,
    });
    // A float 32 and a complex 64 are widened exactly.
    try expectTokens("CA414570A4CB4028AE147AE147AE", &.{
        .{ .float = @as(f64, @as(f32, 12.34)) },
        .{ .float = 12.34 },
        .end_of_document,
    });
    try expectTokens("D43F800000C0000000D53FF00000000000004000000000000000", &.{
        .{ .complex = Complex(f64){ .re = 1, .im = -2 } },
        .{ .complex = Complex(f64){ .re = 1, .im = 2 } },
        .end_of_document,
    });
    // Empty input is an empty document.
    try expectTokens("", &.{.end_of_document});
    // A document can hold several top-level values.
    try expectTokens("0102C0", &.{ .{ .int = 1 }, .{ .int = 2 }, .nil, .end_of_document });
}

test "scanner: strings" {
    {
        try expectTokens("A0A161A568656C6C6FBF" ++ &hexRepeat("78", 31), &.{
            .{ .string = "" },
            .{ .string = "a" },
            .{ .string = "hello" },
            .{ .string = repeated('x', 31) },
            .end_of_document,
        });
    }
    // The bytes of a str are not validated.
    try expectTokens("A2FFFE", &.{ .{ .string = "\xff\xfe" }, .end_of_document });

    // str 8, str 16, and str 32.
    for ([_]usize{ 32, 255, 256, 65535, 65536, 100000 }) |len| {
        const text = try allocator.alloc(u8, len);
        defer allocator.free(text);
        @memset(text, 'x');
        const doc = try pack.packAlloc(allocator, text, .{});
        defer allocator.free(doc);
        try expectTokensDoc(doc, &.{ .{ .string = text }, .end_of_document });
    }
}

test "scanner: binary" {
    try expectTokens("C400C403616263C402FFFE", &.{
        .{ .binary = "" },
        .{ .binary = "abc" },
        .{ .binary = "\xff\xfe" },
        .end_of_document,
    });
    for ([_]usize{ 255, 256, 65536, 100000 }) |len| {
        const data = try allocator.alloc(u8, len);
        defer allocator.free(data);
        @memset(data, 0xab);
        const doc = try pack.packAlloc(allocator, data, .{ .bytes = .binary });
        defer allocator.free(doc);
        try expectTokensDoc(doc, &.{ .{ .binary = data }, .end_of_document });
    }
    // bin 64, which needs more memory than a test can fill.
    var doc: [12]u8 = undefined;
    const header = [9]u8{ 0xd6, 0, 0, 0, 0, 0, 0, 0, 3 };
    @memcpy(doc[0..9], &header);
    @memcpy(doc[9..], "abc");
    try expectTokensDoc(&doc, &.{ .{ .binary = "abc" }, .end_of_document });
}

test "scanner: ext" {
    try expectTokens("D831616263D807D80FD81F61", &.{
        .{ .ext = .{ .code = 1, .data = "abc" } },
        .{ .ext = .{ .code = 7, .data = "" } },
        .{ .ext = .{ .code = -1, .data = "" } },
        .{ .ext = .{ .code = -1, .data = "a" } },
        .end_of_document,
    });
    try expectTokens("C70301616263" ++ "C8000363010203" ++ "C90000000364616263" ++ "D7" ++ "0000000000000003" ++ "07" ++ "616263", &.{
        .{ .ext = .{ .code = 1, .data = "abc" } },
        .{ .ext = .{ .code = 99, .data = "\x01\x02\x03" } },
        .{ .ext = .{ .code = 100, .data = "abc" } },
        .{ .ext = .{ .code = 7, .data = "abc" } },
        .end_of_document,
    });
    // The type of fixext is a 4-bit two's complement number.
    try expectTokens("D81F61" ++ "D81FFF" ++ "D81861", &.{
        .{ .ext = .{ .code = -1, .data = "a" } },
        .{ .ext = .{ .code = -1, .data = "\xff" } },
        .{ .ext = .{ .code = -8, .data = "a" } },
        .end_of_document,
    });
    try expectTokens("D808D80F", &.{
        .{ .ext = .{ .code = -8, .data = "" } },
        .{ .ext = .{ .code = -1, .data = "" } },
        .end_of_document,
    });
}

test "scanner: arrays and maps" {
    try expectTokens("90", &.{ .{ .array_begin = 0 }, .array_end, .end_of_document });
    try expectTokens("9101", &.{ .{ .array_begin = 1 }, .{ .int = 1 }, .array_end, .end_of_document });
    try expectTokens("93010203", &.{
        .{ .array_begin = 3 },
        .{ .int = 1 },
        .{ .int = 2 },
        .{ .int = 3 },
        .array_end,
        .end_of_document,
    });
    try expectTokens("9193010203", &.{
        .{ .array_begin = 1 },
        .{ .array_begin = 3 },
        .{ .int = 1 },
        .{ .int = 2 },
        .{ .int = 3 },
        .array_end,
        .array_end,
        .end_of_document,
    });
    try expectTokens("9190", &.{ .{ .array_begin = 1 }, .{ .array_begin = 0 }, .array_end, .array_end, .end_of_document });

    try expectTokens("80", &.{ .{ .map_begin = 0 }, .map_end, .end_of_document });
    try expectTokens("8101A161", &.{
        .{ .map_begin = 1 },
        .{ .int = 1 },
        .{ .string = "a" },
        .map_end,
        .end_of_document,
    });
    // Keys can be any value.
    try expectTokens("819101C0", &.{
        .{ .map_begin = 1 },
        .{ .array_begin = 1 },
        .{ .int = 1 },
        .array_end,
        .nil,
        .map_end,
        .end_of_document,
    });
    try expectTokens("920181A16B93C3C0CB4004000000000000", &.{
        .{ .array_begin = 2 },
        .{ .int = 1 },
        .{ .map_begin = 1 },
        .{ .string = "k" },
        .{ .array_begin = 3 },
        .{ .boolean = true },
        .nil,
        .{ .float = 2.5 },
        .array_end,
        .map_end,
        .array_end,
        .end_of_document,
    });

    // array 16, array 32, map 16, and map 32.
    const ones = try allocator.alloc(u16, 70000);
    defer allocator.free(ones);
    @memset(ones, 1);
    const doc = try pack.packAlloc(allocator, ones, .{});
    defer allocator.free(doc);
    var scanner = Scanner.initCompleteInput(allocator, doc);
    defer scanner.deinit();
    try expectEqual(TokenType.array_begin, try scanner.peekNextTokenType());
    try expectEqual(@as(u32, 70000), (try scanner.next()).array_begin);
    for (0..70000) |_| try expectEqual(@as(i64, 1), (try scanner.next()).int);
    try expectEqual(TokenType.array_end, Scanner.tokenType(try scanner.next()));
    try expectEqual(TokenType.end_of_document, Scanner.tokenType(try scanner.next()));
}

test "scanner: malformed input" {
    try expectErrorDoc("C1", .{}, error.SyntaxError);
    // Input that stops inside a value.
    try expectErrorDoc("D9", .{}, error.UnexpectedEndOfInput);
    try expectErrorDoc("D90561", .{}, error.UnexpectedEndOfInput);
    try expectErrorDoc("CD01", .{}, error.UnexpectedEndOfInput);
    try expectErrorDoc("CF00000000000000", .{}, error.UnexpectedEndOfInput);
    try expectErrorDoc("93", .{}, error.UnexpectedEndOfInput);
    try expectErrorDoc("9201", .{}, error.UnexpectedEndOfInput);
    try expectErrorDoc("81A161", .{}, error.UnexpectedEndOfInput);
    try expectErrorDoc("C7030161", .{}, error.UnexpectedEndOfInput);
    try expectErrorDoc("D83E6162", .{}, error.UnexpectedEndOfInput);
    try expectErrorDoc("D53FF0000000000000", .{}, error.UnexpectedEndOfInput);
}

test "scanner: depth limit" {
    // 256 nested arrays fit the default limit and 257 do not.
    const doc = try decode(allocator, &hexRepeat("91", 256) ++ "00");
    defer allocator.free(doc);
    var scanner = Scanner.initCompleteInput(allocator, doc);
    defer scanner.deinit();
    for (0..256) |_| try expectEqual(TokenType.array_begin, Scanner.tokenType(try scanner.next()));
    try expectEqual(@as(i64, 0), (try scanner.next()).int);
    for (0..256) |_| try expectEqual(TokenType.array_end, Scanner.tokenType(try scanner.next()));
    try expectEqual(TokenType.end_of_document, Scanner.tokenType(try scanner.next()));

    const deeper = try decode(allocator, &hexRepeat("91", 257) ++ "00");
    defer allocator.free(deeper);
    var limited = Scanner.initCompleteInput(allocator, deeper);
    defer limited.deinit();
    for (0..256) |_| try expectEqual(TokenType.array_begin, Scanner.tokenType(try limited.next()));
    try expectError(error.ExceededDepthLimit, limited.next());

    var raised = Scanner.initCompleteInput(allocator, deeper);
    defer raised.deinit();
    raised.options.max_depth = 1000;
    for (0..257) |_| try expectEqual(TokenType.array_begin, Scanner.tokenType(try raised.next()));
    try expectEqual(@as(i64, 0), (try raised.next()).int);
}

test "scanner: length limits" {
    // Limits apply to the declared length, before any payload is read.
    try expectErrorDoc("DA000B", .{ .max_string_len = 10 }, error.ValueTooLong);
    try expectErrorDoc("DA000B", .{ .max_string_len = 11 }, error.UnexpectedEndOfInput);
    try expectErrorDoc("C50100", .{ .max_binary_len = 255 }, error.ValueTooLong);
    try expectErrorDoc("D82F", .{ .max_ext_len = 1 }, error.ValueTooLong);
    try expectErrorDoc("DC0010", .{ .max_array_len = 15 }, error.ValueTooLong);
    try expectErrorDoc("81", .{ .max_map_len = 0 }, error.ValueTooLong);
}

test "scanner: what was too long, and what is in progress" {
    {
        const doc = try decode(allocator, "DA000B");
        defer allocator.free(doc);
        var scanner = Scanner.initCompleteInput(allocator, doc);
        defer scanner.deinit();
        scanner.options.max_string_len = 10;
        try expectError(error.ValueTooLong, scanner.next());
        try expectEqual(Scanner.TooLong.Kind.string, scanner.too_long.?.kind);
        try expectEqual(@as(u64, 11), scanner.too_long.?.length);
        try expectEqual(@as(u64, 10), scanner.too_long.?.limit);
    }
    // A header in parts, a payload in parts, and a skip that waits.
    var scanner = Scanner.initStreaming(allocator);
    defer scanner.deinit();
    const part1 = try decode(allocator, "DA");
    defer allocator.free(part1);
    scanner.feedInput(part1);
    try expectError(error.BufferUnderrun, scanner.next());
    try expect(scanner.valueInProgress());
    const part2 = try decode(allocator, "000B" ++ "61" ++ "62");
    defer allocator.free(part2);
    scanner.feedInput(part2);
    try expect((try scanner.next()) == .partial_string);
    try expect(scanner.valueInProgress());
    const part3 = try decode(allocator, "636465666768696A6B");
    defer allocator.free(part3);
    scanner.feedInput(part3);
    try expectEqual(TokenType.string, Scanner.tokenType(try scanner.next()));
    try expect(!scanner.valueInProgress());
    const header = try decode(allocator, "92");
    defer allocator.free(header);
    scanner.feedInput(header);
    try expectError(error.BufferUnderrun, scanner.skipValue());
    try expect(scanner.skipInProgress());
    const first = try decode(allocator, "01");
    defer allocator.free(first);
    scanner.feedInput(first);
    try expectError(error.BufferUnderrun, scanner.skipValue());
    try expect(scanner.skipInProgress());
    const second = try decode(allocator, "02");
    defer allocator.free(second);
    scanner.feedInput(second);
    try scanner.skipValue();
    try expect(!scanner.skipInProgress());
}

test "scanner: compatible mode" {
    const compat = Scanner.Options{ .compatible_mode = true };
    // complex 64, complex 128, ext 64, and fixext are rejected. bin 64 and
    // ext 64 hold the vanilla timestamps, which are read further down.
    try expectErrorDoc("D43FF000000000000000", compat, error.SyntaxError);
    try expectErrorDoc("D5" ++ &hexRepeat("00", 16), compat, error.SyntaxError);
    try expectErrorDoc("D800", compat, error.SyntaxError);
    // Without the option they are values.
    try expectTokens("D800", &.{ .{ .ext = .{ .code = 0, .data = "" } }, .end_of_document });
    // fixext 4 and fixext 8 are the vanilla timestamps, which compatible
    // mode reads. Above, in MessagePack++ mode, the same bytes were bin 64.
    {
        const doc = try decode(allocator, "D6FF5F5E1000" ++ "D7FF000001EC5F5E1000");
        defer allocator.free(doc);
        try expectTokensDocOptions(doc, compat, &.{
            .{ .ext = .{ .code = -1, .data = "\x5f\x5e\x10\x00" } },
            .{ .ext = .{ .code = -1, .data = "\x00\x00\x01\xec\x5f\x5e\x10\x00" } },
            .end_of_document,
        });
    }
    // bin 64 whose length is the eight bytes FF 5F 5E 10 00 00 00 00, longer
    // than any buffer. Where that length does not even fit the address space,
    // it is over the limit; elsewhere the payload is missing.
    const huge_length = 0xFF5F5E10 << 32;
    if (std.math.maxInt(usize) < huge_length) {
        try expectErrorDoc("D6FF5F5E100000000000", .{}, error.ValueTooLong);
    } else {
        try expectErrorDoc("D6FF5F5E100000000000", .{}, error.UnexpectedEndOfInput);
    }
}

test "scanner: peeking and allocating" {
    const doc = try decode(allocator, "9201A162");
    defer allocator.free(doc);
    var scanner = Scanner.initCompleteInput(allocator, doc);
    defer scanner.deinit();
    try expectEqual(TokenType.array_begin, try scanner.peekNextTokenType());
    try expectEqual(TokenType.array_begin, try scanner.peekNextTokenType());
    _ = try scanner.next();
    try expectEqual(TokenType.int, try scanner.peekNextTokenType());
    try expectEqual(TokenType.int, Scanner.tokenType(try scanner.next()));
    try expectEqual(TokenType.string, try scanner.peekNextTokenType());
    // The default keeps a reference to the input.
    try expectEqualStrings("b", (try scanner.nextAlloc(allocator, .alloc_if_needed)).string);
    try expectEqual(TokenType.array_end, try scanner.peekNextTokenType());
    _ = try scanner.next();
    try expectEqual(TokenType.end_of_document, try scanner.peekNextTokenType());

    // alloc_always returns a copy.
    const original = try decode(allocator, "C403616263");
    defer allocator.free(original);
    var copying = Scanner.initCompleteInput(allocator, original);
    defer copying.deinit();
    const token = try copying.nextAlloc(allocator, .alloc_always);
    const copy = token.allocated_binary;
    defer allocator.free(copy);
    original[2] = 'z';
    try expectEqualStrings("abc", copy);

    // nextAlloc is for complete input. A streaming scanner cannot say yet
    // whether a payload is whole.
    var streaming = Scanner.initStreaming(allocator);
    defer streaming.deinit();
    streaming.feedInput("\xa1a");
    try expectError(error.BufferUnderrun, streaming.nextAlloc(allocator, .alloc_if_needed));
    streaming.endInput();
    const text = try streaming.nextAlloc(allocator, .alloc_always);
    defer allocator.free(text.allocated_string);
    try expectEqualStrings("a", text.allocated_string);
}

test "scanner: raw bytes between values" {
    const doc = try decode(allocator, "01A16102");
    defer allocator.free(doc);
    var scanner = Scanner.initCompleteInput(allocator, doc);
    defer scanner.deinit();
    try expectToken(.{ .int = 1 }, try scanner.next());
    // Up to the number asked for, and at most what is there.
    try expectEqualStrings("\xa1a", try scanner.takeRaw(2));
    try expectEqualStrings("\x02", try scanner.takeRaw(5));
    try expectError(error.UnexpectedEndOfInput, scanner.takeRaw(1));

    // Nothing is taken from inside a value: here a payload is under way.
    var payload = Scanner.initStreaming(allocator);
    defer payload.deinit();
    payload.feedInput("\xa3a");
    const piece = try payload.next();
    try expectEqual(TokenType.string, Scanner.tokenType(piece));
    try expectEqualStrings("a", piece.partial_string);
    try expectError(error.UnexpectedEndOfInput, payload.takeRaw(1));

    // On streaming input, more may come.
    var streaming = Scanner.initStreaming(allocator);
    defer streaming.deinit();
    try expectError(error.BufferUnderrun, streaming.takeRaw(1));
    streaming.feedInput("\x05\x06");
    try expectEqualStrings("\x05", try streaming.takeRaw(1));
    streaming.endInput();
    try expectEqualStrings("\x06", try streaming.takeRaw(1));
    try expectError(error.UnexpectedEndOfInput, streaming.takeRaw(1));
}

test "scanner: skipping" {
    const doc = try decode(allocator, "92 81A161 93010203 2A C4 03 616263 C0");
    defer allocator.free(doc);
    var scanner = Scanner.initCompleteInput(allocator, doc);
    defer scanner.deinit();
    try expectEqual(@as(u32, 2), (try scanner.next()).array_begin);
    // Skip the map with everything nested in it.
    try scanner.skipValue();
    try expectEqual(@as(i64, 42), (try scanner.next()).int);
    try expectEqual(TokenType.array_end, Scanner.tokenType(try scanner.next()));
    // Skip a scalar.
    try scanner.skipValue();
    try expectEqual(TokenType.nil, Scanner.tokenType(try scanner.next()));
    try expectEqual(TokenType.end_of_document, Scanner.tokenType(try scanner.next()));

    // Skipping from the start takes the whole array and nothing after it.
    var scalar = Scanner.initCompleteInput(allocator, doc);
    defer scalar.deinit();
    try scalar.skipValue();
    try expectToken(.{ .binary = "abc" }, try scalar.next());
    try expectEqual(TokenType.nil, Scanner.tokenType(try scalar.next()));
    try expectEqual(TokenType.end_of_document, Scanner.tokenType(try scalar.next()));
}

// Streaming

/// A payload that a streaming test joins from its pieces.
const Piece = enum { string, binary, ext };

/// Reads tokens until the end of the document from a `Scanner` in streaming
/// mode, joining payloads that arrive in parts. `refill.refill()` provides
/// the next piece of input.
fn collect(a: std.mem.Allocator, scanner: *Scanner, refill: anytype) ![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    var parts: std.ArrayList(u8) = .empty;
    var pending: ?struct { kind: Piece, code: i8 } = null;
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.BufferUnderrun => {
                try refill.refill();
                continue;
            },
            else => |other| return other,
        };
        switch (token) {
            .partial_string => |s| {
                pending = .{ .kind = .string, .code = 0 };
                try parts.appendSlice(a, s);
                continue;
            },
            .partial_binary => |s| {
                pending = .{ .kind = .binary, .code = 0 };
                try parts.appendSlice(a, s);
                continue;
            },
            .partial_ext => |e| {
                pending = .{ .kind = .ext, .code = e.code };
                try parts.appendSlice(a, e.data);
                continue;
            },
            .string, .binary, .ext => {
                // Without a part that came before, this is an ordinary payload.
                const p = pending orelse {
                    try tokens.append(a, token);
                    continue;
                };
                const last: []const u8 = switch (token) {
                    .string => |s| s,
                    .binary => |s| s,
                    .ext => |e| e.data,
                    else => unreachable,
                };
                try parts.appendSlice(a, last);
                const joined = try a.dupe(u8, parts.items);
                const whole: Token = switch (p.kind) {
                    .string => .{ .string = joined },
                    .binary => .{ .binary = joined },
                    .ext => .{ .ext = .{ .code = p.code, .data = joined } },
                };
                pending = null;
                parts.clearRetainingCapacity();
                try tokens.append(a, whole);
                continue;
            },
            else => {},
        }
        try tokens.append(a, token);
        if (token == .end_of_document) break;
    }
    return tokens.items;
}

/// Feeds the rest of a document once, as a second piece.
const SecondPiece = struct {
    scanner: *Scanner,
    rest: []const u8,
    fed: bool = false,

    fn refill(self: *SecondPiece) !void {
        if (self.fed) return error.TestUnexpectedResult;
        self.fed = true;
        self.scanner.feedInput(self.rest);
        // The second piece is the end of the document.
        self.scanner.endInput();
    }
};

/// Feeds a document one byte at a time.
const Bytewise = struct {
    scanner: *Scanner,
    doc: []const u8,
    next: usize = 0,

    fn refill(self: *Bytewise) !void {
        if (self.next >= self.doc.len) {
            // Every byte is in: the document ends here.
            self.scanner.endInput();
            return;
        }
        self.scanner.feedInput(self.doc[self.next..][0..1]);
        self.next += 1;
    }
};

const stream_doc_hex = "93 81A161 93 C3C0 CB4004000000000000 C4 03 616263 D9 05 68656C6C6F D8 31 616263" ++
    " 93 A0 C400 D807";
const stream_expected = [_]Token{
    .{ .array_begin = 3 },
    .{ .map_begin = 1 },
    .{ .string = "a" },
    .{ .array_begin = 3 },
    .{ .boolean = true },
    .nil,
    .{ .float = 2.5 },
    .array_end,
    .map_end,
    .{ .binary = "abc" },
    .{ .string = "hello" },
    .array_end,
    .{ .ext = .{ .code = 1, .data = "abc" } },
    // A second value in the stream: empty payloads, which take no byte
    // after their header.
    .{ .array_begin = 3 },
    .{ .string = "" },
    .{ .binary = "" },
    .{ .ext = .{ .code = 7, .data = "" } },
    .array_end,
    .end_of_document,
};

test "scanner: streaming, the input split at every byte" {
    const doc = try decode(allocator, stream_doc_hex);
    defer allocator.free(doc);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for (0..doc.len + 1) |split| {
        _ = arena.reset(.retain_capacity);
        var scanner = Scanner.initStreaming(allocator);
        defer scanner.deinit();
        scanner.feedInput(doc[0..split]);
        var second = SecondPiece{ .scanner = &scanner, .rest = doc[split..] };
        const tokens = try collect(a, &scanner, &second);
        try expectEqual(stream_expected.len, tokens.len);
        for (stream_expected, tokens) |want, got| try expectToken(want, got);
    }
}

test "scanner: streaming, one byte at a time" {
    const doc = try decode(allocator, stream_doc_hex);
    defer allocator.free(doc);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var scanner = Scanner.initStreaming(allocator);
    defer scanner.deinit();
    var bytewise = Bytewise{ .scanner = &scanner, .doc = doc };
    const tokens = try collect(arena.allocator(), &scanner, &bytewise);
    try expectEqual(stream_expected.len, tokens.len);
    for (stream_expected, tokens) |want, got| try expectToken(want, got);
}

test "scanner: streaming input that ends early" {
    const doc = try decode(allocator, "9201A162");
    defer allocator.free(doc);
    var scanner = Scanner.initStreaming(allocator);
    defer scanner.deinit();
    scanner.feedInput(doc[0..3]);
    // More input may still come.
    try expectEqual(TokenType.array_begin, Scanner.tokenType(try scanner.next()));
    try expectEqual(@as(i64, 1), (try scanner.next()).int);
    try expectError(error.BufferUnderrun, scanner.next());
    // Once no more will come, the truncation is final.
    scanner.endInput();
    try expectError(error.UnexpectedEndOfInput, scanner.next());
}

test "scanner: streaming, an empty payload ends a piece" {
    // An empty payload is complete with its header. It must not wait for a
    // byte that belongs to the next value, or be dropped when none is there.
    var scanner = Scanner.initStreaming(allocator);
    defer scanner.deinit();
    scanner.feedInput("\x92\xa0");
    try expectToken(.{ .array_begin = 2 }, try scanner.next());
    try expectToken(.{ .string = "" }, try scanner.next());
    try expectError(error.BufferUnderrun, scanner.next());
    scanner.feedInput("\x01");
    try expectToken(.{ .int = 1 }, try scanner.next());
    scanner.endInput();
    try expectToken(.array_end, try scanner.next());
    try expectToken(.end_of_document, try scanner.next());

    // An empty ext at the very end of the document.
    var ext_at_end = Scanner.initStreaming(allocator);
    defer ext_at_end.deinit();
    ext_at_end.feedInput("\xd8\x00");
    try expectToken(.{ .ext = .{ .code = 0, .data = "" } }, try ext_at_end.next());
    try expectError(error.BufferUnderrun, ext_at_end.next());
    ext_at_end.endInput();
    try expectToken(.end_of_document, try ext_at_end.next());
}

test "scanner: skipping continues after more input arrives" {
    // An array 32 of one element, whose str 8 header is cut in two.
    var scanner = Scanner.initStreaming(allocator);
    defer scanner.deinit();
    scanner.feedInput("\xdc\x00\x01\xa1");
    try expectError(error.BufferUnderrun, scanner.skipValue());
    scanner.feedInput("x*");
    try scanner.skipValue();
    // The whole array is gone. What is left is the int after it.
    try expectToken(.{ .int = 42 }, try scanner.next());
    scanner.endInput();
    try expectToken(.end_of_document, try scanner.next());

    // The same, nested, and cut inside the header of the first value.
    var nested = Scanner.initStreaming(allocator);
    defer nested.deinit();
    nested.feedInput("\x91\x91\xdc");
    try expectToken(.{ .array_begin = 1 }, try nested.next());
    try expectError(error.BufferUnderrun, nested.skipValue());
    nested.feedInput("\x00\x02\x01\x02");
    try nested.skipValue();
    nested.endInput();
    try expectToken(.array_end, try nested.next());
    try expectToken(.end_of_document, try nested.next());

    // Reading a token abandons a skip that waits for input. A later skip
    // then starts from where that token left the scanner.
    var abandoned = Scanner.initStreaming(allocator);
    defer abandoned.deinit();
    abandoned.feedInput("\x91\xa1");
    try expectError(error.BufferUnderrun, abandoned.skipValue());
    abandoned.feedInput("a");
    try expectToken(.{ .string = "a" }, try abandoned.next());
    try expectToken(.array_end, try abandoned.next());
    abandoned.feedInput("\x2a");
    try abandoned.skipValue();
    abandoned.endInput();
    try expectToken(.end_of_document, try abandoned.next());
}

test "scanner: new options apply from the next value on" {
    // Bin 64, whose header is cut after three bytes.
    var scanner = Scanner.initStreaming(allocator);
    defer scanner.deinit();
    scanner.feedInput("\xd6\x00\x00");
    try expectError(error.BufferUnderrun, scanner.next());
    // In compatible mode `0xd6` is fixext 4, a header of two bytes. The
    // header in progress is still read as bin 64.
    scanner.setOptions(.{ .compatible_mode = true });
    scanner.feedInput("\x00\x00\x00\x00\x00\x03abc");
    try expectToken(.{ .binary = "abc" }, try scanner.next());
    // From the next value on, `0xd6` is fixext 4.
    scanner.feedInput("\xd6\xffz\x00\x00\x00");
    try expectToken(.{ .ext = .{ .code = -1, .data = "z\x00\x00\x00" } }, try scanner.next());
}

/// A `std.Io.Reader` over a document that hands over no more than its buffer
/// of `buffer_size` bytes holds at a time, so that values are cut at refill
/// boundaries.
pub fn SlowSource(comptime buffer_size: usize) type {
    return struct {
        doc: []const u8,
        next: usize = 0,
        buffer: [buffer_size]u8 = undefined,
        reader: std.Io.Reader = undefined,

        const Self = @This();

        pub fn init(self: *Self, doc: []const u8) *std.Io.Reader {
            self.* = .{ .doc = doc };
            self.reader = .{ .vtable = &.{ .stream = stream }, .buffer = &self.buffer, .seek = 0, .end = 0 };
            return &self.reader;
        }

        fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *Self = @fieldParentPtr("reader", r);
            var temp: [buffer_size]u8 = undefined;
            const n: usize = @min(@min(temp.len, limit.minInt(std.math.maxInt(usize))), @min(w.unusedCapacityLen(), self.doc.len - self.next));
            if (n == 0) return error.EndOfStream;
            // The bytes go through `temp`: writing straight into the writer's
            // buffer and then back into it would alias.
            @memcpy(temp[0..n], self.doc[self.next..][0..n]);
            self.next += n;
            w.writeAll(temp[0..n]) catch return error.WriteFailed;
            return n;
        }
    };
}

/// A reader that hands over three bytes at a time.
const ThreeBytes = SlowSource(3);

test "scanner: reader" {
    const doc = try decode(allocator, stream_doc_hex);
    defer allocator.free(doc);

    // The whole document in one buffer.
    {
        var io_reader = std.Io.Reader.fixed(doc);
        var reader = Scanner.Reader.init(allocator, &io_reader);
        defer reader.deinit();
        try expectTokensFrom(&reader, &stream_expected);
    }

    // A reader that hands over three bytes at a time.
    {
        var slow: ThreeBytes = undefined;
        var reader = Scanner.Reader.init(allocator, slow.init(doc));
        defer reader.deinit();
        // Payloads that span refills are assembled by nextAlloc.
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        for (stream_expected) |want| try expectToken(want, try reader.nextAlloc(arena.allocator(), .alloc_if_needed));
        try expectEqual(TokenType.end_of_document, Scanner.tokenType(try reader.next()));
    }

    // nextAlloc assembles a payload that spans refills.
    {
        const str_doc = try decode(allocator, "D90568656C6C6F");
        defer allocator.free(str_doc);
        var slow: ThreeBytes = undefined;
        var reader = Scanner.Reader.init(allocator, slow.init(str_doc));
        defer reader.deinit();
        try expectEqual(TokenType.string, try reader.peekNextTokenType());
        const token = try reader.nextAlloc(allocator, .alloc_if_needed);
        defer allocator.free(token.allocated_string);
        try expectEqualStrings("hello", token.allocated_string);
        try expectEqual(TokenType.end_of_document, Scanner.tokenType(try reader.next()));
    }

    // Skipping works across refills too.
    {
        var slow: ThreeBytes = undefined;
        var reader = Scanner.Reader.init(allocator, slow.init(doc));
        defer reader.deinit();
        _ = try reader.next();
        try reader.skipValue();
        try expectToken(.{ .binary = "abc" }, try reader.nextAlloc(allocator, .alloc_if_needed));
    }

    // A document that ends in an empty string.
    {
        var io_reader = std.Io.Reader.fixed("\x01\xa0");
        var reader = Scanner.Reader.init(allocator, &io_reader);
        defer reader.deinit();
        try expectToken(.{ .int = 1 }, try reader.nextAlloc(allocator, .alloc_always));
        try expectToken(.{ .string = "" }, try reader.nextAlloc(allocator, .alloc_always));
        try expectToken(.end_of_document, try reader.next());
    }

    // A payload that spans refills is assembled in either mode; one that
    // does not is copied only when asked for.
    {
        var slow: ThreeBytes = undefined;
        var reader = Scanner.Reader.init(allocator, slow.init("\xd9\x05hello"));
        defer reader.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const joined = try reader.nextAlloc(arena.allocator(), .alloc_if_needed);
        try expectEqualStrings("hello", joined.allocated_string);

        var whole_source: ThreeBytes = undefined;
        var whole = Scanner.Reader.init(allocator, whole_source.init("\xa1z\xa1y"));
        defer whole.deinit();
        try expectToken(.{ .string = "z" }, try whole.nextAlloc(allocator, .alloc_if_needed));
        const copied = try whole.nextAlloc(allocator, .alloc_always);
        defer allocator.free(copied.allocated_string);
        try expectEqualStrings("y", copied.allocated_string);
    }
}
