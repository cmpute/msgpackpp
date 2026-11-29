//! The deserializer.
//!
//! - `Scanner` turns bytes into tokens.
//! - `Value` is a document as a tree.
//! - `parseFromSlice` and the other functions decode into a Zig type.

const std = @import("std");
const common = @import("common.zig");
const ext = @import("ext.zig");
const dynamic = @import("unpack/dynamic.zig");
const static = @import("unpack/static.zig");

/// Reads bytes as tokens, one call at a time.
pub const Scanner = @import("unpack/Scanner.zig");

/// One value as a scanner delivers it.
pub const Token = Scanner.Token;
/// The kind of a token.
pub const TokenType = Scanner.TokenType;
/// The kind of a token. A payload that is a copy or a piece of input has the
/// kind of its value.
pub const tokenType = Scanner.tokenType;
/// Whether payloads are copied.
pub const AllocWhen = Scanner.AllocWhen;

/// A document as a tree of values.
pub const Value = dynamic.Value;
/// Serves the tokens of a `Value`, so that the typed decoder can read a tree.
pub const ValueSource = dynamic.ValueSource;

/// A decoded value together with the arena that holds its allocations.
pub const Parsed = static.Parsed;
pub const ParseOptions = static.ParseOptions;
/// The errors of decoding from a source: a `Scanner`, a `Scanner.Reader`,
/// or a `ValueSource`.
pub const ParseError = static.ParseError;
pub const DuplicateFieldBehavior = static.DuplicateFieldBehavior;

/// Decodes one document from bytes into `T`. Nothing may follow it. The
/// result lives in an arena of its own, which `deinit` frees.
pub const parseFromSlice = static.parseFromSlice;
/// Decodes one document from a scanner or a `Scanner.Reader` into `T`, in an
/// arena of its own.
pub const parseFromTokenSource = static.parseFromTokenSource;
/// Decodes a `Value` tree into `T`, in an arena of its own.
pub const parseFromValue = static.parseFromValue;

/// Like `parseFromSlice`, with every allocation from `allocator`.
pub const parseFromSliceLeaky = static.parseFromSliceLeaky;
/// Like `parseFromTokenSource`, with every allocation from `allocator`.
pub const parseFromTokenSourceLeaky = static.parseFromTokenSourceLeaky;
/// Like `parseFromValue`, with every allocation from `allocator`.
pub const parseFromValueLeaky = static.parseFromValueLeaky;

/// Decodes the next value of a source into `T`. Types call it from their
/// `msgUnpack` method.
pub const innerParse = static.innerParse;
/// Reads the elements of a typed-array payload into native values.
pub const decodeElements = static.decodeElements;

/// The errors of `unwrap`.
pub const UnwrapError = static.ParseError(Scanner) || ext.InflateError;

/// Decodes the MessagePack++ bytes that a packed_msg or deflated_msg extension
/// holds, into an arena of its own. Any other extension is
/// `error.UnexpectedToken`.
///
/// With `allocate == .alloc_if_needed`, the strings of a packed_msg reference
/// `wrapped.data`, which must therefore outlive the result. A deflated_msg is
/// inflated into the arena of the result.
pub fn unwrap(allocator: std.mem.Allocator, wrapped: ext.Ext, options: ParseOptions) UnwrapError!Parsed(Value) {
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
        if (options.scanner) |scanner_options| scanner.setOptions(scanner_options);
        const value = try Value.parse(a, &scanner, options);
        if (try scanner.next() != .end_of_document) return error.UnexpectedToken;
        return .{ .arena = arena, .value = value };
    }
    return error.UnexpectedToken;
}
