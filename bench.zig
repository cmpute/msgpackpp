//! Times the hot paths of the library. Run it with `zig build bench`.
//!
//! Every line is the best of several runs, in nanoseconds per element of the
//! input, so that numbers can be compared from one change to the next.

const std = @import("std");
const msgpackpp = @import("msgpackpp");
const pack = msgpackpp.pack;
const unpack = msgpackpp.unpack;
const Scanner = unpack.Scanner;

const allocator = std.heap.smp_allocator;

/// A `std.Io.Reader` that hands over at most `N` bytes at a time, as a
/// socket or a file with a buffer of that size does.
fn ChunkSource(comptime N: usize) type {
    return struct {
        doc: []const u8,
        next: usize = 0,
        reader: std.Io.Reader = undefined,

        const Self = @This();

        fn init(self: *Self, doc: []const u8, buffer: []u8) *std.Io.Reader {
            self.* = .{ .doc = doc };
            self.reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 };
            return &self.reader;
        }

        fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *Self = @fieldParentPtr("reader", r);
            const n: usize = @min(@min(N, limit.minInt(std.math.maxInt(usize))), @min(w.unusedCapacityLen(), self.doc.len - self.next));
            if (n == 0) return error.EndOfStream;
            w.writeAll(self.doc[self.next..][0..n]) catch return error.WriteFailed;
            self.next += n;
            return n;
        }
    };
}

/// A map with keys of the lengths that real data has.
const Small = struct { alpha: i64, bravo: f64, charlie: []const u8, delta: bool, echo: ?i64 };
const one_map = "\x85\xa5alpha\x01\xa5bravo\xcb\x3f\xf8\x00\x00\x00\x00\x00\x00\xa7charlie\xa5hello\xa5delta\xc3\xa4echo\xc0";

// Documents

fn array32(doc: []u8, count: usize, unit: []const u8) void {
    doc[0] = 0xdd;
    std.mem.writeInt(u32, doc[1..5], @intCast(count), .big);
    var i: usize = 5;
    for (0..count) |_| {
        @memcpy(doc[i..][0..unit.len], unit);
        i += unit.len;
    }
}

fn ints(count: usize) ![]u8 {
    const doc = try allocator.alloc(u8, 5 + count);
    array32(doc, count, "\x05");
    return doc;
}

fn floats(count: usize) ![]u8 {
    const unit = "\xcb\x3f\xf8\x00\x00\x00\x00\x00\x00";
    const doc = try allocator.alloc(u8, 5 + count * unit.len);
    array32(doc, count, unit);
    return doc;
}

fn maps(count: usize) ![]u8 {
    const doc = try allocator.alloc(u8, 5 + count * one_map.len);
    array32(doc, count, one_map);
    return doc;
}

// Workloads. Each does its work once and frees what it made.

fn scan(doc: []const u8) !void {
    var scanner = Scanner.initCompleteInput(allocator, doc);
    defer scanner.deinit();
    while (true) {
        if (try scanner.next() == .end_of_document) return;
    }
}

fn scanChunked(comptime chunk: usize, doc: []const u8, buffer: []u8) !void {
    var source: ChunkSource(chunk) = undefined;
    var reader = Scanner.Reader.init(allocator, source.init(doc, buffer));
    defer reader.deinit();
    while (true) {
        if (try reader.next() == .end_of_document) return;
    }
}

fn typed(comptime T: type, doc: []const u8) !void {
    const parsed = try unpack.parseFromSlice(T, allocator, doc, .{});
    parsed.deinit();
}

fn typedChunked(comptime T: type, comptime chunk: usize, doc: []const u8, buffer: []u8) !void {
    var source: ChunkSource(chunk) = undefined;
    var reader = Scanner.Reader.init(allocator, source.init(doc, buffer));
    defer reader.deinit();
    const parsed = try unpack.parseFromTokenSource(T, allocator, &reader, .{});
    parsed.deinit();
}

fn tree(doc: []const u8) !void {
    const parsed = try unpack.parseFromSlice(unpack.Value, allocator, doc, .{});
    parsed.deinit();
}

fn packSlice(items: []const i64) !void {
    const bytes = try pack.packAlloc(allocator, items, .{});
    allocator.free(bytes);
}

fn packArray(comptime T: type, items: []const T) !void {
    const bytes = try pack.packAlloc(allocator, msgpackpp.ext.TypedArray(T){ .data = items }, .{});
    allocator.free(bytes);
}

// Measuring

/// Calls `f` with `args` `runs` times after two warm-ups, and returns the
/// shortest time in nanoseconds.
fn shortest(io: std.Io, runs: usize, comptime f: anytype, args: anytype) !u64 {
    var best: u64 = std.math.maxInt(u64);
    for (0..runs + 2) |run| {
        const start: i128 = std.Io.Clock.awake.now(io).nanoseconds;
        try @call(.auto, f, args);
        const end: i128 = std.Io.Clock.awake.now(io).nanoseconds;
        if (run >= 2) best = @min(best, @as(u64, @intCast(end - start)));
    }
    return best;
}

fn row(label: []const u8, ns: u64, units: usize) void {
    std.debug.print("{s: <52} {d:>9.2} ns\n", .{ label, @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(units)) });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const buffer = try allocator.alloc(u8, 1 << 16);
    defer allocator.free(buffer);
    const runs: usize = 9;
    const n = 1_000_000;
    const m = 20_000;

    const doc_ints = try ints(n);
    defer allocator.free(doc_ints);
    const doc_floats = try floats(n);
    defer allocator.free(doc_floats);
    const doc_maps = try maps(m);
    defer allocator.free(doc_maps);
    const items = try allocator.alloc(i64, n);
    defer allocator.free(items);
    @memset(items, 5);

    std.debug.print("{s: <52} {s:>9}\n", .{ "ns per element, best of 9", "" });
    row("tokens: 1M fixints", try shortest(io, runs, scan, .{doc_ints}), n);
    row("tokens: 1M fixints, reader of 64 KiB", try shortest(io, runs, scanChunked, .{ 65536, doc_ints, buffer }), n);
    row("tokens: 1M float64", try shortest(io, runs, scan, .{doc_floats}), n);
    row("typed: []i64 from 1M fixints", try shortest(io, runs, typed, .{ []const i64, doc_ints }), n);
    row("typed: []i64, reader of 4 KiB", try shortest(io, runs, typedChunked, .{ []const i64, 4096, doc_ints, buffer }), n);
    row("typed: []f64 from 1M float64", try shortest(io, runs, typed, .{ []const f64, doc_floats }), n);
    row("typed: 20k maps of five fields", try shortest(io, runs, typed, .{ []const Small, doc_maps }), m);
    row("typed: 20k maps, reader of 64 KiB", try shortest(io, runs, typedChunked, .{ []const Small, 65536, doc_maps, buffer }), m);
    row("typed: 20k maps, reader of 113 bytes", try shortest(io, runs, typedChunked, .{ []const Small, 113, doc_maps, buffer }), m);
    row("tree: 1M fixints", try shortest(io, runs, tree, .{doc_ints}), n);
    row("tree: 20k maps", try shortest(io, runs, tree, .{doc_maps}), m);
    row("pack: 1M i64", try shortest(io, runs, packSlice, .{items}), n);
    row("pack: typed array of 1M u8, big-endian", try shortest(io, runs, packArray, .{ u8, doc_ints[5..] }), n);
    row("pack: typed array of 1M i64, big-endian", try shortest(io, runs, packArray, .{ i64, items }), n);
}
