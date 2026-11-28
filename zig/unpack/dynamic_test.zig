//! Tests for the dynamic tree.

const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const unpack = @import("../unpack.zig");
const pack = @import("../pack.zig");
const ext = @import("../ext.zig");
const Value = unpack.Value;
const Complex = std.math.Complex;

const allocator = std.testing.allocator;

/// Decodes a hex string.
fn decode(hex: []const u8) ![]u8 {
    const doc = try allocator.alloc(u8, hex.len / 2);
    errdefer allocator.free(doc);
    _ = try std.fmt.hexToBytes(doc, hex);
    return doc;
}

/// Decodes a document, checks that it equals `expected`, and checks that
/// encoding it again gives the same bytes.
fn expectTree(doc_hex: []const u8, expected: Value) !void {
    const doc = try decode(doc_hex);
    defer allocator.free(doc);
    const parsed = try Value.parseFromSlice(allocator, doc, .{});
    defer parsed.deinit();
    if (!parsed.value.eql(expected)) {
        std.debug.print("\nexpected {any}\nfound    {any}\n", .{ expected, parsed.value });
        return error.TestUnexpectedResult;
    }
    const again = try pack.packAlloc(allocator, parsed.value, .{});
    defer allocator.free(again);
    try expectEqualStrings(doc, again);
}

test "value: scalars" {
    try expectTree("C0", .nil);
    try expectTree("C2", .{ .bool = false });
    try expectTree("C3", .{ .bool = true });
    try expectTree("2A", .{ .int = 42 });
    try expectTree("E0", .{ .int = -32 });
    try expectTree("D080", .{ .int = -128 });
    try expectTree("D38000000000000000", .{ .int = std.math.minInt(i64) });
    try expectTree("CF7FFFFFFFFFFFFFFF", .{ .int = std.math.maxInt(i64) });
    // A uint 64 value above maxInt(i64) keeps its own type.
    try expectTree("CF8000000000000000", .{ .uint = 0x8000000000000000 });
    try expectTree("CFFFFFFFFFFFFFFFFF", .{ .uint = std.math.maxInt(u64) });
    try expectTree("CB3FF8000000000000", .{ .float = 1.5 });
    try expectTree("D53FF00000000000004000000000000000", .{ .complex = Complex(f64){ .re = 1, .im = 2 } });
    try expectTree("A568656C6C6F", .{ .string = "hello" });
    try expectTree("C403616263", .{ .binary = "abc" });
    try expectTree("D831616263", .{ .ext = .{ .code = 1, .data = "abc" } });
}

test "value: arrays and maps" {
    var builder = Tree.init();
    defer builder.deinit();
    try expectTree("90", .{ .array = .empty });
    try expectTree("93010203", .{ .array = list(&.{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } }) });
    try expectTree("8101A161", .{ .map = try builder.mapOf(&.{.{ .{ .int = 1 }, .{ .string = "a" } }}) });
    try expectTree("918101A161", .{ .array = list(&.{.{ .map = try builder.mapOf(&.{.{ .{ .int = 1 }, .{ .string = "a" } }}) }}) });
    try expectTree("929201A16202", .{ .array = list(&.{ .{ .array = list(&.{ .{ .int = 1 }, .{ .string = "b" } }) }, .{ .int = 2 } }) });
    try expectTree("80", .{ .map = .empty });
    // Keys can be any value.
    try expectTree("819101C0", .{ .map = try builder.mapOf(&.{.{ .{ .array = list(&.{.{ .int = 1 }}) }, .nil }}) });

    // A tree survives encoding and decoding whatever the key type.
    var tree = Value{ .map = .empty };
    defer tree.map.deinit(allocator);
    try tree.map.put(allocator, .{ .string = "list" }, .{ .array = list(&.{ .{ .int = -1 }, .{ .float = 2.5 }, .nil }) });
    try tree.map.put(allocator, .{ .int = 7 }, .{ .bool = true });
    try tree.map.put(allocator, .{ .array = list(&.{ .{ .int = 1 }, .{ .int = 2 } }) }, .{ .binary = "\x00\xff" });
    const bytes = try pack.packAlloc(allocator, tree, .{});
    defer allocator.free(bytes);
    const parsed = try Value.parseFromSlice(allocator, bytes, .{});
    defer parsed.deinit();
    try expect(parsed.value.eql(tree));
    try expect(parsed.value.get(.{ .string = "list" }) != null);
    try expectEqual(@as(?bool, true), parsed.value.get(.{ .int = 7 }).?.getBool());
    try expectEqualStrings("\x00\xff", parsed.value.get(.{ .array = list(&.{ .{ .int = 1 }, .{ .int = 2 } }) }).?.getBinary().?);
    try expect(parsed.value.get(.{ .int = 8 }) == null);
    try expectEqual(@as(i64, -1), parsed.value.get(.{ .string = "list" }).?.getItem(0).?.getInt().?);
    try expect(parsed.value.get(.{ .string = "list" }).?.getItem(3) == null);
}

/// An array value over storage that lives as long as the test.
fn list(items: []const Value) Value.Array {
    return .{ .items = @constCast(items), .capacity = items.len, .pointer_stability = .{} };
}

/// Builds expected values in an arena that is freed with the builder.
const Tree = struct {
    arena: std.heap.ArenaAllocator,

    fn init() Tree {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    fn deinit(self: *Tree) void {
        self.arena.deinit();
    }

    fn mapOf(self: *Tree, entries: []const [2]Value) !Value.Map {
        var built: Value.Map = .empty;
        for (entries) |entry| try built.put(self.arena.allocator(), entry[0], entry[1]);
        return built;
    }
};

test "value: duplicate keys" {
    const doc = try decode("82A16101A16102");
    defer allocator.free(doc);

    try expectError(error.DuplicateField, Value.parseFromSlice(allocator, doc, .{}));
    for ([_]unpack.DuplicateFieldBehavior{ .use_first, .use_last }) |behavior| {
        const parsed = try Value.parseFromSlice(allocator, doc, .{ .duplicate_field_behavior = behavior });
        defer parsed.deinit();
        try expectEqual(@as(usize, 1), parsed.value.map.count());
        const wanted: i64 = if (behavior == .use_first) 1 else 2;
        try expectEqual(wanted, parsed.value.get(.{ .string = "a" }).?.getInt().?);
    }
}

test "value: errors" {
    // Something follows the document.
    try expectError(error.UnexpectedToken, Value.parseFromSlice(allocator, "\x01\x02", .{}));
    try expectError(error.UnexpectedEndOfInput, Value.parseFromSlice(allocator, "", .{}));
    // Truncated input.
    try expectError(error.UnexpectedEndOfInput, Value.parseFromSlice(allocator, "\x92\x01", .{}));
    try expectError(error.SyntaxError, Value.parseFromSlice(allocator, "\xc1", .{}));
}

test "value: a length that lies does not allocate for it" {
    // array 32 with 2^32 - 1 elements, of which two are there.
    const doc = try decode("DDFFFFFFFF920102");
    defer allocator.free(doc);
    try expectError(error.UnexpectedEndOfInput, Value.parseFromSlice(allocator, doc, .{}));
    // str 32 with 2^32 - 1 bytes.
    const text = try decode("DBFFFFFFFF6162");
    defer allocator.free(text);
    try expectError(error.UnexpectedEndOfInput, Value.parseFromSlice(allocator, text, .{}));
}

test "value: nesting limit" {
    var deep: [258]u8 = @splat(0x91);
    deep[256] = 0x00;
    // 256 nested arrays, each holding the next, and an int at the bottom.
    const doc = deep[0..257];
    const parsed = try Value.parseFromSlice(allocator, doc, .{});
    defer parsed.deinit();
    var level: Value = parsed.value;
    var depth: usize = 0;
    while (level == .array) : (depth += 1) level = level.array.items[0];
    try expectEqual(@as(usize, 256), depth);

    // One more level is over the limit.
    deep[256] = 0x91;
    deep[257] = 0x00;
    try expectError(error.ExceededDepthLimit, Value.parseFromSlice(allocator, &deep, .{}));
    const parsed_deeper = try Value.parseFromSlice(allocator, &deep, .{ .scanner = .{ .max_depth = 1000 } });
    defer parsed_deeper.deinit();
}

test "value: the depth limit holds while decoding from a reader" {
    var deep: [258]u8 = @splat(0x91);
    deep[257] = 0x00;
    var io_reader = std.Io.Reader.fixed(&deep);
    var reader = unpack.Scanner.Reader.init(allocator, &io_reader);
    defer reader.deinit();
    try expectError(error.ExceededDepthLimit, Value.parseFromTokenSource(allocator, &reader, .{}));
}

test "value: a reader copies strings because its buffer is reused" {
    const doc = try decode("81A161A568656C6C6F");
    defer allocator.free(doc);
    var io_reader = std.Io.Reader.fixed(doc);
    var reader = unpack.Scanner.Reader.init(allocator, &io_reader);
    defer reader.deinit();
    const parsed = try Value.parseFromTokenSource(allocator, &reader, .{});
    defer parsed.deinit();
    const text = parsed.value.get(.{ .string = "a" }).?.getString().?;
    try expectEqualStrings("hello", text);
    // The copy does not point into the reader's buffer.
    try expect(@intFromPtr(text.ptr) < @intFromPtr(doc.ptr) or @intFromPtr(text.ptr) >= @intFromPtr(doc.ptr) + doc.len);
}

test "value: slices reference the input unless copied" {
    const doc = try decode("A568656C6C6F");
    defer allocator.free(doc);
    {
        const parsed = try Value.parseFromSlice(allocator, doc, .{});
        defer parsed.deinit();
        try expectEqual(doc[1..].ptr, parsed.value.getString().?.ptr);
    }
    {
        const parsed = try Value.parseFromSlice(allocator, doc, .{ .allocate = .alloc_always });
        defer parsed.deinit();
        try expect(parsed.value.getString().?.ptr != doc.ptr);
    }
}

test "value: hashing agrees with equality" {
    const a = list(&.{ .{ .int = 1 }, .{ .string = "x" } });
    const b = list(&.{ .{ .int = 1 }, .{ .string = "x" } });
    const c = list(&.{ .{ .string = "x" }, .{ .int = 1 } });
    try expect((Value{ .array = a }).hash() == (Value{ .array = b }).hash());
    try expect((Value{ .array = a }).hash() != (Value{ .array = c }).hash());
    try expect((Value{ .string = "ab" }).hash() != (Value{ .binary = "ab" }).hash());
    try expect((Value{ .float = -0.0 }).hash() != (Value{ .float = 0.0 }).hash());
    try expect(!Value.eql(.{ .float = -0.0 }, .{ .float = 0.0 }));
    try expect((Value{ .float = std.math.nan(f64) }).eql(.{ .float = std.math.nan(f64) }));

    // The hash of a map does not depend on the order of its entries.
    var first: Value.Map = .empty;
    defer first.deinit(allocator);
    try first.put(allocator, .{ .int = 1 }, .{ .int = 10 });
    try first.put(allocator, .{ .int = 2 }, .{ .int = 20 });
    var second: Value.Map = .empty;
    defer second.deinit(allocator);
    try second.put(allocator, .{ .int = 2 }, .{ .int = 20 });
    try second.put(allocator, .{ .int = 1 }, .{ .int = 10 });
    try expect((Value{ .map = first }).hash() == (Value{ .map = second }).hash());
    try expect((Value{ .map = first }).eql(.{ .map = second }));
}

test "value: a tree serves as a token source" {
    var tree: Value.Map = .empty;
    defer tree.deinit(allocator);
    try tree.put(allocator, .{ .string = "a" }, .{ .array = list(&.{ .{ .int = 1 }, .nil }) });
    var source = unpack.ValueSource.init(allocator, .{ .map = tree });
    defer source.deinit();
    const expected = [_]unpack.Token{
        .{ .map_begin = 1 }, .{ .string = "a" }, .{ .array_begin = 2 }, .{ .int = 1 }, .nil, .array_end, .map_end, .end_of_document,
    };
    for (expected) |want| {
        const got = try source.next();
        try expect(std.meta.activeTag(want) == std.meta.activeTag(got));
    }

    var empty_map = unpack.ValueSource.init(allocator, .{ .map = .empty });
    defer empty_map.deinit();
    try expectEqual(unpack.TokenType.map_begin, try empty_map.peekNextTokenType());
    try expectEqual(unpack.TokenType.map_begin, std.meta.activeTag(try empty_map.next()));
    try expectEqual(unpack.TokenType.map_end, std.meta.activeTag(try empty_map.next()));
    try expectEqual(unpack.TokenType.end_of_document, std.meta.activeTag(try empty_map.next()));
}
