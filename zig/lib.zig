//! MessagePack++ for Zig 0.17: the reference serializer and deserializer.
//!
//! - `common`: the type codes of the formats.
//! - `ext`: the extension types the specification defines.
//! - `pack`: the serializer.
//! - `unpack`: the deserializer.

const std = @import("std");

pub const common = @import("common.zig");
pub const ext = @import("ext.zig");
pub const pack = @import("pack.zig");
pub const unpack = @import("unpack.zig");

test {
    std.testing.refAllDecls(@This());
    // Referencing a file brings its tests into the binary.
    _ = @import("test.zig");
    _ = @import("unpack/Scanner.zig");
    _ = @import("unpack/scanner_test.zig");
    _ = @import("unpack/dynamic_test.zig");
    _ = @import("unpack/static_test.zig");
}
