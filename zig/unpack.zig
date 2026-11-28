//! The deserializer.
//!
//! - `Scanner` turns bytes into tokens.
//! - `Value` is a document as a tree.
//! - `parseFromSlice` and the other functions decode into a Zig type.

const std = @import("std");
const common = @import("common.zig");
const ext = @import("ext.zig");
const scanner_mod = @import("unpack/Scanner.zig");
const dynamic = @import("unpack/dynamic.zig");
const static = @import("unpack/static.zig");

pub const Scanner = scanner_mod.Scanner;
pub const Token = scanner_mod.Token;
pub const TokenType = scanner_mod.TokenType;
pub const AllocWhen = scanner_mod.AllocWhen;

pub const Value = dynamic.Value;
/// Serves the tokens of a `Value`.
pub const ValueSource = dynamic.ValueSource;

pub const Parsed = static.Parsed;
pub const ParseOptions = static.ParseOptions;
pub const ParseError = static.ParseError;
pub const DuplicateFieldBehavior = static.DuplicateFieldBehavior;

/// Decodes one document from bytes into `T`.
pub const parseFromSlice = static.parseFromSlice;
/// Decodes one document from a scanner into `T`.
pub const parseFromTokenSource = static.parseFromTokenSource;
/// Decodes a `Value` tree into `T`.
pub const parseFromValue = static.parseFromValue;
/// Decodes the next value of a scanner into `T`.
pub const innerParse = static.innerParse;
/// Reads the elements of a typed-array payload into native values.
pub const decodeElements = static.decodeElements;

/// Decodes the MessagePack++ bytes that a packed_msg or deflated_msg extension
/// holds. Any other extension is `error.UnexpectedToken`.
///
/// With `allocate == .alloc_if_needed`, the strings of a packed_msg reference
/// `wrapped.data`, which must therefore outlive the result. A deflated_msg is
/// inflated into the arena of the result.
pub fn unwrap(allocator: std.mem.Allocator, wrapped: ext.Ext, options: ParseOptions) !Parsed(Value) {
    const packed_msg = @backingInt(common.ExtMarker.packed_msg);
    const deflated_msg = @backingInt(common.ExtMarker.deflated_msg);
    if (wrapped.code == packed_msg) return Value.parseFromSlice(allocator, wrapped.data, options);
    if (wrapped.code == deflated_msg) {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        // The strings of the tree reference the inflated bytes, so the
        // bytes live in the arena of the tree.
        const plain = try ext.inflate(a, wrapped.data);
        var scanner = Scanner.initCompleteInput(a, plain);
        defer scanner.deinit();
        scanner.setOptions(options.scanner);
        const value = try Value.parse(&scanner, a, options);
        if (try scanner.next() != .end_of_document) return error.UnexpectedToken;
        return .{ .arena = arena, .value = value };
    }
    return error.UnexpectedToken;
}
