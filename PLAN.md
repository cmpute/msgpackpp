# MessagePack++ implementation plan

Snapshot taken on 2026-11-28 against Zig 0.17.0, CPython 3.12.3 and msgpack 1.2.4 (C backend).
Every finding below was reproduced on that toolchain unless it is marked "by inspection".
Line numbers refer to commit `c5014d6`. The findings of the review on 2026-11-29 refer to the tree before that review.

## Goals

1. The Zig package is the reference serializer and deserializer for the format, targeting Zig 0.17.
2. The `msgpackpp` Python module is a minimal wrapper around the Zig package (no third-party Zig libraries) that is feature-complete enough to replace the `msgpack` module.

## Status at a glance

**Status 2026-11-29: Goal 1 is implemented and reviewed; Goal 2 is implemented.**

- The Zig package is the root of this repository, so that `zig fetch` can take a release of it. It builds on Zig 0.17.0 and 0.17.1 and has 91 tests, which pass in Debug, ReleaseSafe, ReleaseFast and ReleaseSmall and for 32-bit x86. They cover every format, both feeding modes of the scanner, the limits, the errors, and round trips of every supported type.
- The serializer and the deserializer are both complete for the formats and extension types the specification defines. Details are in `README.md`. `zig build bench` times the hot paths.
- A review on 2026-11-29 found 15 defects in Goal 1, all fixed, and four optimizations, all measured. See [Review of Goal 1](#review-of-goal-1).
- The Python wrapper is one shared library in `python/*.zig`, built by `zig build python`, that takes the place of `msgpack`: the same names, options, exceptions, and bytes for MessagePack, and Python values for every format of MessagePack++. It has 158 tests in `python/tests/` and builds as a `cp310-abi3` wheel. See [Goal 2: Python wrapper](#goal-2-python-wrapper) and `python/README.md`.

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
- [x] Timestamp 16, whole days since the epoch, which the spec defines. `Timestamp.encodeAs(.bits16)` writes it and `decode` reads it, and the smallest-format choice keeps an instant in the wider formats; a Python `date` packs as one when the datetime option is on, and a 16-bit payload decodes to a `date` under `timestamp=3`.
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

## Goal 2: Python wrapper

The old skeleton in `python/` did not build and crashed the interpreter on mappings and on nesting; it is gone. The wrapper is written anew around the ported package, in `python/*.zig`, as one shared library with no Python layer.

### What is there

- `Packer`, `packb`, `pack`, `dumps`, `dump`; `Unpacker`, `unpackb`, `unpack`, `loads`, `load`; `ExtType`, `Timestamp` with the helpers of msgpack; the `ext` and `exceptions` submodules; `version`. Every option of msgpack 1.2.4 is taken, and `compatible_mode`, `compact`, and `use_array` are added.
- The formats of MessagePack are byte-identical to `msgpack.packb`, and the errors have the names and texts of msgpack. The stream of an `Unpacker` follows msgpack through some 110 probed scenarios: input byte by byte, files that return short reads, header readers at the end of their container, skipped keys, `read_bytes` across pieces, hooks that raise, `BufferFull`, a bad byte that stays, and subclasses.
- The formats of MessagePack++ have Python values both ways: ints of any size, `Decimal` and `Fraction` exactly, `complex`, typed arrays from `array.array` and any contiguous buffer with a format (1 to 4 dimensions, either byte order, bit-packed booleans, column-major), `datetime` with `datetime=True`, and packed and deflated messages, which decode to the message inside.
- `python/tests/` holds 158 pytest cases. Where `msgpack` is installed, the same bytes go through both modules and have to give the same value or the same exception; those cases skip otherwise. Every case also checks that the refcounts of the objects the module touches do not move, and in a Debug build, that every block of the module's allocator is freed (`_live_allocations()`).
- `pip install ./python` builds the library through `setup.py` with `ziglang==0.17.1` from PyPI and packs it as a `cp310-abi3` wheel. With `MSGPACKPP_PYTHON_API=full` it builds with the whole API of the interpreter at hand instead, a `cp3XY-cp3XY` wheel that is faster and serves that CPython alone; see [A build with the whole API of one CPython](#a-build-with-the-whole-api-of-one-cpython).
- `.github/workflows/python.yml` runs the Zig tests, builds both wheels on Linux x86-64 and arm64, macOS, and Windows, and tests the `abi3` wheel with CPython 3.10 to 3.13 and the other with the one it was built for.

### Findings while implementing

- **Containers close on their end token.** The first decoder counted the values of a container and also received the end tokens the scanner emits, which left `[1, 2, 3]` with "extra data" and `[]` "incomplete". Frames close on `array_end` and `map_end` now, as the scanner says.
- **A payload in pieces was read after it was dropped.** `ArrayList.clearRetainingCapacity` fills the freed span with `0xaa` in a Debug build, and the decoded object was made after the clear. The object is made first.
- **`PyList_Append` does not steal.** Three places appended a new reference to a list and kept it: a leak of one reference per list element, found by the refcount probe and by no output. The lists are made with room for all their values now, and `PyList_SetItem` hands the reference over.
- **The depth of a dict did not count.** When dicts stopped being copied to a list of pairs, the depth check counted the snapshots of lists and tuples only. `{"k": [..1024 deep..]}` went through where msgpack refuses. The count of open containers in the stream is the depth now.
- **Keys are checked when they are put in place, not when they start.** msgpack lets a `list_hook` turn a list key into a str under `strict_map_key=False`. The decoder used to refuse the list before the hook ran.
- **`ext_hook` sees the official types too.** msgpack calls the hook for every ext but timestamps. apint, ap_float, ap_decimal, packed messages, and typed arrays went around it; they pass through it now, and what it returns is the value.
- **`int` and `str` conversions are limited to 4300 digits** on Python 3.11 and later. An apint of any width is built with `int.from_bytes`, and a `Decimal` from its text, which the module writes out of the digits itself.
- **Compatible mode rejected `0xd4`, `0xd5`, and `0xd8` only after waiting for a header** that never comes, so the error was "incomplete input". The marker alone is read now, and the error is `FormatError`.

### Speed against msgpack 1.2.4

ReleaseSafe, on the documents of the `bench.py` probe, each the best of several runs of a quarter of a second:

| Work | msgpack | msgpackpp | Ratio |
|---|---:|---:|---:|
| pack 2000 records of mixed types | 0.92 ms | 1.01 ms | 1.10× |
| unpack the same | 1.48 ms | 1.99 ms | 1.35× |
| pack 30000 ints of 16 bits | 0.55 ms | 0.64 ms | 1.17× |
| unpack the same | 0.40 ms | 0.54 ms | 1.34× |
| pack 39000 fixints | 0.85 ms | 0.87 ms | 1.02× |
| unpack the same | 0.53 ms | 0.48 ms | 0.90× |
| unpack 20000 float64 | 0.36 ms | 0.41 ms | 1.14× |
| unpack 5000 strings of 33 characters | 0.13 ms | 0.19 ms | 1.48× |
| unpack 150000 ints through an `Unpacker` on a file | 2.76 ms | 2.91 ms | 1.05× |

The wrapper started at 3.3× slower on the records when packing and 1.6× when unpacking. What closed most of it: the packer dispatches on the pointer of the type before anything else and reads a dict in place with `PyDict_Next` instead of `PyDict_Items`; a `str` is read through `PyUnicode_AsUTF8AndSize`, which is the UTF-8 that CPython keeps; the decoder makes lists with their room and hands each element over with `PyList_SetItem`; and the scanner has a fixint path that reads one byte, which took a fixint from 3.0 to 1.3 ns in `zig build bench`.

What remains is the price of the limited API, where every `PyList_SetItem`, `PyLong_Check`, and reference count is a call and not an inline macro, as [Python ABI](#python-abi) expected. The second build, with the whole API of one CPython, takes that price off: packing 10 to 16% faster on the same work (28% on a list of tuples), unpacking 4% on the records, 15% on fixints, and 17% on a typed array into lists, with strings where they were. It is measured in [the README of the wrapper](python/README.md#the-two-builds).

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

The wrapper uses the limited API with `Py_LIMITED_API = 0x030A0000` (abi3), so one wheel per platform serves Python 3.10 and later. A second build with the whole API of one CPython came later, for speed: [A build with the whole API of one CPython](#a-build-with-the-whole-api-of-one-cpython). The C-API functions checked are all declared for the limited API in the 3.12 headers. Per-element type checks and reference counting then go through functions instead of macros, which is slower. If the benchmark shows a real gap, a second build without the limit can be added.

### Typed arrays on the Python side

Decided 2026-11-28.

The wrapper accepts `array.array` and any contiguous array that implements the buffer protocol. numpy is not imported and is not in the test matrix for now. Decoding returns a nested `list` by default, with an option to return `array.array`.

### Where the Zig package lives

Decided 2026-11-29.

The Zig package is the root of the repository, with `build.zig`, `build.zig.zon` and the sources next to `spec/` and `python/`. The package was in `zig/`, and a repository fetched by URL has its `build.zig.zon` at the root, so that layout could only be used through `.path`. `.paths` in `build.zig.zon` lists the files of the package and nothing else.

### Typed decoding from a stream

Decided 2026-11-29.

Typed decoding reads a source that holds complete input, a `Scanner.Reader`, or a `ValueSource`. A scanner in streaming mode gives `error.BufferUnderrun`, where it used to hit an assertion: the decoders recurse and cannot resume in the middle of a value. A reader joins a payload that is cut at a refill.

### Decisions made while implementing Goal 2

Decided 2026-11-29. These follow from the decisions above, or fill in what the code had to settle. Overrule any of them.

- **`ext_hook` sees every ext but timestamps**, the official types of msgpack++ included, as msgpack does for the ones it knows. A hook that wants a packed message as it is returns `ExtType(code, data)`.
- **The stream of an `Unpacker` is msgpack's.** A skipped key keeps its value as the next value; `read_bytes(n)` returns what there is; an empty read from a file is the end for good; at the end, `unpack()` raises `OutOfData` and iteration stops, even inside a value. After `FormatError` every call raises again, as the bad byte stays. While a value is incomplete, the method that started it finishes it, and another one raises `ValueError`, as in msgpack.
- **A hook that raises loses its container.** msgpack reads the elements of the container again as values of their own, through an artifact of its parser; the wrapper consumes the container and goes on after it.
- **Length limits say what they are about**: `ValueError("5 exceeds max_str_len(4)")`, from a `too_long` field the scanner fills on `error.ValueTooLong`. An `Unpacker` takes its defaults from `max_buffer_size` as msgpack does; `unpackb` has no limits and takes neither `max_buffer_size`, `file_like`, nor `read_size`.
- **A Debug build counts its blocks.** The allocator of the module counts in Debug, and `msgpackpp._live_allocations()` reports the blocks that are live. It found nothing in the end; the refcount probe found the list leaks.
- **A `Decimal` is read from its text**, `-12345E-2`, which `Decimal()` takes exactly with the digits as they are, rather than from a tuple with an int per digit.
- **A `memoryview` of bytes is a bin**, as in msgpack, and a `memoryview` of anything else is a typed array. `bytearray` is a bin. `strict_types` and compatible mode leave no typed array, since vanilla MessagePack has none.
- **Python classes made in the module** (the exceptions, `ExtType`, `Timestamp`) are heap types that keep their module in a class attribute, because `PyType_GetModuleState` fails for a subclass made in Python.
- **The name in `can not serialize`** is the one CPython uses, with the module for the types of CPython: `datetime.date`, `decimal.Decimal`, `array.array`. For a class made in Python it is `module.Class`, where CPython says `Class`.

### A build with the whole API of one CPython

Decided 2026-11-29.

The limited API makes one file for every interpreter, at the price that every access to an object is a call. The second build reads the whole API of one interpreter instead, and the macros of CPython read the fields themselves.

- **The same source makes both.** `zig build python` takes `-Dpython-api=limited` (the default) or `full`. With `full`, `python/python_full.h` is translated without `Py_LIMITED_API`, and the file takes the interpreter's own `EXT_SUFFIX` from `-Dpython-ext-suffix`. `py.zig` is the one layer that knows the C API; it tells the two apart with `@hasDecl(c, "PyList_GET_ITEM")`, and some ten helpers of the hot paths have a form for each: the items of a list and a tuple, the place of a list item, the length of a sequence, a float, the bytes of a `bytes`, and a reference count. The rest of the module does not change.
- **Nothing is written by hand about the layout of an object.** `translate-c` turns the macros into functions with bodies, as the headers of that interpreter have them, so a build for 3.13 or a free-threaded one would read the right fields by construction. The two things the translator does not get right are in `py.zig`: `PyTuple_GET_ITEM` indexes a flexible array that it declares with one element, so the items are read through a many-pointer, and the `assert` of glibc does not translate, so `python/shim/assert.h` stands in for it, a no-op as the real one is with `NDEBUG`.
- **What is not done:** the data of a `str`. `PyASCIIObject` has a bit-field, which the translator makes opaque, so an ASCII fast path would need an offset by hand. A prototype of that crashed. The strings stay with `PyUnicode_DecodeUTF8`, which costs the same in both builds.
- **It serves that CPython alone, and says so.** The module checks `Py_GetVersion()` against the version in its headers when it loads, and refuses another one with an `ImportError` that names both. `msgpackpp._full_api` says which build is loaded.
- **Two wheels, and pip picks.** `MSGPACKPP_PYTHON_API=full` makes `setup.py` build the whole-API flavor and tag it `cp312-cp312`. Published next to the `cp310-abi3` wheel, pip gives CPython 3.12 the one of its own and every other interpreter the `abi3` one, by the order of its tags; checked with the two in one directory. The file names let both sit side by side too, and the interpreter takes its own.
- **What it buys**, ReleaseSafe on the same machine: packing 10 to 16% faster on the probed work and 28% on a list of tuples; unpacking 4% on the records, 10 to 15% on ints, 17% on a typed array into lists, nothing on strings. The numbers are in `python/README.md`.

### The buffer protocol on Windows for the limited flavor

Decided 2026-11-29, while getting CI green.

The three functions of the buffer protocol (`PyObject_GetBuffer`,
`PyBuffer_IsContiguous`, `PyBuffer_Release`, plus `PyObject_CheckBuffer`)
joined the limited API in 3.11, and `python3.dll` of a 3.10 installation
does not forward them. A Windows .pyd that imports them fails to load on
3.10 with `DLL load failed`, while Linux resolves everything at load time
from whatever libpython is in the process.

The limited flavor on Windows resolves the four functions from the
running interpreter at startup (`sysconfig.PYTHONDLL` names the DLL,
`GetModuleHandleA` and `GetProcAddress` fetch them); before resolution
and when they are missing, the buffer protocol reports `BufferError`.
Everywhere else, and in the full flavor, they bind at load time as
before. The limited flavor links `python3.dll` through an import library
that the build generates from the checked-in `python/python3.def` (the
symbols of the stable ABI that the module imports); the full flavor
links `pythonXY.lib` from the interpreter's `libs/` directory as
before.

### The ABI floor of the extension

Decided 2026-11-29, after the CI kept dying with SIGILL on a rotating cast of jobs.

`zig build` for a native target reads the CPU features of the machine that builds, and the wheel and test jobs of the CI run on different hosts. The x86-64 runners of GitHub are a mixed pool of Intel (AVX-512) and AMD EPYC Zen (no AVX-512) machines: a wheel that an Intel host built carries AVX-512, and a test job on an AMD host executes one at the first heavy `packb` — the module-level one of `test_memory.py:35`, which runs at collection time on every version — and dies with exit 132. Which Pythons fail in a run is which hosts they drew: ubuntu 3.11/3.13 one run, ubuntu 3.12/3.13 and Windows 3.10 the next. The macOS and arm runners never fail, because their pools have one CPU each. For one wheel on one CPU the behavior is deterministic: the wheel of run 46268209954 holds 1847 AVX-512 instructions and aborts 5 of 5 runs on a Ryzen 7535U, while a build held to `x86_64_v2` passes with none in the file.

`build.zig` holds a native x86-64 build of the extension to `x86_64_v2` — Haswell (2013) and every AMD Zen — unless `-Dcpu=` names a CPU, and `setup.py` passes `MSGPACKPP_CPU` through for the same. A cross build keeps the baseline, and the other architectures keep the CPU of the host. This matters beyond the CI: published wheels must not carry the instruction set of whatever machine built them, and before the pin every run built a file with a different one.

The same hold applies to the rest of the host, for a build with no `-Dtarget`: Linux is pinned to glibc 2.17 — CentOS 7 and everything since, the floor of the `manylinux_2_17` wheels that PyPI takes — and macOS to 11.0, which `setup.py` echoes into `MACOSX_DEPLOYMENT_TARGET`, the variable that names the platform tag of the wheel, so the file and its tag say the same thing. On x86-64 the CPU floor stays `x86_64_v2`; on Linux arm64 it is the baseline of armv8-a; on macOS arm64 the CPU of the host stays, whose real machines are all Apple silicon of one family. `auditwheel repair` in the CI workflow verifies the Linux wheels against the policy and renames them to `manylinux_2_17`, so a wheel that drifts over the floor fails there instead of on PyPI.

### Known issue: a small `None` deficit on 3.10 and 3.11

Found 2026-11-29, chasing the memory tests under Python 3.11.

On 3.10 and 3.11, heavy use of the error paths and of a `Packer` with
`autoreset=False` leaves a small deficit of `None` references behind
(about one per ten calls in the probed scenarios), which surfaces as
`none_dealloc: deallocating None` when the interpreter tears itself down.
Our own reference accounting is balanced: a Debug build counts every
`incref` and `decref` the module makes (`msgpackpp._ref_ledger(True)`,
`msgpackpp._ref_leaks()`), and `None` nets zero over the probed runs. The
decrefs therefore happen inside CPython, in code our counters do not see.
`test_memory.py` skips itself below 3.12 for this reason; on 3.12 and
later the singletons are immortal, the check is exact, and it passes.

Real bugs that the chase did find and fix, all confirmed on 3.11 before
the fix: ten places handed a borrowed singleton out as a new reference
(the results of `richcompare`, the `None` of `feed`, `skip`, `reset`,
`finish` with `autoreset=False`, and `pack(o, stream)`, and the booleans
of a typed array), and `closeArray` gave the result of `list_hook` a
second reference it never released (a leaked list and its items, which
the refcount probe caught as the int `1` growing by exactly one per
round). The `int.from_bytes` and `Decimal.as_tuple` of CPython 3.11
themselves also drop one `None` on their first call, which the tests'
warm-up absorbs.

### License

Decided 2026-11-29: Apache 2.0 — `LICENSE` at the root, `license = "Apache-2.0"` in `python/pyproject.toml`. The explicit patent grant and its defensive termination are why msgpack itself and the data and ML infrastructure around it all use it, and MIT offers nothing beyond brevity that this project needs.

### Defaults taken without confirmation

- **Spec wording for the smallest format.** The SHOULD in `spec/spec.md` is read as applying among the msgpack-compatible formats. Using apint or ap_float when it is smaller is the compact option from decision 2.
- **Details of the ap number formats**, in `spec/spec-ext.md`: `expn` is big-endian two's complement with no redundant sign bytes. Zero has an empty mantissa, and decoders also accept a single `0x00`. Negative zero is allowed. The `x1` form takes one to eight exponent bytes, and an empty one is malformed; an earlier draft of this note said decoders accept it, which the reference implementation does not.
- **Spec corrections.** The fixext id range is -8 to 7, the second ap_decimal diagram is labelled -4, the `EE` codes are `10` and `11`, and the conversion tables in `spec/spec.md` get rows for complex, bin 64, ext 64 and the official ext types.
- **Dead code removed.** `bit_array = -6` in `common.zig` is not defined by the spec, because bool arrays use the typed-array tag. `MarkerValue` is unused.
- **Signatures.** The current `pack(o) -> bytes` is replaced by msgpack's `packb(o) -> bytes` and `pack(o, stream)`.
- **Errors.** Exception names, hierarchy and messages mirror msgpack. A depth limit is reported as `ValueError`, as msgpack does.
- **`ExtType`** accepts codes from -128 to 127, so unknown official ext types pass through as opaque data.
- **No automatic wrapping.** `dump` and `pack(o, stream)` write plain bytes, not packed_msg, so msgpack can read them.
- **Types msgpack rejects** stay rejected, with one addition: a `date` packs as a timestamp 16 of whole days when the datetime option is on, which msgpack cannot do; `time`, `timedelta`, `set`, `frozenset` and naive `datetime` stay rejected.
- **Zig deserializer naming** mirrors `std.json` (`Scanner`, `Token`, `Value`, `parseFromSlice`).
- **`[]const u8`** keeps the current rule: str when the content is valid UTF-8, otherwise bin.
- **Release builds** use ReleaseSafe. Unpacking handles untrusted input, and in ReleaseFast an out-of-bounds access is undefined behaviour.

## Order of work

1. [x] Settle the I/O interface on `*std.Io.Writer`/`*std.Io.Reader`. The ABI question is decided: see "Python ABI" under Decisions.
2. [x] Port the serializer, fix the bugs in 1.2, and wire up `zig build test`.
3. [x] Build the deserializer: scanner, then value tree, then typed decoding.
4. [x] Review Goal 1: fix what it found, take the optimizations that were measured, and settle the API.
5. [x] Python, in order: make `pack` crash-proof and define the type table; add `unpackb`/`Unpacker` (this needs the Zig deserializer), then `Packer`, then `ExtType`/`Timestamp`/exceptions. Then the formats of msgpack++ both ways, the tests, the README, and the packaging; see [Goal 2: Python wrapper](#goal-2-python-wrapper).
6. [x] CI, and a build of the wheel for each platform with a runner: `.github/workflows/python.yml` builds the `cp310-abi3` wheel and the one with the whole API of CPython 3.12 on Linux x86-64 and arm64, macOS, and Windows, repairs the Linux ones to `manylinux_2_17`, and tests them. The release job is `.github/workflows/release.yml`: an on-demand run builds the wheels of the commit at hand again and publishes them to PyPI by trusted publishing. What is left is the one-time setup on PyPI — the project with this workflow as its trusted publisher — and the decision of when to cut a version.
