//! The type codes of the MessagePack++ formats.

/// First byte of every basic format.
///
/// The values `0xd4` to `0xd8` are fixext 1, 2, 4, 8, and 16 in vanilla
/// MessagePack. MessagePack++ uses them for its own formats.
pub const Marker = enum(u8) {
    null = 0xc0,
    false = 0xc2,
    true = 0xc3,
    uint8 = 0xcc,
    uint16 = 0xcd,
    uint32 = 0xce,
    uint64 = 0xcf,
    int8 = 0xd0,
    int16 = 0xd1,
    int32 = 0xd2,
    int64 = 0xd3,
    float32 = 0xca,
    float64 = 0xcb,
    complex64 = 0xd4,
    complex128 = 0xd5,

    // Variable-length formats with a 4-bit length in the first byte.
    fixPos = 0x00,
    fixNeg = 0xe0,
    fixMap = 0x80,
    fixArray = 0x90,
    fixStr = 0xa0,
    fixExt = 0xd8,

    // Formats with an explicit length.
    bin8 = 0xc4,
    bin16 = 0xc5,
    bin32 = 0xc6,
    bin64 = 0xd6,
    ext8 = 0xc7,
    ext16 = 0xc8,
    ext32 = 0xc9,
    ext64 = 0xd7,
    str8 = 0xd9,
    str16 = 0xda,
    str32 = 0xdb,
    array16 = 0xdc,
    array32 = 0xdd,
    map16 = 0xde,
    map32 = 0xdf,
};

/// Type codes of the extension types the specification defines.
///
/// Codes `0` to `127` belong to applications. The negative codes are reserved.
/// Only codes `-8` to `7` fit in the fixext format.
pub const ExtMarker = enum(i8) {
    timestamp = -1,
    ap_pos_int = -2,
    ap_neg_int = -3,
    ap_float = -4,
    ap_decimal = -5,
    packed_msg = -9,
    deflated_msg = -10,
    num_1d_array = -11,
    num_2d_array = -12,
    num_3d_array = -13,
    num_nd_array = -14,
};
