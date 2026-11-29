//! A document as a tree of values.

const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("../common.zig");
const ext = @import("../ext.zig");
const Ext = ext.Ext;
const ExtMarker = common.ExtMarker;
const Complex = std.math.Complex;
const static = @import("static.zig");
const Scanner = @import("Scanner.zig");
const Token = Scanner.Token;
const TokenType = Scanner.TokenType;
const AllocWhen = Scanner.AllocWhen;

/// A value, in the shape the formats describe.
///
/// Extension values stay raw. Their official meaning is applied by the typed
/// decoder, or by the conversion functions in `ext.zig`.
pub const Value = union(enum) {
    nil,
    bool: bool,
    int: i64,
    /// A uint 64 value above `maxInt(i64)`.
    uint: u64,
    float: f64,
    complex: Complex(f64),
    string: []const u8,
    binary: []const u8,
    array: Array,
    map: Map,
    ext: Ext,

    pub const Array = std.ArrayList(Value);

    /// The entries are kept in the order of the document, and a key can be
    /// any value.
    pub const Map = std.array_hash_map.Custom(Value, Value, HashContext, false);

    pub const HashContext = struct {
        pub fn hash(_: HashContext, key: Value) u32 {
            return @truncate(key.hash());
        }

        pub fn eql(_: HashContext, a: Value, b: Value, _: usize) bool {
            return a.eql(b);
        }
    };

    pub const Parsed = static.Parsed(Value);

    /// Whether two values are the same. Floats compare by their bits, so
    /// `-0.0` differs from `0.0` and a NaN equals itself.
    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .nil => true,
            .bool => |x| x == b.bool,
            .int => |x| x == b.int,
            .uint => |x| x == b.uint,
            .float => |x| bitsOf(x) == bitsOf(b.float),
            .complex => |x| bitsOf(x.re) == bitsOf(b.complex.re) and bitsOf(x.im) == bitsOf(b.complex.im),
            .string => |x| std.mem.eql(u8, x, b.string),
            .binary => |x| std.mem.eql(u8, x, b.binary),
            .ext => |x| x.code == b.ext.code and std.mem.eql(u8, x.data, b.ext.data),
            .array => |x| {
                if (x.items.len != b.array.items.len) return false;
                for (x.items, b.array.items) |xa, xb| {
                    if (!xa.eql(xb)) return false;
                }
                return true;
            },
            .map => |x| {
                if (x.count() != b.map.count()) return false;
                var iterator = x.iterator();
                while (iterator.next()) |entry| {
                    const other = b.map.getEntry(entry.key_ptr.*) orelse return false;
                    if (!entry.value_ptr.*.eql(other.value_ptr.*)) return false;
                }
                return true;
            },
        };
    }

    fn bitsOf(f: f64) u64 {
        return @bitCast(f);
    }

    /// A hash that agrees with `eql`.
    pub fn hash(self: Value) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(&.{@backingInt(std.meta.activeTag(self))});
        switch (self) {
            .nil => {},
            .bool => |b| hasher.update(&.{@intFromBool(b)}),
            .int => |n| hasher.update(std.mem.asBytes(&n)),
            .uint => |n| hasher.update(std.mem.asBytes(&n)),
            .float => |f| hasher.update(std.mem.asBytes(&f)),
            .complex => |c| {
                hasher.update(std.mem.asBytes(&c.re));
                hasher.update(std.mem.asBytes(&c.im));
            },
            .string => |s| hasher.update(s),
            .binary => |s| hasher.update(s),
            .ext => |e| {
                hasher.update(&.{@bitCast(e.code)});
                hasher.update(e.data);
            },
            .array => |a| {
                for (a.items) |item| {
                    const item_hash = item.hash();
                    hasher.update(std.mem.asBytes(&item_hash));
                }
            },
            .map => |m| {
                // The entries are combined in a way that does not depend on
                // their order.
                var sum: u64 = 0;
                var iterator = m.iterator();
                while (iterator.next()) |entry| {
                    const key_hash = entry.key_ptr.*.hash();
                    const value_hash = entry.value_ptr.*.hash();
                    sum +%= std.hash.Wyhash.hash(0, std.mem.asBytes(&key_hash)) ^
                        std.hash.Wyhash.hash(key_hash, std.mem.asBytes(&value_hash));
                }
                hasher.update(std.mem.asBytes(&sum));
            },
        }
        return hasher.final();
    }

    // Accessors

    pub fn getString(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn getBinary(self: Value) ?[]const u8 {
        return switch (self) {
            .binary => |s| s,
            else => null,
        };
    }

    /// The value as an int, when it fits `i64`. An apint that fits counts.
    pub fn getInt(self: Value) ?i64 {
        return switch (self) {
            .int => |n| n,
            .uint => |n| std.math.cast(i64, n),
            .ext => |e| switch (e.code) {
                @backingInt(ExtMarker.ap_pos_int) => ext.apintToInt(i64, false, e.data),
                @backingInt(ExtMarker.ap_neg_int) => ext.apintToInt(i64, true, e.data),
                else => null,
            },
            else => null,
        };
    }

    pub fn getFloat(self: Value) ?f64 {
        return switch (self) {
            .float => |f| f,
            else => null,
        };
    }

    pub fn getBool(self: Value) ?bool {
        return switch (self) {
            .bool => |b| b,
            else => null,
        };
    }

    /// The value of a key of a map. The key can be any value, for example
    /// `value.get(.{ .string = "name" })`.
    pub fn get(self: Value, key: Value) ?Value {
        return switch (self) {
            .map => |m| m.get(key),
            else => null,
        };
    }

    pub fn getItem(self: Value, index: usize) ?Value {
        return switch (self) {
            .array => |a| if (index < a.items.len) a.items[index] else null,
            else => null,
        };
    }

    // Encoding

    /// Writes the tree. A `Value` can be passed to `pack.pack`.
    pub fn msgPack(self: Value, stream: anytype) !void {
        switch (self) {
            .nil => try stream.write(null),
            .bool => |b| try stream.write(b),
            .int => |n| try stream.write(n),
            .uint => |n| try stream.write(n),
            .float => |f| try stream.write(f),
            .complex => |c| try stream.write(c),
            .string => |s| try stream.writeString(s),
            .binary => |s| try stream.writeBinary(s),
            .ext => |e| try stream.writeExt(e.code, e.data),
            .array => |a| {
                try stream.beginArray(a.items.len);
                for (a.items) |item| try item.msgPack(stream);
                try stream.endArray();
            },
            .map => |m| {
                try stream.beginMap(m.count());
                var iterator = m.iterator();
                while (iterator.next()) |entry| {
                    try entry.key_ptr.*.msgPack(stream);
                    try entry.value_ptr.*.msgPack(stream);
                }
                try stream.endMap();
            },
        }
    }

    // Decoding

    /// Builds the tree of the next value that `source` delivers, without
    /// checking what follows it. Allocations come from `allocator`.
    pub fn parse(allocator: Allocator, source: anytype, options: static.ParseOptions) static.ParseError(static.SourceOf(@TypeOf(source)))!Value {
        // The tree is built without recursion, so that nesting is only limited
        // by the scanner's depth limit.
        var frames: std.ArrayList(Frame) = .empty;
        defer frames.deinit(allocator);

        while (true) {
            const token = try source.nextAlloc(allocator, static.allocWhen(source, options));
            switch (token) {
                .array_begin => |len| {
                    // Room is made for what the input can hold, and no more.
                    // A length that lies does not make the parser allocate
                    // for values that never come.
                    var items: Array = .empty;
                    try items.ensureTotalCapacityPrecise(allocator, static.reserveCount(source, len, @sizeOf(Value)));
                    try frames.append(allocator, .{ .array = items });
                },
                .map_begin => |len| {
                    var entries: Value.Map = .empty;
                    try entries.ensureTotalCapacityContext(allocator, static.reserveCount(source, len, 2 * @sizeOf(Value)), .{});
                    try frames.append(allocator, .{ .map = .{ .entries = entries } });
                },
                .array_end, .map_end => {
                    const frame = frames.pop() orelse return error.UnexpectedEndOfInput;
                    const closed: Value = switch (frame) {
                        .array => |items| .{ .array = items },
                        .map => |m| .{ .map = m.entries },
                    };
                    if (try attach(allocator, &frames, closed, options)) |root| return root;
                },
                .nil,
                .boolean,
                .int,
                .uint,
                .float,
                .complex,
                .string,
                .allocated_string,
                .binary,
                .allocated_binary,
                .ext,
                .allocated_ext,
                => {
                    if (try attach(allocator, &frames, fromToken(token), options)) |root| return root;
                },
                .end_of_document => return error.UnexpectedEndOfInput,
                // nextAlloc assembles payloads that arrive in parts.
                .partial_string, .partial_binary, .partial_ext => unreachable,
            }
        }
    }

    fn fromToken(token: Token) Value {
        return switch (token) {
            .nil => .nil,
            .boolean => |b| .{ .bool = b },
            .int => |n| .{ .int = n },
            .uint => |n| if (std.math.cast(i64, n)) |narrow| .{ .int = narrow } else .{ .uint = n },
            .float => |f| .{ .float = f },
            .complex => |c| .{ .complex = c },
            .string, .allocated_string => |s| .{ .string = s },
            .binary, .allocated_binary => |s| .{ .binary = s },
            .ext, .allocated_ext => |e| .{ .ext = e },
            else => unreachable,
        };
    }

    /// Adds `v` to the innermost container. Returns `v` when it is the root of
    /// the tree, because no container is open.
    fn attach(allocator: Allocator, frames: *std.ArrayList(Frame), v: Value, options: static.ParseOptions) (Allocator.Error || error{DuplicateField})!?Value {
        if (frames.items.len == 0) return v;
        switch (frames.items[frames.items.len - 1]) {
            .array => |*items| try items.append(allocator, v),
            .map => |*m| {
                const key = m.key orelse {
                    m.key = v;
                    return null;
                };
                switch (options.duplicate_field_behavior) {
                    .use_last => try m.entries.put(allocator, key, v),
                    .use_first => {
                        const slot = try m.entries.getOrPut(allocator, key);
                        if (!slot.found_existing) slot.value_ptr.* = v;
                    },
                    .@"error" => {
                        const slot = try m.entries.getOrPut(allocator, key);
                        if (slot.found_existing) return error.DuplicateField;
                        slot.value_ptr.* = v;
                    },
                }
                m.key = null;
            },
        }
        return null;
    }

    /// Decodes a complete document. Strings reference `s` unless the options
    /// ask for copies.
    pub fn parseFromSlice(allocator: Allocator, s: []const u8, options: static.ParseOptions) static.ParseError(Scanner)!Parsed {
        var scanner = Scanner.initCompleteInput(allocator, s);
        defer scanner.deinit();
        return parseFromTokenSource(allocator, &scanner, options);
    }

    /// Decodes a complete document from a scanner.
    pub fn parseFromTokenSource(allocator: Allocator, source: anytype, options: static.ParseOptions) static.ParseError(static.SourceOf(@TypeOf(source)))!Parsed {
        return static.parseFromTokenSource(Value, allocator, source, options);
    }
};

/// A container that the tree builder is still filling in.
const Frame = union(enum) {
    array: Value.Array,
    map: struct {
        entries: Value.Map,
        key: ?Value = null,
    },
};

/// Serves the tokens of a `Value`, so that the typed decoder can read a tree
/// the way it reads a scanner. Payloads reference the tree.
pub const ValueSource = struct {
    const Self = @This();

    pub const Error = error{ UnexpectedEndOfInput, OutOfMemory };
    pub const NextError = Error;
    pub const AllocError = Error;
    pub const PeekError = Error;
    pub const SkipError = Error;

    const Level = struct {
        /// The items of an array, or the keys of a map.
        keys: []const Value,
        /// The values of a map. Empty for an array.
        values: []const Value = &.{},
        is_map: bool = false,
        /// Values delivered so far: keys and values alternate for a map.
        index: usize = 0,

        fn count(level: *const Level) usize {
            return if (level.is_map) level.keys.len * 2 else level.keys.len;
        }

        fn item(level: *const Level, index: usize) Value {
            if (level.is_map) {
                return if (index % 2 == 0) level.keys[index / 2] else level.values[index / 2];
            }
            return level.keys[index];
        }
    };

    allocator: Allocator,
    /// The value that has not been delivered yet.
    root: ?Value,
    frames: std.ArrayList(Level) = .empty,

    pub fn init(allocator: Allocator, root: Value) Self {
        return .{ .allocator = allocator, .root = root };
    }

    pub fn deinit(self: *Self) void {
        self.frames.deinit(self.allocator);
        self.* = undefined;
    }

    /// A tree has no limits to set.
    pub fn setOptions(self: *Self, options: Scanner.Options) void {
        _ = self;
        _ = options;
    }

    pub fn next(self: *Self) Error!Token {
        if (self.root) |root| {
            self.root = null;
            return self.start(root);
        }
        if (self.frames.items.len > 0) {
            const level = &self.frames.items[self.frames.items.len - 1];
            if (level.index < level.count()) {
                const v = level.item(level.index);
                level.index += 1;
                return self.start(v);
            }
            const is_map = level.is_map;
            self.frames.items.len -= 1;
            return if (is_map) .map_end else .array_end;
        }
        return .end_of_document;
    }

    /// Delivers the next whole value as a tree and moves past it, without
    /// walking into it. Returns null when the next token ends a container or
    /// the document.
    pub fn nextValue(self: *Self) Error!?Value {
        if (self.root) |root| {
            self.root = null;
            return root;
        }
        if (self.frames.items.len > 0) {
            const level = &self.frames.items[self.frames.items.len - 1];
            if (level.index < level.count()) {
                const v = level.item(level.index);
                level.index += 1;
                return v;
            }
        }
        return null;
    }

    pub fn peekNextTokenType(self: *Self) Error!TokenType {
        if (self.root) |root| return tokenTypeOf(root);
        if (self.frames.items.len > 0) {
            const level = &self.frames.items[self.frames.items.len - 1];
            if (level.index < level.count()) return tokenTypeOf(level.item(level.index));
            return if (level.is_map) .map_end else .array_end;
        }
        return .end_of_document;
    }

    /// Every payload of a tree is complete, so nothing is ever allocated.
    pub fn nextAlloc(self: *Self, allocator: Allocator, when: AllocWhen) Error!Token {
        _ = allocator;
        _ = when;
        return self.next();
    }

    pub fn skipValue(self: *Self) Error!void {
        var open: usize = 0;
        while (true) {
            const token = try self.next();
            switch (token) {
                .array_begin, .map_begin => open += 1,
                .array_end, .map_end => {
                    if (open == 0) return error.UnexpectedEndOfInput;
                    open -= 1;
                    if (open == 0) return;
                },
                .end_of_document => return error.UnexpectedEndOfInput,
                else => if (open == 0) return,
            }
        }
    }

    fn start(self: *Self, v: Value) Error!Token {
        switch (v) {
            .array => |a| {
                try self.frames.append(self.allocator, .{ .keys = a.items });
                return .{ .array_begin = @intCast(a.items.len) };
            },
            .map => |m| {
                try self.frames.append(self.allocator, .{ .keys = m.keys(), .values = m.values(), .is_map = true });
                return .{ .map_begin = @intCast(m.count()) };
            },
            else => return tokenOf(v),
        }
    }
};

fn tokenTypeOf(v: Value) TokenType {
    return switch (v) {
        .nil => .nil,
        .bool => .boolean,
        .int => .int,
        .uint => .uint,
        .float => .float,
        .complex => .complex,
        .string => .string,
        .binary => .binary,
        .array => .array_begin,
        .map => .map_begin,
        .ext => TokenType.ext,
    };
}

fn tokenOf(v: Value) Token {
    return switch (v) {
        .nil => .nil,
        .bool => |b| .{ .boolean = b },
        .int => |n| .{ .int = n },
        .uint => |n| .{ .uint = n },
        .float => |f| .{ .float = f },
        .complex => |c| .{ .complex = c },
        .string => |s| .{ .string = s },
        .binary => |s| .{ .binary = s },
        .ext => |e| .{ .ext = e },
        else => unreachable,
    };
}
