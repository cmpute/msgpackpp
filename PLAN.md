# MessagePack++ implementation plan

Snapshot taken on 2026-11-28 against Zig 0.17.0, CPython 3.12.3 and msgpack 1.2.4 (C backend).
Every finding below was reproduced on that toolchain unless it is marked "by inspection".
Line numbers refer to commit `c5014d6`. The findings of the review on 2026-11-29 refer to the tree before that review.

## Goals

1. The Zig package is the reference serializer and deserializer for the format, targeting Zig 0.17.
2. The `msgpackpp` Python module is a minimal wrapper around the Zig package (no third-party Zig libraries) that is feature-complete enough to replace the `msgpack` module.

## Status at a glance

**Status 2026-11-29: Goal 1 is implemented and reviewed. Goal 2 has not started.**

- The Zig package is the root of this repository, so that `zig fetch` can take a release of it. It builds on Zig 0.17.0 and has 91 tests, which pass in Debug, ReleaseSafe, ReleaseFast and ReleaseSmall and for 32-bit x86. They cover every format, both feeding modes of the scanner, the limits, the errors, and round trips of every supported type.
- The serializer and the deserializer are both complete for the formats and extension types the specification defines. Details are in `README.md`. `zig build bench` times the hot paths.
- A review on 2026-11-29 found 15 defects in Goal 1, all fixed, and four optimizations, all measured. See [Review of Goal 1](#review-of-goal-1).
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
- [x] Decide how the wrapper reports out-of-memory (Goal 2). `WriteFailed` is the only writer error, so it cannot be told apart through the error set. `packAlloc`, `packDeflatedAlloc`, `deflate` and `inflate` now report `error.OutOfMemory`, as `std.json` does.
- [x] Remove `.checked_to_arbitrary_depth`. It had never compiled: a `BitStack` was assigned to an `ArrayList` field. `WriteStream(n)` sets the depth a stream tracks.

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

- [x] `zig build test` runs the tests. `lib.zig` references the test files, which is what brings their tests into the binary.
- [x] The tests cover every format, nesting, the options, the error paths, streaming with the input split at every byte, and round trips. Expected bytes for the vanilla formats come from msgpack-python 1.2.4.
- [x] `build.zig.zon` says `minimum_zig_version = "0.17.0"` and lists every source file in `.paths`, and nothing else: a fetched package has no specification or Python wrapper in it.
- [x] `README.md` documents the package.

## Review of Goal 1

Six reviewers went over the tree of 2026-11-28, one for the serializer, the scanner, the decoders, the extension types, the public API and one for measurements. Every finding was reproduced before it was fixed.

### Defects, all fixed

Crashes on input from the wire, in every build mode unless noted:

- A streaming scanner dropped an empty str, bin or ext whose header was the last byte of a piece of input. Through `Scanner.Reader` that reached an `unreachable`: a document ending in an empty string failed, and one with an empty string after it crashed.
- The byte count of a bool typed array overflowed on a dimension of 2^64 - 1.
- An ap number payload whose exponent field was no byte long read out of bounds.
- `toFloat` added a wire exponent near `maxInt(i64)` without carrying (safe modes).
- A header that had started in one mode was finished with the size of the other, after `setOptions` (safe modes).
- A scanner in streaming mode that was passed to typed decoding hit an assertion (safe modes).

Wrong results:

- `toFloat` returned the magnitude without its sign: -1.5 as `f16` came back as 1.5.
- The width of a dimension took three bits, so every column-major typed array was rejected by its own decoder.
- `*const [N:0]u8` left the sentinel unwritten when the elements were ints.
- A streaming `skipValue` that ran out of input forgot how deep it was, and returned a stray `array_end` on the retry.
- A `msgUnpack` method was given the unresolved `allocate` policy, and so held a string into the buffer of a reader.
- `ApDecimal.fromFloat` existed and gave a base-10 reading of a base-2 decomposition.
- `Timestamp.encodeAs(.bits32)` dropped the nanoseconds.
- Trailing zero bytes of a base-2 mantissa, a negative exponent with an exact quotient, and leading zeros in a narrow apint were refused.

Errors: `packAlloc` reported a failed allocation as `WriteFailed`, and `inflate` reported every malformed stream as `ReadFailed`.

### Optimizations, measured with `zig build bench`

Nanoseconds per element, the committed tree against the reviewed one:

| Path | Before | After |
|---|---|---|
| Tokens: fixint | 7.6-8.2 | 3.8 |
| Tokens: float64 | 8.2-8.4 | 4.5 |
| Typed `[]i64` | 18.2-19.9 | 10.3-10.5 |
| Typed `[]f64` | 29.4-30.4 | 11.0 |
| Typed maps of five fields | 226-228 | 174-175 |
| The same through a reader | 498-518 | 308-328 |
| Tree: 1M fixints | 49 | 35 |
| Tree: 20k maps | 1026-1031 | 725-740 |
| Typed array of 1M u8, big-endian | 3.4-3.6 | 0.41 |

- The scanner hands out a header where it is in the input instead of copying it, answers a fixint at once, and takes header sizes from a table.
- A container reserves room for what the unread input can hold, halved per open container and capped in bytes. A length that lies still never makes the decoder allocate for values that never come.
- Typed decoding reads numbers in an inline loop and keeps the rare extension cases out of it. Keys and scalars are not copied. A payload that a reader cut is joined, which is the only case that copies: an earlier form of this optimization read keys without joining them, and failed on every key that straddled a refill. The tests now cover keys and names that are cut at refills, with two buffer sizes.
- A typed array is written in one go, byte-swapped a block at a time when the byte order asks for it. Elements of one byte are never swapped.

Tried and left out: a single switch in `Scanner.next` (twice as slow), `store_hash = true` for the value tree (large maps 35% faster, small ones 14% slower), and two call sites for the header size (the gain halves).

### Changes to the API of the Zig package

None of them has a consumer yet, so they were made now.

- The package is the root of the repository (decided 2026-11-29).
- `ParseOptions.scanner` is `?Scanner.Options`: `null`, the default, leaves a scanner that is passed in its options.
- `parseFromValue` returns `Parsed(T)`, like the other two. `parseFromSliceLeaky`, `parseFromTokenSourceLeaky` and `parseFromValueLeaky` take the allocator for everything and free nothing on error, as in `std.json`.
- `Value.parse` takes `(allocator, source, options)`, like `innerParse`.
- `WriteStream.objectField` is `mapKey`, next to `beginMap`. `writeStreamMaxDepth` is gone: `WriteStream(n).init(writer, options)` is the one way to set the depth.
- A stream counts a value before it writes it, so an error leaves the value at fault unwritten.
- `TokenType` is an enum of the kinds a value can have. `unpack.tokenType(token)` gives the kind of a token; a copy or a piece of a payload has the kind of its value.
- `unpack/Scanner.zig` is the type, as `std/json/Scanner.zig` is. `unpack.Scanner` and `unpack.Scanner.Reader` are unchanged.
- `Marker` and `ExtMarker` are at the top level. `common` is no longer published.
- `ApNumber.decode` returns the number. `ApNumber` refuses a base other than 2 or 10 at compile time, and `fromFloat` exists for `ApFloat` only.
- `TypedArrayHeader.dim_size` is a `DimSize` of one, two, four or eight bytes.
- `deflate`, `inflate` and `unwrap` have named error sets. `inflate` reports the cause of a malformed stream.
- An enum literal is written by name. A field of type `void` is left out of a map. A `comptime` field is a compile error in the decoder.
- Kept as it was, decided 2026-11-29: `[]const u8` takes an ext payload as bytes, and compatible mode refuses every negative extension code except the timestamp.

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
- [x] `common.zig` had `bit_array = -6`, which the spec does not define. It is removed: bool arrays use the uint8 tag of a typed array.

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

A zero byte at the end of the mantissa is part of the value in base 10, where it is 256: `0x0100 * 10^3` is 256000. In base 2 it only raises the exponent. A negative exponent is fine while the divisions are exact: `200 * 10^-2` is 2.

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

### Where the Zig package lives

Decided 2026-11-29.

The Zig package is the root of the repository, with `build.zig`, `build.zig.zon` and the sources next to `spec/` and `python/`. The package was in `zig/`, and a repository fetched by URL has its `build.zig.zon` at the root, so that layout could only be used through `.path`. `.paths` in `build.zig.zon` lists the files of the package and nothing else.

### Typed decoding from a stream

Decided 2026-11-29.

Typed decoding reads a source that holds complete input, a `Scanner.Reader`, or a `ValueSource`. A scanner in streaming mode gives `error.BufferUnderrun`, where it used to hit an assertion: the decoders recurse and cannot resume in the middle of a value. A reader joins a payload that is cut at a refill.

### License

Deferred. The repository has no `LICENSE` file, and one must be chosen before anything is published.

### Defaults taken without confirmation

- **Spec wording for the smallest format.** The SHOULD in `spec/spec.md` is read as applying among the msgpack-compatible formats. Using apint or ap_float when it is smaller is the compact option from decision 2.
- **Details of the ap number formats**, to add to `spec/spec-ext.md`: `expn` is big-endian two's complement with no redundant sign bytes. Zero has an empty mantissa, and decoders also accept a single `0x00`. Negative zero is allowed. Decoders accept `x1` with zero exponent bytes.
- **Spec corrections.** The fixext id range is -8 to 7, the second ap_decimal diagram is labelled -4, the `EE` codes are `10` and `11`, and the conversion tables in `spec/spec.md` get rows for complex, bin 64, ext 64 and the official ext types.
- **Dead code removed.** `bit_array = -6` in `common.zig` is not defined by the spec, because bool arrays use the typed-array tag. `MarkerValue` is unused.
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
4. [x] Review Goal 1: fix what it found, take the optimizations that were measured, and settle the API.
5. [ ] Python, in order: make `pack` crash-proof and define the type table; add `unpackb`/`Unpacker` (this needs the Zig deserializer), then `Packer`, then `ExtType`/`Timestamp`/exceptions.
6. [ ] Cross-platform packaging, a pinned `ziglang`, and CI.
