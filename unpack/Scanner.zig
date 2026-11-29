//! The token-level deserializer.
//!
//! A `Scanner` turns MessagePack++ bytes into tokens, one call at a time.
//! Tokens that carry bytes reference the input, so nothing is copied unless
//! `nextAlloc` is asked to.
//!
//! There are two ways to feed a scanner:
//!
//! - Complete input: `initCompleteInput` gets the whole document. Truncated
//!   input fails with `error.UnexpectedEndOfInput`.
//! - Streaming: `initStreaming` starts empty and `feedInput` adds pieces. A
//!   call that needs more bytes fails with `error.BufferUnderrun`; feed more
//!   and call it again. A value that spans two pieces arrives as
//!   `partial_*` tokens followed by a token with its last part.
//!
//! `Scanner.Reader` does the feeding on top of a `std.Io.Reader`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const big_endian = std.builtin.Endian.big;

const common = @import("../common.zig");
const Marker = common.Marker;
const ExtMarker = common.ExtMarker;
const ext = @import("../ext.zig");
const Ext = ext.Ext;
const Complex = std.math.Complex;

/// One value, or the start or end of a container.
pub const Token = union(enum) {
    nil,
    boolean: bool,
    /// An int format. A uint 64 value above `maxInt(i64)` is `uint`.
    int: i64,
    uint: u64,
    /// A float 32 value is widened exactly.
    float: f64,
    /// A complex 64 value is widened exactly.
    complex: Complex(f64),
    /// A str format. The bytes are not validated as UTF-8.
    string: []const u8,
    /// A str payload assembled from several pieces of input.
    allocated_string: []const u8,
    /// The first part of a str payload that continues in later input.
    partial_string: []const u8,
    binary: []const u8,
    allocated_binary: []const u8,
    partial_binary: []const u8,
    ext: Ext,
    allocated_ext: Ext,
    partial_ext: Ext,
    /// The number of elements of the array that starts here.
    array_begin: u32,
    array_end,
    /// The number of key-value pairs of the map that starts here.
    map_begin: u32,
    map_end,
    /// The input holds no further value.
    end_of_document,
};

/// The kind of a value. `peekNextTokenType` returns one of these.
pub const TokenType = enum {
    nil,
    boolean,
    int,
    uint,
    float,
    complex,
    string,
    binary,
    ext,
    array_begin,
    array_end,
    map_begin,
    map_end,
    /// The input holds no further value.
    end_of_document,
};

/// The kind of a token. A payload that is a copy or a piece of input has the
/// kind of its value.
pub fn tokenType(token: Token) TokenType {
    return switch (token) {
        .nil => .nil,
        .boolean => .boolean,
        .int => .int,
        .uint => .uint,
        .float => .float,
        .complex => .complex,
        .string, .allocated_string, .partial_string => .string,
        .binary, .allocated_binary, .partial_binary => .binary,
        .ext, .allocated_ext, .partial_ext => .ext,
        .array_begin => .array_begin,
        .array_end => .array_end,
        .map_begin => .map_begin,
        .map_end => .map_end,
        .end_of_document => .end_of_document,
    };
}

pub const AllocWhen = enum {
    /// Reference the input when the payload does not span pieces of input.
    alloc_if_needed,
    /// Always return a copy, owned by the allocator.
    alloc_always,
};

const Self = @This();

pub const Error = error{
    /// A byte cannot start a value, or a value is out of range: `0xc1`, a
    /// byte from `0xd4` to `0xd8` in compatible mode, a timestamp with
    /// too many nanoseconds.
    SyntaxError,
    /// The input ends inside a value.
    UnexpectedEndOfInput,
    /// A declared length exceeds the limit in the options.
    ValueTooLong,
    /// Containers are nested deeper than the options allow.
    ExceededDepthLimit,
};

pub const NextError = Error || Allocator.Error || error{BufferUnderrun};
pub const AllocError = NextError;
pub const PeekError = Error || error{BufferUnderrun};
pub const SkipError = NextError;

/// Nesting depth a scanner allows by default, the same as `pack`.
pub const default_max_depth: usize = 256;

pub const Options = struct {
    /// How deeply containers may nest. Typed decoding uses a native stack
    /// frame per level, so a value far above a few thousand overflows the
    /// stack of the thread that decodes.
    max_depth: usize = default_max_depth,
    /// The longest str, bin, ext, array, and map that is accepted. The
    /// defaults accept every length.
    max_string_len: usize = std.math.maxInt(usize),
    max_binary_len: usize = std.math.maxInt(usize),
    max_ext_len: usize = std.math.maxInt(usize),
    max_array_len: usize = std.math.maxInt(usize),
    max_map_len: usize = std.math.maxInt(usize),
    /// Read the bytes `0xd4` to `0xd8` as vanilla MessagePack does:
    /// fixext 1, 2, 4, 8, and 16. The MessagePack++ formats they stand
    /// for are then rejected, except that fixext 4 and fixext 8 are
    /// timestamps.
    compatible_mode: bool = false,
};

/// The value that `error.ValueTooLong` was about, which the scanner
/// records as `too_long`.
pub const TooLong = struct {
    pub const Kind = enum { string, binary, ext, array, map };
    kind: Kind,
    /// The length on the wire, and the limit.
    length: u64,
    limit: u64,
};

/// The longest header: complex 128 with its 16 payload bytes.
const max_header_size: usize = 17;

const ContainerKind = enum { array, map };

/// An open container.
const Level = struct {
    /// Values still to come: elements for an array, keys and values for a
    /// map.
    remaining: u64,
    kind: ContainerKind,
};

const PayloadKind = enum { string, binary, ext };

/// No value is being skipped.
const not_skipping = std.math.maxInt(usize);

allocator: Allocator,
options: Options = .{},
/// Open containers, innermost last.
stack: std.ArrayList(Level) = .empty,
input: []const u8 = "",
cursor: usize = 0,
is_end_of_input: bool = false,
/// The first bytes of a header that arrived without the rest of it.
prefix: [max_header_size]u8 = undefined,
prefix_len: usize = 0,
/// The mode the header in `prefix` started in. The mode decides the size
/// of a header, so it cannot change while the header is incomplete.
prefix_compatible: bool = false,
/// A payload whose bytes are still arriving.
pending_len: u64 = 0,
pending_kind: PayloadKind = .string,
pending_code: i8 = 0,
/// The stack height when the value that is being skipped started.
skip_base: usize = not_skipping,
/// The last value that was too long for its limit.
too_long: ?TooLong = null,

/// A scanner for input that arrives in pieces.
pub fn initStreaming(allocator: Allocator) Self {
    return .{ .allocator = allocator };
}

/// A scanner for a complete document.
pub fn initCompleteInput(allocator: Allocator, complete_input: []const u8) Self {
    return .{
        .allocator = allocator,
        .input = complete_input,
        .is_end_of_input = true,
    };
}

pub fn deinit(self: *Self) void {
    self.stack.deinit(self.allocator);
    self.* = undefined;
}

/// Changes the limits and the mode. They apply from the next value on.
pub fn setOptions(self: *Self, options: Options) void {
    self.options = options;
}

/// Adds the next piece of input. The scanner must have used up the
/// previous piece.
pub fn feedInput(self: *Self, input: []const u8) void {
    assert(self.cursor == self.input.len);
    self.input = input;
    self.cursor = 0;
}

/// Says that no more input will come.
pub fn endInput(self: *Self) void {
    self.is_end_of_input = true;
}

/// The input that is not read yet, when all of it is known. Null while
/// input is still streaming in.
pub fn inputRemaining(self: *const Self) ?usize {
    if (!self.is_end_of_input) return null;
    return self.input.len - self.cursor;
}

pub fn stackHeight(self: *const Self) usize {
    return self.stack.items.len;
}

/// Whether a header or a payload is only partly read, so that the input
/// ends inside a value.
pub fn valueInProgress(self: *const Self) bool {
    return self.pending_len > 0 or self.prefix_len > 0;
}

/// Whether a value that is being skipped still waits for input.
pub fn skipInProgress(self: *const Self) bool {
    return self.skip_base != not_skipping;
}

pub fn ensureTotalStackCapacity(self: *Self, height: usize) Allocator.Error!void {
    try self.stack.ensureTotalCapacity(self.allocator, height);
}

// Reading the next token

/// Returns the next token. At the top level of a document, the end of the
/// input is `end_of_document`.
///
/// Of the errors, only `BufferUnderrun` leaves the scanner usable: feed
/// more input and call again. After any other error the position in the
/// document is undefined, so start a new scanner.
pub inline fn next(self: *Self) NextError!Token {
    // Reading a token abandons a skip that waits for input.
    self.skip_base = not_skipping;
    // A fixint that is in the input, and not the last of its container,
    // needs nothing else: the rest goes the long way.
    if (self.pending_len == 0 and self.prefix_len == 0 and self.cursor < self.input.len) {
        const marker = self.input[self.cursor];
        if (marker < 0x80 or marker >= 0xe0) {
            if (self.stack.items.len == 0) {
                self.cursor += 1;
                return .{ .int = @as(i8, @bitCast(marker)) };
            }
            const level = &self.stack.items[self.stack.items.len - 1];
            if (level.remaining != 0) {
                level.remaining -= 1;
                self.cursor += 1;
                return .{ .int = @as(i8, @bitCast(marker)) };
            }
        }
    }
    return self.nextToken();
}

fn nextToken(self: *Self) NextError!Token {
    if (self.pending_len > 0) return self.nextPayload();

    // A container ends once all its values are delivered.
    if (self.stack.items.len > 0) {
        const level = &self.stack.items[self.stack.items.len - 1];
        if (level.remaining == 0) {
            const kind = level.kind;
            self.stack.items.len -= 1;
            self.valueDone();
            return switch (kind) {
                .array => .array_end,
                .map => .map_end,
            };
        }
        // A fixint has no payload and no limit to check: it takes a
        // shortcut past the header parsing.
        if (self.fixint()) |token| {
            level.remaining -= 1;
            return token;
        }
    } else if (self.fixint()) |token| {
        return token;
    }

    const start = try self.readNextHeader();
    const bytes = start.bytes;
    if (bytes.len == 0) return .end_of_document;

    const header = try readHeader(bytes, start.compatible);

    // The header is consumed. The limits apply from here on, so after one
    // of these errors the scanner must not be used any further.
    switch (header) {
        .array => |len| {
            if (len > self.options.max_array_len) return self.tooLong(.array, len, self.options.max_array_len);
            try self.checkDepth();
        },
        .map => |len| {
            if (len > self.options.max_map_len) return self.tooLong(.map, len, self.options.max_map_len);
            try self.checkDepth();
        },
        .string => |len| if (len > self.options.max_string_len) return self.tooLong(.string, len, self.options.max_string_len),
        .binary => |len| if (len > self.options.max_binary_len) return self.tooLong(.binary, len, self.options.max_binary_len),
        .ext => |e| if (e.len > self.options.max_ext_len) return self.tooLong(.ext, e.len, self.options.max_ext_len),
        else => {},
    }

    switch (header) {
        .array => |len| {
            try self.stack.append(self.allocator, .{ .remaining = len, .kind = .array });
            return .{ .array_begin = @intCast(len) };
        },
        .map => |len| {
            try self.stack.append(self.allocator, .{ .remaining = 2 * len, .kind = .map });
            return .{ .map_begin = @intCast(len) };
        },
        .string => |len| return self.startPayload(.string, 0, len),
        .binary => |len| return self.startPayload(.binary, 0, len),
        .ext => |e| return self.startPayload(.ext, e.code, e.len),
        .nil => {
            self.valueDone();
            return .nil;
        },
        .boolean => |b| {
            self.valueDone();
            return .{ .boolean = b };
        },
        .int => |n| {
            self.valueDone();
            return .{ .int = n };
        },
        .uint => |n| {
            self.valueDone();
            return .{ .uint = n };
        },
        .float => |f| {
            self.valueDone();
            return .{ .float = f };
        },
        .complex => |c| {
            self.valueDone();
            return .{ .complex = c };
        },
    }
}

/// Returns the type of the next token without consuming anything.
pub fn peekNextTokenType(self: *Self) PeekError!TokenType {
    if (self.pending_len > 0) {
        return switch (self.pending_kind) {
            .string => .string,
            .binary => .binary,
            .ext => .ext,
        };
    }
    if (self.stack.items.len > 0) {
        const level = &self.stack.items[self.stack.items.len - 1];
        if (level.remaining == 0) {
            return switch (level.kind) {
                .array => .array_end,
                .map => .map_end,
            };
        }
    }
    const marker = if (self.prefix_len > 0) self.prefix[0] else first: {
        if (self.cursor >= self.input.len) {
            if (!self.is_end_of_input) return error.BufferUnderrun;
            if (self.stack.items.len > 0) return error.UnexpectedEndOfInput;
            return .end_of_document;
        }
        break :first self.input[self.cursor];
    };
    return tokenTypeOf(marker, if (self.prefix_len > 0) self.prefix_compatible else self.options.compatible_mode);
}

/// Returns the next token, copying str, bin, and ext payloads when `when`
/// is `alloc_always`. The input must be complete, as it is for
/// `initCompleteInput`: streaming input gives `error.BufferUnderrun`.
/// `Scanner.Reader` does the same job for a stream.
pub fn nextAlloc(self: *Self, allocator: Allocator, when: AllocWhen) AllocError!Token {
    if (!self.is_end_of_input) return error.BufferUnderrun;
    const token = try self.next();
    if (when == .alloc_if_needed) return token;
    return switch (token) {
        .string => |s| .{ .allocated_string = try allocator.dupe(u8, s) },
        .binary => |b| .{ .allocated_binary = try allocator.dupe(u8, b) },
        .ext => |e| .{ .allocated_ext = .{ .code = e.code, .data = try allocator.dupe(u8, e.data) } },
        else => token,
    };
}

/// Takes raw bytes from between two values, at most `max` of them, and
/// moves past them. Nothing is taken from inside a value. Fails with
/// `error.BufferUnderrun` while more input may come, and with
/// `error.UnexpectedEndOfInput` at the end of the input.
pub fn takeRaw(self: *Self, max: usize) NextError![]const u8 {
    if (self.pending_len > 0 or self.prefix_len > 0) return error.UnexpectedEndOfInput;
    const available = self.input.len - self.cursor;
    if (available == 0) {
        if (!self.is_end_of_input) return error.BufferUnderrun;
        return error.UnexpectedEndOfInput;
    }
    const n = @min(available, max);
    const bytes = self.input[self.cursor..][0..n];
    self.cursor += n;
    return bytes;
}

/// Skips the next value, including everything nested in it.
///
/// On streaming input the call can fail with `error.BufferUnderrun`. The
/// scanner then remembers where the value started, and the next
/// `skipValue` continues with it after more input arrives.
pub fn skipValue(self: *Self) SkipError!void {
    if (self.skip_base == not_skipping) self.skip_base = self.stack.items.len;
    self.skipRest() catch |err| {
        if (err != error.BufferUnderrun) self.skip_base = not_skipping;
        return err;
    };
}

/// Reads tokens until the stack is back at `skip_base`, which is when the
/// value that is being skipped is complete.
fn skipRest(self: *Self) SkipError!void {
    const base = self.skip_base;
    // Nothing of the value is read, so a token that ends something else
    // is not its start.
    if (self.stack.items.len == base) {
        switch (try self.peekNextTokenType()) {
            .array_end, .map_end, .end_of_document => {
                self.skip_base = not_skipping;
                return error.UnexpectedEndOfInput;
            },
            else => {},
        }
    }
    while (true) {
        switch (try self.nextToken()) {
            // The payload of the value, or of something nested in it,
            // continues in later input.
            .partial_string, .partial_binary, .partial_ext => continue,
            else => {},
        }
        if (self.stack.items.len == base) break;
    }
    self.skip_base = not_skipping;
}

fn checkDepth(self: *Self) Error!void {
    if (self.stack.items.len >= self.options.max_depth) return error.ExceededDepthLimit;
}

/// Records what was too long before the error says so.
fn tooLong(self: *Self, kind: TooLong.Kind, length: u64, limit: usize) Error {
    self.too_long = .{ .kind = kind, .length = length, .limit = limit };
    return error.ValueTooLong;
}

/// Records that one value of the innermost container is delivered.
fn valueDone(self: *Self) void {
    if (self.stack.items.len == 0) return;
    const level = &self.stack.items[self.stack.items.len - 1];
    assert(level.remaining > 0);
    level.remaining -= 1;
}

/// A header that was read.
const HeaderStart = struct {
    /// The bytes of the header; empty at the end of the document.
    bytes: []const u8,
    /// The mode the header is read in.
    compatible: bool,
};

/// Reads the next header into `buf` and consumes it.
///
/// A header can be split across two pieces of input. The bytes that
/// arrived are kept in `prefix` until the rest comes, so that
/// `error.BufferUnderrun` always means that the current piece is used up.
///
/// The bytes are a part of the input when the whole header is in it, and a
/// copy in `prefix` otherwise. They stay valid until the next call.
fn readNextHeader(self: *Self) NextError!HeaderStart {
    // A header that came in parts is finished in the mode it started in,
    // whatever the options say by now.
    const split = self.prefix_len > 0;
    const compatible = if (split) self.prefix_compatible else self.options.compatible_mode;
    const first = if (split) self.prefix[0] else first: {
        if (self.cursor >= self.input.len) {
            if (!self.is_end_of_input) return error.BufferUnderrun;
            if (self.stack.items.len > 0) return error.UnexpectedEndOfInput;
            return .{ .bytes = "", .compatible = false };
        }
        break :first self.input[self.cursor];
    };
    const size = headerSize(first, compatible);
    const from_input = @min(size - self.prefix_len, self.input.len - self.cursor);
    if (from_input == size) {
        // A header that is in one piece is handed out where it is.
        self.cursor += size;
        return .{ .bytes = self.input[self.cursor - size ..][0..size], .compatible = compatible };
    }
    // A header that is cut off is collected in `prefix`.
    @memcpy(self.prefix[self.prefix_len..][0..from_input], self.input[self.cursor..][0..from_input]);
    const received = self.prefix_len + from_input;
    self.cursor += from_input;
    self.prefix_len = received;
    if (received < size) {
        if (!self.is_end_of_input) {
            self.prefix_compatible = compatible;
            return error.BufferUnderrun;
        }
        return error.UnexpectedEndOfInput;
    }
    self.prefix_len = 0;
    return .{ .bytes = self.prefix[0..size], .compatible = compatible };
}

/// Starts a payload whose header is consumed.
fn startPayload(self: *Self, kind: PayloadKind, code: i8, len: u64) NextError!Token {
    // With no payload byte in the input, wait for more rather than hand
    // out a part that carries nothing. An empty payload has nothing to
    // wait for: it is complete, and deferring it would drop it.
    if (len > 0 and self.cursor >= self.input.len and !self.is_end_of_input) {
        self.pending_kind = kind;
        self.pending_code = code;
        self.pending_len = len;
        return error.BufferUnderrun;
    }
    return self.deliver(kind, code, len);
}

/// A fixint at the cursor, when the input holds it and no header is
/// waiting in `prefix`. The cursor moves past it.
fn fixint(self: *Self) ?Token {
    if (self.prefix_len != 0 or self.cursor >= self.input.len) return null;
    const marker = self.input[self.cursor];
    if (marker >= 0x80 and marker < 0xe0) return null;
    self.cursor += 1;
    return .{ .int = @as(i8, @bitCast(marker)) };
}

fn nextPayload(self: *Self) NextError!Token {
    if (self.cursor >= self.input.len) {
        if (!self.is_end_of_input) return error.BufferUnderrun;
        return error.UnexpectedEndOfInput;
    }
    const kind = self.pending_kind;
    const code = self.pending_code;
    const remaining = self.pending_len;
    self.pending_len = 0;
    return self.deliver(kind, code, remaining);
}

/// Copies as much of a payload as the input holds into a token. When the
/// payload continues in later input, the rest is remembered and the token
/// is a `partial_*` one.
fn deliver(self: *Self, kind: PayloadKind, code: i8, len: u64) NextError!Token {
    const available = self.input.len - self.cursor;
    // Nothing more can arrive, so a short payload is final.
    if (len > available and self.is_end_of_input) return error.UnexpectedEndOfInput;
    const take: usize = @intCast(@min(available, len));
    const slice = self.input[self.cursor..][0..take];
    self.cursor += take;
    if (take < len) {
        self.pending_kind = kind;
        self.pending_code = code;
        self.pending_len = len - take;
        return payloadToken(kind, code, slice, true);
    }
    self.valueDone();
    return payloadToken(kind, code, slice, false);
}

// Headers

/// What a header says before its payload.
const Header = union(enum) {
    nil,
    boolean: bool,
    int: i64,
    uint: u64,
    float: f64,
    complex: Complex(f64),
    array: u64,
    map: u64,
    string: u64,
    binary: u64,
    ext: struct { code: i8, len: u64 },
};

/// The header size of every marker outside compatible mode. A lookup is
/// cheaper than the switch, and `next` makes one per token.
const header_sizes: [256]u8 = blk: {
    @setEvalBranchQuota(10000);
    var sizes: [256]u8 = undefined;
    for (&sizes, 0..) |*size, marker| size.* = headerSizeSwitch(@intCast(marker));
    break :blk sizes;
};

/// Bytes before the payload of a value: its marker and every fixed-size
/// field after it.
fn headerSize(marker: u8, compatible_mode: bool) usize {
    if (compatible_mode) {
        // fixext 4 and fixext 8 are the 32-bit and 64-bit timestamps of
        // vanilla MessagePack: a marker, the type, then the payload. The
        // other three are rejected, which needs the marker alone.
        return switch (marker) {
            0xd6, 0xd7 => 2,
            0xd4, 0xd5, 0xd8 => 1,
            else => header_sizes[marker],
        };
    }
    return header_sizes[marker];
}

fn headerSizeSwitch(marker: u8) u8 {
    return switch (marker) {
        0xc4, 0xcc, 0xd0, 0xd8, 0xd9 => 2,
        0xc5, 0xc7, 0xcd, 0xd1, 0xda, 0xdc, 0xde => 3,
        0xc8 => 4,
        0xc6, 0xca, 0xce, 0xd2, 0xdb, 0xdd, 0xdf => 5,
        0xc9 => 6,
        0xcb, 0xcf, 0xd3, 0xd4, 0xd6 => 9,
        0xd7 => 10,
        0xd5 => 17,
        else => 1,
    };
}

fn tokenTypeOf(marker: u8, compatible_mode: bool) Error!TokenType {
    if (compatible_mode and marker >= 0xd4 and marker <= 0xd8) {
        return switch (marker) {
            0xd6, 0xd7 => .ext,
            else => error.SyntaxError,
        };
    }
    return switch (marker) {
        0x00...0x7f, 0xd0...0xd3, 0xe0...0xff => .int,
        0x80...0x8f, 0xde...0xdf => .map_begin,
        0x90...0x9f, 0xdc...0xdd => .array_begin,
        0xa0...0xbf, 0xd9...0xdb => .string,
        0xc0 => .nil,
        0xc1 => error.SyntaxError,
        0xc2...0xc3 => .boolean,
        0xc4...0xc6, 0xd6 => .binary,
        0xc7...0xc9, 0xd7...0xd8 => .ext,
        0xca...0xcb => .float,
        0xcc...0xcf => .uint,
        0xd4...0xd5 => .complex,
    };
}

/// Parses a complete header. `bytes.len` is `headerSize(bytes[0],
/// compatible)`.
fn readHeader(bytes: []const u8, compatible: bool) Error!Header {
    const marker = bytes[0];
    if (compatible) {
        switch (marker) {
            // The 32-bit and 64-bit timestamps of vanilla MessagePack.
            0xd6 => return .{ .ext = .{ .len = 4, .code = @bitCast(bytes[1]) } },
            0xd7 => return .{ .ext = .{ .len = 8, .code = @bitCast(bytes[1]) } },
            0xd4, 0xd5, 0xd8 => return error.SyntaxError,
            else => {},
        }
    }
    return switch (marker) {
        0x00...0x7f => .{ .int = marker },
        0x80...0x8f => .{ .map = marker & 0x0f },
        0x90...0x9f => .{ .array = marker & 0x0f },
        0xa0...0xbf => .{ .string = marker & 0x1f },
        0xc0 => .nil,
        0xc1 => error.SyntaxError,
        0xc2 => .{ .boolean = false },
        0xc3 => .{ .boolean = true },
        0xc4...0xc6, 0xd6 => .{ .binary = readLength(marker, bytes) },
        0xc7...0xc9, 0xd7 => .{ .ext = .{
            .len = readLength(marker, bytes),
            .code = @bitCast(bytes[bytes.len - 1]),
        } },
        0xca => .{ .float = readFloat(f32, bytes[1..]) },
        0xcb => .{ .float = readFloat(f64, bytes[1..]) },
        0xcc => .{ .uint = bytes[1] },
        0xcd => .{ .uint = std.mem.readInt(u16, bytes[1..3], big_endian) },
        0xce => .{ .uint = std.mem.readInt(u32, bytes[1..5], big_endian) },
        0xcf => .{ .uint = std.mem.readInt(u64, bytes[1..9], big_endian) },
        0xd0 => .{ .int = @as(i8, @bitCast(bytes[1])) },
        0xd1 => .{ .int = std.mem.readInt(i16, bytes[1..3], big_endian) },
        0xd2 => .{ .int = std.mem.readInt(i32, bytes[1..5], big_endian) },
        0xd3 => .{ .int = std.mem.readInt(i64, bytes[1..9], big_endian) },
        0xd4 => .{ .complex = readComplex(f32, bytes[1..]) },
        0xd5 => .{ .complex = readComplex(f64, bytes[1..]) },
        0xd8 => .{
            .ext = .{
                .len = bytes[1] >> 4,
                // The type is a 4-bit two's complement number.
                .code = @as(i8, @bitCast(bytes[1] << 4)) >> 4,
            },
        },
        0xd9...0xdb => .{ .string = readLength(marker, bytes) },
        0xdc...0xdd => .{ .array = readLength(marker, bytes) },
        0xde...0xdf => .{ .map = readLength(marker, bytes) },
        0xe0...0xff => .{ .int = @as(i8, @bitCast(marker)) },
    };
}

/// Reads the length field of a str, bin, ext, array, or map header.
fn readLength(marker: u8, bytes: []const u8) u64 {
    return switch (marker) {
        0xc4, 0xc7, 0xd9 => bytes[1],
        0xc5, 0xc8, 0xda, 0xdc, 0xde => std.mem.readInt(u16, bytes[1..3], big_endian),
        0xc6, 0xc9, 0xdb, 0xdd, 0xdf => std.mem.readInt(u32, bytes[1..5], big_endian),
        0xd6, 0xd7 => std.mem.readInt(u64, bytes[1..9], big_endian),
        else => unreachable,
    };
}

fn readFloat(comptime F: type, bytes: []const u8) f64 {
    const Bits = @Int(.unsigned, @bitSizeOf(F));
    return @floatCast(@as(F, @bitCast(std.mem.readInt(Bits, bytes[0..@sizeOf(F)], big_endian))));
}

fn readComplex(comptime F: type, bytes: []const u8) Complex(f64) {
    return .{ .re = readFloat(F, bytes[0..@sizeOf(F)]), .im = readFloat(F, bytes[@sizeOf(F)..]) };
}

fn payloadToken(kind: PayloadKind, code: i8, slice: []const u8, partial: bool) Token {
    return switch (kind) {
        .string => if (partial) .{ .partial_string = slice } else .{ .string = slice },
        .binary => if (partial) .{ .partial_binary = slice } else .{ .binary = slice },
        .ext => if (partial)
            .{ .partial_ext = .{ .code = code, .data = slice } }
        else
            .{ .ext = .{ .code = code, .data = slice } },
    };
}

/// A scanner over a `std.Io.Reader`. It pulls more bytes whenever the
/// scanner runs out, so its calls never fail with `BufferUnderrun`.
pub const Reader = struct {
    scanner: Self,
    reader: *std.Io.Reader,

    pub const NextError = std.Io.Reader.Error || Self.Error || Allocator.Error;
    pub const AllocError = Reader.NextError;
    pub const SkipError = Reader.NextError;
    pub const PeekError = std.Io.Reader.Error || Self.Error;

    pub fn init(allocator: Allocator, io_reader: *std.Io.Reader) Reader {
        return .{ .scanner = Self.initStreaming(allocator), .reader = io_reader };
    }

    pub fn deinit(self: *Reader) void {
        self.scanner.deinit();
        self.* = undefined;
    }

    pub fn setOptions(self: *Reader, options: Self.Options) void {
        self.scanner.options = options;
    }

    pub fn stackHeight(self: *const Reader) usize {
        return self.scanner.stackHeight();
    }

    pub fn ensureTotalStackCapacity(self: *Reader, height: usize) Allocator.Error!void {
        try self.scanner.ensureTotalStackCapacity(height);
    }

    pub fn next(self: *Reader) Reader.NextError!Token {
        while (true) {
            return self.scanner.next() catch |err| switch (err) {
                error.BufferUnderrun => {
                    try self.refillBuffer();
                    continue;
                },
                else => |other| return other,
            };
        }
    }

    pub fn peekNextTokenType(self: *Reader) Reader.PeekError!TokenType {
        while (true) {
            return self.scanner.peekNextTokenType() catch |err| switch (err) {
                error.BufferUnderrun => {
                    try self.refillBuffer();
                    continue;
                },
                else => |other| return other,
            };
        }
    }

    /// Returns the next token. A payload that spans refills is assembled
    /// into memory owned by `allocator`, and so is every payload when
    /// `when` is `alloc_always`.
    pub fn nextAlloc(self: *Reader, allocator: Allocator, when: AllocWhen) Reader.AllocError!Token {
        const token = try self.next();
        switch (token) {
            // The payload continues after a refill: join the pieces.
            .partial_string => |s| return .{ .allocated_string = try self.join(allocator, s) },
            .partial_binary => |s| return .{ .allocated_binary = try self.join(allocator, s) },
            .partial_ext => |e| return .{ .allocated_ext = .{ .code = e.code, .data = try self.join(allocator, e.data) } },
            .string => |s| return if (when == .alloc_always) .{ .allocated_string = try allocator.dupe(u8, s) } else token,
            .binary => |s| return if (when == .alloc_always) .{ .allocated_binary = try allocator.dupe(u8, s) } else token,
            .ext => |e| return if (when == .alloc_always) .{ .allocated_ext = .{ .code = e.code, .data = try allocator.dupe(u8, e.data) } } else token,
            else => return token,
        }
    }

    /// Joins the pieces of a payload that spans refills. `first` is the
    /// part that arrived; the next tokens bring the rest.
    fn join(self: *Reader, allocator: Allocator, first: []const u8) Reader.AllocError![]u8 {
        var parts: std.ArrayList(u8) = .empty;
        errdefer parts.deinit(allocator);
        try parts.appendSlice(allocator, first);
        while (true) {
            const token = try self.next();
            switch (token) {
                .partial_string, .partial_binary => |s| try parts.appendSlice(allocator, s),
                .partial_ext => |e| try parts.appendSlice(allocator, e.data),
                .string, .binary => |s| {
                    try parts.appendSlice(allocator, s);
                    return parts.toOwnedSlice(allocator);
                },
                .ext => |e| {
                    try parts.appendSlice(allocator, e.data);
                    return parts.toOwnedSlice(allocator);
                },
                else => return error.UnexpectedEndOfInput,
            }
        }
    }

    pub fn skipValue(self: *Reader) Reader.SkipError!void {
        var open: usize = 0;
        while (true) {
            const token = try self.next();
            switch (token) {
                .partial_string, .partial_binary, .partial_ext => continue,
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

    fn refillBuffer(self: *Reader) std.Io.Reader.Error!void {
        const input = self.reader.peekGreedy(1) catch |err| switch (err) {
            error.ReadFailed => |e| return e,
            error.EndOfStream => return self.scanner.endInput(),
        };
        self.reader.toss(input.len);
        self.scanner.feedInput(input);
    }
};

test {
    std.testing.refAllDecls(@This());
}
