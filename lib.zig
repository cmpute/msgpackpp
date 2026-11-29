//! MessagePack++ for Zig 0.17: the reference serializer and deserializer.
//!
//! - `ext`: the extension types the specification defines.
//! - `pack`: the serializer.
//! - `unpack`: the deserializer.
//! - `Marker` and `ExtMarker`: the type codes of the formats.

const std = @import("std");

const common = @import("common.zig");

/// First byte of every basic format.
pub const Marker = common.Marker;
/// Type codes of the extension types the specification defines.
pub const ExtMarker = common.ExtMarker;

pub const ext = @import("ext.zig");
pub const pack = @import("pack.zig");
pub const unpack = @import("unpack.zig");

test {
    std.testing.refAllDecls(@This());
    // Referencing a file brings its tests into the binary.
    _ = @import("pack_test.zig");
    _ = @import("ext_test.zig");
    _ = @import("unpack/Scanner.zig");
    _ = @import("unpack/scanner_test.zig");
    _ = @import("unpack/dynamic_test.zig");
    _ = @import("unpack/static_test.zig");
}
