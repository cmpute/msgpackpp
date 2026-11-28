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

pub const TokenType = std.meta.Tag(Token);

pub const AllocWhen = enum {
    /// Reference the input when the payload does not span pieces of input.
    alloc_if_needed,
    /// Always return a copy, owned by the allocator.
    alloc_always,
};

pub const Scanner = struct {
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
    pub const AllocError = Error || Allocator.Error;
    pub const PeekError = Error || error{BufferUnderrun};
    pub const SkipError = Error || Allocator.Error || error{BufferUnderrun};

    /// Nesting depth a scanner allows by default, the same as `pack`.
    pub const default_max_depth: usize = 256;

    pub const Options = struct {
        max_depth: usize = default_max_depth,
        max_string_len: usize = std.math.maxInt(usize),
        max_binary_len: usize = std.math.maxInt(usize),
        max_ext_len: usize = std.math.maxInt(usize),
        max_array_len: usize = std.math.maxInt(usize),
        max_map_len: usize = std.math.maxInt(usize),
        /// Reject bytes `0xd4` to `0xd8`, which vanilla MessagePack reads
        /// as its fixext formats.
        compatible_mode: bool = false,
    };

    /// The longest header: complex 128 with its 16 payload bytes.
    pub const max_header_size: usize = 17;

    const ContainerKind = enum { array, map };

    /// An open container.
    const Level = struct {
        /// Values still to come: elements for an array, keys and values for a
        /// map.
        remaining: u64,
        kind: ContainerKind,
    };

    pub const PayloadKind = enum { string, binary, ext };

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
    /// A payload whose bytes are still arriving.
    pending_len: u64 = 0,
    pending_kind: PayloadKind = .string,
    pending_code: i8 = 0,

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

    pub fn stackHeight(self: *const Self) usize {
        return self.stack.items.len;
    }

    pub fn ensureTotalStackCapacity(self: *Self, height: usize) Allocator.Error!void {
        try self.stack.ensureTotalCapacity(self.allocator, height);
    }

    // Reading the next token

    /// Returns the next token. At the top level of a document, the end of the
    /// input is `end_of_document`.
    pub fn next(self: *Self) NextError!Token {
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
        }

        var buf: [max_header_size]u8 = undefined;
        const header_size = try self.readNextHeader(&buf);
        if (header_size == 0) return .end_of_document;
        const header = try self.readHeader(buf[0..header_size]);

        // Limits are checked before anything is consumed.
        switch (header) {
            .array => |len| {
                if (len > self.options.max_array_len) return error.ValueTooLong;
                try self.checkDepth();
            },
            .map => |len| {
                if (len > self.options.max_map_len) return error.ValueTooLong;
                try self.checkDepth();
            },
            .string => |len| if (len > self.options.max_string_len) return error.ValueTooLong,
            .binary => |len| if (len > self.options.max_binary_len) return error.ValueTooLong,
            .ext => |e| if (e.len > self.options.max_ext_len) return error.ValueTooLong,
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
        return tokenTypeOf(marker, self.options.compatible_mode);
    }

    /// Returns the next token, copying str, bin, and ext payloads when `when`
    /// is `alloc_always`. Not available in streaming mode, where
    /// `Scanner.Reader` does the same job.
    pub fn nextAlloc(self: *Self, allocator: Allocator, when: AllocWhen) AllocError!Token {
        assert(self.is_end_of_input);
        const token = self.next() catch |err| switch (err) {
            error.BufferUnderrun => unreachable,
            else => |other| return other,
        };
        if (when == .alloc_if_needed) return token;
        return switch (token) {
            .string => |s| .{ .allocated_string = try allocator.dupe(u8, s) },
            .binary => |b| .{ .allocated_binary = try allocator.dupe(u8, b) },
            .ext => |e| .{ .allocated_ext = .{ .code = e.code, .data = try allocator.dupe(u8, e.data) } },
            else => token,
        };
    }

    /// Skips the next value, including everything nested in it.
    pub fn skipValue(self: *Self) SkipError!void {
        var open: usize = 0;
        while (true) {
            const token = try self.next();
            switch (token) {
                .partial_string, .partial_binary, .partial_ext => continue,
                .array_begin, .map_begin => open += 1,
                .array_end, .map_end => {
                    // A value does not start with the end of a container.
                    if (open == 0) return error.UnexpectedEndOfInput;
                    open -= 1;
                    if (open == 0) return;
                },
                .end_of_document => return error.UnexpectedEndOfInput,
                else => if (open == 0) return,
            }
        }
    }

    fn checkDepth(self: *Self) Error!void {
        if (self.stack.items.len >= self.options.max_depth) return error.ExceededDepthLimit;
    }

    /// Records that one value of the innermost container is delivered.
    fn valueDone(self: *Self) void {
        if (self.stack.items.len == 0) return;
        const level = &self.stack.items[self.stack.items.len - 1];
        assert(level.remaining > 0);
        level.remaining -= 1;
    }

    /// Reads the next header into `buf` and returns its length, consuming it.
    /// Returns 0 at the end of the document.
    ///
    /// A header can be split across two pieces of input. The bytes that
    /// arrived are kept in `prefix` until the rest comes, so that
    /// `error.BufferUnderrun` always means that the current piece is used up.
    fn readNextHeader(self: *Self, buf: *[max_header_size]u8) NextError!usize {
        if (self.prefix_len == 0 and self.cursor >= self.input.len) {
            if (!self.is_end_of_input) return error.BufferUnderrun;
            if (self.stack.items.len > 0) return error.UnexpectedEndOfInput;
            return 0;
        }
        const first = if (self.prefix_len > 0) self.prefix[0] else self.input[self.cursor];
        const size = headerSize(first, self.options.compatible_mode);
        const from_input = @min(size - self.prefix_len, self.input.len - self.cursor);
        @memcpy(buf[0..self.prefix_len], self.prefix[0..self.prefix_len]);
        @memcpy(buf[self.prefix_len..][0..from_input], self.input[self.cursor..][0..from_input]);
        const received = self.prefix_len + from_input;
        if (received < size) {
            if (!self.is_end_of_input) {
                @memcpy(self.prefix[0..received], buf[0..received]);
                self.prefix_len = received;
                self.cursor = self.input.len;
                return error.BufferUnderrun;
            }
            return error.UnexpectedEndOfInput;
        }
        self.cursor += from_input;
        self.prefix_len = 0;
        return size;
    }

    /// Starts a payload whose header is consumed.
    fn startPayload(self: *Self, kind: PayloadKind, code: i8, len: u64) NextError!Token {
        // With no payload byte in the input, wait for more rather than hand
        // out a part that carries nothing.
        if (self.cursor >= self.input.len and !self.is_end_of_input) {
            self.pending_kind = kind;
            self.pending_code = code;
            self.pending_len = len;
            return error.BufferUnderrun;
        }
        return self.deliver(kind, code, len);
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

    /// Bytes before the payload of a value: its marker and every fixed-size
    /// field after it.
    fn headerSize(marker: u8, compatible_mode: bool) usize {
        if (compatible_mode) {
            // fixext 4 and fixext 8 are the 32-bit and 64-bit timestamps of
            // vanilla MessagePack: a marker, the type, then the payload.
            return switch (marker) {
                0xd6, 0xd7 => 2,
                else => headerSize(marker, false),
            };
        }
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

    /// Parses a complete header. `bytes.len` is `headerSize(bytes[0])`.
    fn readHeader(self: *Self, bytes: []const u8) Error!Header {
        const marker = bytes[0];
        if (self.options.compatible_mode) {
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
        scanner: Scanner,
        reader: *std.Io.Reader,

        pub const NextError = std.Io.Reader.Error || Scanner.Error || Allocator.Error;
        pub const AllocError = Reader.NextError;
        pub const SkipError = Reader.NextError;
        pub const PeekError = std.Io.Reader.Error || Scanner.Error;

        pub fn init(allocator: Allocator, io_reader: *std.Io.Reader) Reader {
            return .{ .scanner = Scanner.initStreaming(allocator), .reader = io_reader };
        }

        pub fn deinit(self: *Reader) void {
            self.scanner.deinit();
            self.* = undefined;
        }

        pub fn setOptions(self: *Reader, options: Scanner.Options) void {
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
        /// into memory owned by `allocator`.
        pub fn nextAlloc(self: *Reader, allocator: Allocator, when: AllocWhen) Reader.AllocError!Token {
            const token_type = try self.peekNextTokenType();
            switch (token_type) {
                .string, .binary, .ext => {},
                else => return self.next(),
            }

            var parts: std.ArrayList(u8) = .empty;
            errdefer parts.deinit(allocator);
            var kind: PayloadKind = undefined;
            var code: i8 = undefined;
            var assembled = false;
            while (true) {
                const token = try self.next();
                switch (token) {
                    .partial_string => |s| {
                        kind = .string;
                        assembled = true;
                        try parts.appendSlice(allocator, s);
                    },
                    .partial_binary => |s| {
                        kind = .binary;
                        assembled = true;
                        try parts.appendSlice(allocator, s);
                    },
                    .partial_ext => |e| {
                        kind = .ext;
                        code = e.code;
                        assembled = true;
                        try parts.appendSlice(allocator, e.data);
                    },
                    .string, .binary, .ext => {
                        if (!assembled and when == .alloc_if_needed) return token;
                        var last: []const u8 = undefined;
                        switch (token) {
                            .string => |s| {
                                kind = .string;
                                last = s;
                            },
                            .binary => |s| {
                                kind = .binary;
                                last = s;
                            },
                            .ext => |e| {
                                kind = .ext;
                                code = e.code;
                                last = e.data;
                            },
                            else => unreachable,
                        }
                        try parts.appendSlice(allocator, last);
                        const data = try parts.toOwnedSlice(allocator);
                        return switch (kind) {
                            .string => .{ .allocated_string = data },
                            .binary => .{ .allocated_binary = data },
                            .ext => .{ .allocated_ext = .{ .code = code, .data = data } },
                        };
                    },
                    else => unreachable,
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
};

test {
    std.testing.refAllDecls(@This());
}
