# MessagePack++ implementation plan

Snapshot taken on 2026-11-28 against Zig 0.17.0, CPython 3.12.3 and msgpack 1.2.4 (C backend).
Every finding below was reproduced on that toolchain unless it is marked "by inspection".
Line numbers refer to commit `c5014d6`.

## Goals

1. The Zig package is the reference serializer and deserializer for the format, targeting Zig 0.17.
2. The `msgpackpp` Python module is a minimal wrapper around the Zig package (no third-party Zig libraries) that is feature-complete enough to replace the `msgpack` module.

## Status at a glance

**Status 2026-11-28: Goal 1 is implemented. Goal 2 has not started.**

- The Zig package builds on Zig 0.17.0 and has 69 tests, which pass in Debug, ReleaseSafe, ReleaseFast and ReleaseSmall. They cover every format, both feeding modes of the scanner, the limits, the errors, and round trips of every supported type.
- The serializer and the deserializer are both complete for the formats and extension types the specification defines. Details are in `zig/README.md`.
- The Python wrapper still uses the API from before the port and does not build. Porting it is the first step of Goal 2.
- The Python module exports `hello` and `pack(o)` only. `pack` is byte-identical to `msgpack.packb` for exact `int`, `float`, `str`, `bytes`, `list`, `tuple` and `dict` values. It has no unpacking, no `Packer`/`Unpacker`, no options, no `ExtType`, no `Timestamp` and no exceptions module.
- Three kinds of input crash the interpreter: non-dict mappings, nesting deeper than 256, and self-referential structures.

## Goal 1: Zig 0.17 reference implementation

The original findings follow, with every item marked done or still open.

### 1.1 Port breakages

| Where | What changed in 0.17 | Fix |
|---|---|---|
| `zig/build.zig.zon:1` | The `fingerprint` field is required | Add the field |
| `zig/pack.zig:143` | The `**` array repeat operator is removed | `@splat(x)` |
| `zig/pack.zig:47`, `342` | `std.meta.Int` is removed, and `@Type(...)` no longer exists | `@Int(.unsigned, bits)` |
| `zig/pack.zig:57-136` | `std.io` is removed. `std.Io.Writer` is a concrete vtable type whose only error is `WriteFailed` | Take `*std.Io.Writer` |
| `zig/test.zig:11`, `17` | `std.io.fixedBufferStream` and `std.fmt.fmtSliceHexUpper` are removed | `std.Io.Writer.fixed` |

- [x] Port the five items above.
- [ ] Decide how the wrapper reports out-of-memory (Goal 2). `WriteFailed` is the only writer error, so it cannot be told apart through the error set.
- [x] Remove `.checked_to_arbitrary_depth`. It had never compiled: a `BitStack` was assigned to an `ArrayList` field. `writeStreamMaxDepth` now sets the depth a stream tracks.

Unchanged in 0.17, no action needed: `@typeInfo(...).int` and `.pointer`, `ptr_info.sentinel()`, the `.vector` branch, and `std.mem.writeInt`.

### 1.2 Serializer bugs (pre-existing, all fixed)

- [x] `zig/pack.zig:438`: `beginArray()` is called without its length argument, so slices and arrays of any element type other than `u8` fail to compile.
- [x] `zig/pack.zig:394`: `@as(value, f64)` has its arguments swapped, so a comptime float literal fails to compile.
- [x] `zig/pack.zig:386`: `f128` emits zero bytes without any error.
- [x] `zig/pack.zig:516`: bin 64 writes the ext 64 marker `0xd7` instead of `0xd6` (by inspection).
- [x] `zig/pack.zig:25-36`: none of the three `PackOptions` is read. Output is byte-identical with any combination set. `emit_strings_as_arrays` would emit bin, not an array, despite its name.
- [x] `zig/pack.zig:180-183`: a full nesting stack hits `assert(false)`, and `zig/pack.zig:205` panics on a count mismatch. Both must return errors, because a panic inside the Python extension kills the interpreter.

### 1.3 Serializer: spec features not implemented

- [x] complex 64 and complex 128 (`0xd4`, `0xd5`), from `std.math.Complex(f16)`, `(f32)`, and `(f64)`.
- [x] Timestamp ext (-1) in all three sizes, in the smallest format that holds the value.
- [x] ap_float (-4) and ap_decimal (-5), as the carrier types of [Decisions](#decisions). `f16`, `f80`, and `f128` are written as exact ap_float values.
- [x] packed_msg (-9): `Ext.packedMsg`. deflated_msg (-10): `pack.packDeflatedAlloc`, with `ext.deflate` and `ext.inflate` on top of `std.compress.flate`. The inflate side is checked against a stream made by zlib.
- [ ] The `.mppk` file convention. Nothing in the code reads or writes files, so the convention is only documented in the spec.
- [x] Typed arrays (-11 to -14), including bit-packed bool arrays, through `ext.TypedArray(T)`.
- [x] Compatible mode, as decided. Timestamps use the MessagePack layout.
- [x] Compact encoding, as the `compact` option. It is off by default.
- [x] Zig value model: structs (maps), tuples (arrays), enums, tagged unions, hash maps, and the one-call `pack` and `packAlloc`.

### 1.4 Deserializer (implemented)

- [x] Scanner (`unpack.Scanner`) over a complete document or a stream that arrives in pieces, modelled on `std.json.Scanner`. It covers all 36 formats, rejects `0xc1`, and reports truncation and lengths that lie. `unpack.Scanner.Reader` feeds it from a `std.Io.Reader`. A header or payload split across two pieces of input is read correctly.
- [x] Value tree (`unpack.Value`) and typed decoding: `parseFromSlice`, `parseFromTokenSource`, and `parseFromValue` decode into ints, floats, bools, strings, bytes, slices, arrays, vectors, optionals, structs, tagged unions, enums, and hash maps. A type decodes itself with `msgUnpack` and `msgUnpackFromValue`.
- [x] Decoding of the official ext types: timestamp, apint (into any integer width), ap_float (when exact), ap_decimal, complex, typed arrays, and a one-dimensional typed array into a slice of numbers. `unpack.unwrap` decodes packed_msg and deflated_msg.
- [x] Compatible mode on decode: `0xd4`, `0xd5`, and `0xd8` are rejected, and `0xd6` and `0xd7` are read as the fixext 4 and fixext 8 of MessagePack.
- [x] Limits: nesting depth (256 by default) and the maximum length of strings, binary, arrays, maps, and extensions. All of them are errors. A declared length that lies never makes the decoder allocate for it.
- [x] Stream framing: several top-level values in one input, and trailing data reported as `error.UnexpectedToken`.

Bugs that the tests caught in code written during this work, all fixed:

- A payload was announced with zero bytes before its first byte had arrived.
- A header that fell across two pieces of input was lost.
- The typed decoder did not consume the token that closes a container.
- apint was read with the payload layout of ap_float, which turned every big int into 0.
- Compatible mode rejected the timestamps that its own serializer writes.
- A `[]const u8` was copied even when the options allowed a reference to the input.
- `unwrap` freed the inflated bytes while the tree still referenced them.

### 1.5 Build and tests

- [x] `zig build test` runs the tests. `zig/lib.zig` references the test files, which is what brings their tests into the binary.
- [x] 69 tests: every format, nesting, the options, the error paths, streaming with the input split at every byte, and round trips. Expected bytes for the vanilla formats come from msgpack-python 1.2.4.
- [x] `zig/build.zig.zon` says `minimum_zig_version = "0.17.0"` and lists every source file in `.paths`.
- [x] `zig/README.md` documents the package.

## What Goal 2 starts from

- [ ] `python/` does not build. It uses the API from before the port: `impl.WriteStream(OutStream, ...)`, a stream that is generic over its writer, `sink.writer()`, and `callconv(.C)`. It needs `addTranslateC` in place of `@cImport`, and the names inside `Scanner.Reader` have to be qualified, because 0.17 reports a name declared in both a container and the container around it as ambiguous.
- [ ] The Zig side is missing pieces the wrapper needs: converting between ap_decimal and decimal digits, building a Python int from apint bytes of any width, and turning a `TypedArrayHeader` into rows of values. `apintToInt` and `decodeElements` are the starting points.
- [ ] Mapping Zig errors to the exception classes of msgpack.

## Goal 2: Python wrapper

### 2.1 What works today

`pack` is byte-identical to `msgpack.packb` for:

- `None` and `bool`
- ints up to 64 bits
- floats, including NaN, the infinities and `-0.0`
- exact `str` and exact `bytes`
- `list`, `tuple`, `dict` with any key type, and subclasses of `list`, `tuple` and `dict`

Ints beyond 64 bits are packed as apint for every value probed. The reference module raises `OverflowError` there.

### 2.2 Interpreter crashes

| Input | Debug build | `--release=fast` (what `setup.py` uses) | msgpack 1.2.4 |
|---|---|---|---|
| `UserDict`, `os.environ`, `Counter`, `MappingProxyType`, `ChainMap` | abort | SIGSEGV | `TypeError` |
| list nested 300 deep | abort | works | `ValueError` above its limit |
| self-referential list | abort | SIGSEGV | `ValueError: recursion limit exceeded` |

- [ ] `python/pack_py.zig:130-133`: the mapping crash runs through the sequence path. `PySequence_Check` is true for any class with `__getitem__`, then `PySequence_GetItem` returns NULL, which is passed unchecked.
- [ ] `python/pack_py.zig:156-163`: the mapping fallback calls `PyList_GetItem` on the tuples returned by `PyMapping_Items` (by inspection).
- [ ] Check the results of `PySequence_GetItem`, `PySequence_Length`, `PyMapping_Length`, `PyBytes_Size` and `PyNumber_Absolute` for `-1` and NULL.
- [ ] Enforce a depth limit and return it as a Python exception.

### 2.3 Other bugs

- [ ] `python/pack_py.zig:66`: negative big ints never release the `abs()` object. Measured +13.8 MB over 300k packs.
- [ ] `python/pack_py.zig:238`: `CallingError` overwrites the exception CPython already set, so a lone-surrogate `str` raises `RuntimeError("inner error happened")` instead of `UnicodeEncodeError`.
- [ ] `python/pack_py.zig:241`: unsupported types raise `NotImplementedError("unsupported python type")`. msgpack raises `TypeError("can not serialize 'X' object")`. The type name is built and then discarded.

### 2.4 Type-mapping gaps

This is the conversion table that `python/TODO.md` calls for.

| Python value | msgpackpp today | msgpack 1.2.4 |
|---|---|---|
| `int` subclass | error | int |
| `str` subclass | array of 1-char strings | str |
| `bytes` subclass, `bytearray`, `memoryview` | array of ints | bin |
| `ExtType` | array `[code, bin]` | ext |
| `Timestamp`, `datetime` | error | ext with `datetime=True` |
| `IntEnum`, `StrEnum` | error, array of chars | int, str |
| `Decimal`, `Fraction`, `complex` | error | error, but msgpack++ has native formats for all three |
| `range`, `deque`, `array.array`, `UserList` | array | error |
| arbitrary objects | no hook | `default=` hook |

The planned mapping for `Decimal` and `Fraction` is recorded under [Decisions](#decisions).

### 2.5 Missing API against msgpack 1.2.4

- [ ] Unpack: `unpackb`, `loads`, `load`, `unpack`, and `Unpacker` (`feed`, iteration, `skip`, `read_array_header`, `read_map_header`, `read_bytes`, `tell`).
- [ ] Pack: `packb`, `dumps`, `dump`, `pack(o, stream)`, and `Packer` (`pack_array_header`, `pack_map_header`, `pack_map_pairs`, `pack_ext_type`, `reset`, `getbuffer`). The current `pack(o) -> bytes` conflicts with `pack(o, stream)`.
- [ ] Options: `default`, `use_single_float`, `autoreset`, `use_bin_type`, `strict_types`, `datetime`, `unicode_errors`, `use_list`, `timestamp`, `strict_map_key`, `object_hook`, `object_pairs_hook`, `list_hook`, `ext_hook`, the five `max_*_len`, `max_buffer_size`, `file_like`.
- [ ] `ExtType`, `Timestamp` and its helpers, the `ext` submodule, the `exceptions` submodule with its ten classes, and `version`.
- [ ] msgpack++ extras on the Python side: encoding and decoding for complex, `Decimal` and typed arrays (`array.array` or the buffer protocol), plus compatible-mode flags.
- [ ] Passing through unknown official ext types. Stock `ExtType` rejects codes below 0, so this needs its own type.

### 2.6 0.17 port of the binding itself

- [ ] `@cImport` is removed. Use `b.addTranslateC(...)` and `@import` the generated module.
- [ ] `.ob_refcnt = 1` in the module definition no longer compiles, because the refcount is an anonymous union member.
- [ ] `callconv(.C)` is now `callconv(.c)`.
- [ ] `std.ArrayList(u8)` lost `init(allocator)` and `.Writer`. Use `std.Io.Writer.Allocating`.
- [ ] `addSharedLibrary` is now `addLibrary(.{ .linkage = .dynamic })`, and `linkLibC()` is now the field `link_libc`.
- [ ] The `error.OutOfMemory` arm is gone from the pack error handler, because of the single `WriteFailed` error.

### 2.7 Packaging and tests

- [ ] `python/setup.py:21`, `37` is Windows-only (libs path, `.dll`/`.pdb` copy), and so are `python/build.sh` and `python/bench.py`.
- [ ] `ziglang` is unpinned in `pyproject.toml`, so a build pulls whatever PyPI has, not necessarily 0.17.
- [ ] `linkSystemLibrary("python3")` should be `python3.12`. A build also produced a hard dependency on `libpython3.12.so`.
- [ ] `Py_LIMITED_API` is defined, but the code needs `PyBool_Type` and friends, which it does not export. Decide between the limited API (abi3) and per-version wheels.
- [ ] `PYTHON_DEBUG` and `use-limited-api` are accepted and ignored.
- [ ] `pyproject.toml`: version `0.1` versus `0.0.1` in the zon, `requires-python >= 3.0`, no metadata.
- [ ] `python/test.py:8-17`: `test_int_roundtrip` can never pass. 12 of its 82 values exceed 64 bits and raise `OverflowError` inside `msgpack`.
- [ ] `test_unsupported_type` asserts nothing, and the tests import `msgpack` without declaring it.
- [ ] `python/io_py.zig:31`: `FileSink` is an empty stub.
- [ ] No CI. Free-threaded builds are untested.

## Spec gaps that block a reference implementation

- [x] The format-to-type and type-to-format tables in `spec/spec.md` omitted complex numbers. They have rows now. bin 64, ext 64, and the official ext types were listed already.
- [x] `spec/spec-ext.md` said fixext ids are "-1~8". The format is a 4-bit signed value, so the range is -8 to 7.
- [x] The non-compact ap_decimal diagram was labelled `ext header(-4)`, and the `EE` codes were written `02`/`03` instead of `10`/`11`.
- [x] The ap_float text did not state the signedness and endianness of `expn`.
- [x] `zig/common.zig` had `bit_array = -6`, which the spec does not define. It is removed: bool arrays use the uint8 tag of a typed array.

## Decisions

### Arbitrary-precision numbers (ap_float and ap_decimal)

Decided 2026-11-28.

**Zig side: two small carrier types, no arithmetic.** `std` has no arbitrary-precision float or decimal type, and the wire format is already a sign, an unsigned big-endian integer mantissa and an exponent, so the carrier type mirrors it:

```zig
pub fn ApNumber(comptime base: u8) type {
    return struct {
        negative: bool,
        /// Unsigned big-endian integer without leading zero bytes. Empty means zero.
        mantissa: []const u8,
        /// value = (-1)^negative * mantissa * base^exponent
        exponent: i64,
    };
}

pub const ApFloat = ApNumber(2); // ext -4
pub const ApDecimal = ApNumber(10); // ext -5
```

- Decoding from a slice does not copy, and encoding only writes a header and the bytes.
- The library converts every Zig binary float (`f16`, `f32`, `f64`, `f80`, `f128`) to ap_float exactly, and converts to a Zig float while reporting whether the result is exact.
- Base conversion and big-integer arithmetic use `std.math.big.int`, which is part of `std`.
- An exponent outside `i64` is an error. The spec needs a matching entry in its Limitation section.

**Python side: no custom types.**

| Python type | Format | Losslessness |
|---|---|---|
| `decimal.Decimal` | ap_decimal | Exact both ways. `as_tuple()` returns sign, digits and exponent directly. |
| `fractions.Fraction` | ap_float | Decoding is always exact. Encoding needs a denominator that is a power of two, otherwise `TypeError`. |
| `float` | float64 | Same as msgpack. |

Base conversion runs in Zig. Python 3.11+ rejects `int`/`str` conversions above 4300 digits by default, while `Decimal(string)` is exact and independent of the context precision.

**Decisions**

1. Trailing zeros are preserved on encode. `Decimal("1.50")` is encoded as 150 times 10^-2. Decoders accept both the preserved and the normalized form. A `compact` option normalizes.
2. `f32` and `f64` stay float32 and float64, so output stays byte-identical to msgpack. ap_float is emitted only for explicit `ApFloat` or `Fraction` values and for Zig `f16`, `f80` and `f128`. Compact encoding (apint or ap_float when strictly smaller) is a single option, off by default, and replaces `emit_compact_integers`.
3. A non-finite `Decimal` (`NaN`, `Infinity`, `sNaN`) is encoded as float64 NaN or infinity. `sNaN` becomes a quiet NaN.

### Decisions made while implementing Goal 1

These follow from the decisions above, or fill in details that the code had to settle. Overrule any of them.

- **Byte slices.** `emit_strings_as_arrays` is replaced by `bytes`, which takes `auto` (str when the content is valid UTF-8, otherwise bin), `string`, `binary`, or `array`. `emit_compact_integers` is replaced by `compact`.
- **Compatible mode on decode** reads `0xd6` and `0xd7` as the fixext 4 and fixext 8 of MessagePack. Rejecting them, as the spec used to say, made the output of the compatible serializer unreadable by the compatible deserializer. `spec/spec.md` says so now.
- **An ap_float that comes from a float has an odd mantissa.** Otherwise 1.5 was `6 * 2^-2` from an `f16` and `24 * 2^-4` from an `f64`, and the same number gave different bytes in different languages.
- **ap number details**, now in `spec/spec-ext.md`: `expn` is a big-endian two's complement integer without redundant sign bytes. Zero has an empty mantissa and may be negative.
- **Booleans in a typed array** are bit-packed from the least significant bit of each byte, and the padding bits are zero. The spec did not say, so this is in `spec/spec-ext.md` now.
- **The Value tree keeps extension values raw.** Their official meaning is applied by the typed decoder, by `getInt` for an apint that fits `i64`, and by `unpack.unwrap` for packed_msg and deflated_msg.
- **A one-dimensional typed array decodes into a slice** of exactly its element type. Any other shape decodes only into `ext.TypedArray(T)`.
- **Names.** The hooks are `msgPack` for encoding and `msgUnpack` and `msgUnpackFromValue` for decoding, following the existing `msgPack`. The deserializer lives in `msgpackpp.unpack`.
- **Strings reference the input by default**, as in `std.json`, unless the target is mutable or `allocate` is `alloc_always`. A `Scanner.Reader` always copies, because its buffer is reused.
- **Spec corrections applied.** The fixext type range is -8 to 7, the second ap_decimal diagram is labelled -5, the `EE` codes are `10` and `11`, and the conversion tables in `spec/spec.md` have rows for complex numbers.

### Compatible mode

Decided 2026-11-28.

- The default mode is msgpack++ mode, where every type has a native encoding.
- Compatible mode guarantees that vanilla msgpack understands the whole output:
  - It never emits `0xd4` to `0xd8`.
  - An int beyond 64 bits is an error (`OverflowError` in Python).
  - Complex, ap_float, ap_decimal and typed arrays are errors (`TypeError` in Python).
  - Timestamps use the vanilla layout: `d6 ff` (32-bit), `d7 ff` (64-bit), `c7 0c ff` (96-bit).
  - Any other fixext is emitted as ext 8.
  - A float wider than 64 bits is emitted as float64 when that is exact, and is an error otherwise.
- On decode, compatible mode rejects `0xd4` to `0xd8`. A msgpack++-specific ext type that arrives through ext 8 or larger is returned as opaque data with its negative code.
- Reason: msgpack 1.2.4 fails on every msgpack++ byte sequence. `0xd4` to `0xd8` give `ExtraData` or an incomplete-input error, and a negative ext code gives `ValueError: code must be 0~127`. Changing only the byte layout would not make the output readable.
- msgpack 1.2.4 reads timestamps in ext 8 but emits `d6 ff`, `d7 ff` and `c7 0c ff`, which is the layout the msgpack spec requires. Compatible mode emits that layout, so its output is byte-identical to msgpack.
- The "Recommended behavior" paragraphs in `spec/spec.md` need the matching changes.

### Python module layout

Decided 2026-11-28.

Everything is written in Zig and ships as a single shared object. `ExtType`, `Timestamp` and the exception classes are defined in Zig through the limited API, and there is no Python layer. This overrules the recommendation to follow msgpack's layout.

### Python ABI

Decided 2026-11-28.

The wrapper uses the limited API with `Py_LIMITED_API = 0x030A0000` (abi3), so one wheel per platform serves Python 3.10 and later. The C-API functions checked are all declared for the limited API in the 3.12 headers. Per-element type checks and reference counting then go through functions instead of macros, which is slower. If the benchmark shows a real gap, a second build without the limit can be added.

### Typed arrays on the Python side

Decided 2026-11-28.

The wrapper accepts `array.array` and any contiguous array that implements the buffer protocol. numpy is not imported and is not in the test matrix for now. Decoding returns a nested `list` by default, with an option to return `array.array`.

### License

Deferred. The repository has no `LICENSE` file, and one must be chosen before anything is published.

### Defaults taken without confirmation

- **Spec wording for the smallest format.** The SHOULD in `spec/spec.md` is read as applying among the msgpack-compatible formats. Using apint or ap_float when it is smaller is the compact option from decision 2.
- **Details of the ap number formats**, to add to `spec/spec-ext.md`: `expn` is big-endian two's complement with no redundant sign bytes. Zero has an empty mantissa, and decoders also accept a single `0x00`. Negative zero is allowed. Decoders accept `x1` with zero exponent bytes.
- **Spec corrections.** The fixext id range is -8 to 7, the second ap_decimal diagram is labelled -4, the `EE` codes are `10` and `11`, and the conversion tables in `spec/spec.md` get rows for complex, bin 64, ext 64 and the official ext types.
- **Dead code removed.** `bit_array = -6` in `zig/common.zig` is not defined by the spec, because bool arrays use the typed-array tag. `MarkerValue` is unused.
- **Signatures.** The current `pack(o) -> bytes` is replaced by msgpack's `packb(o) -> bytes` and `pack(o, stream)`.
- **Errors.** Exception names, hierarchy and messages mirror msgpack. A depth limit is reported as `ValueError`, as msgpack does.
- **`ExtType`** accepts codes from -128 to 127, so unknown official ext types pass through as opaque data.
- **No automatic wrapping.** `dump` and `pack(o, stream)` write plain bytes, not packed_msg, so msgpack can read them.
- **Types msgpack rejects** stay rejected: `date`, `time`, `timedelta`, `set`, `frozenset` and naive `datetime`.
- **Zig deserializer naming** mirrors `std.json` (`Scanner`, `Token`, `Value`, `parseFromSlice`).
- **`[]const u8`** keeps the current rule: str when the content is valid UTF-8, otherwise bin.
- **Release builds** use ReleaseSafe. Unpacking handles untrusted input, and in ReleaseFast an out-of-bounds access is undefined behaviour.

## Order of work

1. [x] Settle the I/O interface on `*std.Io.Writer`/`*std.Io.Reader`. The ABI question is decided: see "Python ABI" under Decisions.
2. [x] Port the serializer, fix the bugs in 1.2, and wire up `zig build test`.
3. [x] Build the deserializer: scanner, then value tree, then typed decoding.
4. [ ] Python, in order: make `pack` crash-proof and define the type table; add `unpackb`/`Unpacker` (this needs the Zig deserializer), then `Packer`, then `ExtType`/`Timestamp`/exceptions.
5. [ ] Cross-platform packaging, a pinned `ziglang`, and CI.
