MessagePack++
=============

MessagePack++ (msgpackpp) is an efficient binary serialization format derived from MessagePack. It's like JSON, but fast and small.

This repository contains:

- the [specification of the MessagePack++ format](spec/spec.md) and [of its extension types](spec/spec-ext.md);
- [msgpackpp for Zig](#msgpackpp-for-zig), the reference serializer and deserializer, which is the root of this repository;
- [msgpackpp for Python](python/), a wrapper around the Zig package;
- [PLAN.md](PLAN.md), the implementation plan with its findings and decisions.

## msgpackpp for Zig

A serializer and deserializer for the [MessagePack++ format](spec/spec.md), written for Zig 0.17. It depends on nothing outside `std`.

`zig build test` runs the tests, and `zig build bench` times the hot paths.

### Adding the package

In `build.zig.zon`:

```zig
.dependencies = .{
    .msgpackpp = .{
        .url = "https://path/to/msgpackpp",
        .hash = "...",
        // Or, for a checkout next to your project:
        // .path = "../msgpackpp",
    },
},
```

In `build.zig`:

```zig
const msgpackpp = b.dependency("msgpackpp", .{
    .target = target,
    .optimize = optimize,
});
root.root_module.addImport("msgpackpp", msgpackpp.module("msgpackpp"));
```

### Encoding

`pack.pack` writes a Zig value to a `std.Io.Writer`. `pack.packAlloc` returns the bytes instead.

```zig
const msgpackpp = @import("msgpackpp");
const pack = msgpackpp.pack;
const unpack = msgpackpp.unpack;

const bytes = try pack.packAlloc(allocator, .{ .name = "ada", .age = 36 }, .{});
defer allocator.free(bytes);
```

What each Zig value becomes:

| Zig value                                                     | Format                                                   |
| ------------------------------------------------------------- | -------------------------------------------------------- |
| `bool`, `null`, `?T`                                          | bool, nil (or `T`)                                       |
| `iN`, `uN`, `comptime_int`                                    | the smallest int format, or apint beyond 64 bits         |
| `f32`, `f64`                                                  | float 32, float 64                                       |
| `f16`, `f80`, `f128`                                          | ap_float, exactly; NaN and infinities become float 64    |
| `[]const u8`, `[]u8`, `[N]u8`, `@Vector(N, u8)`               | str when valid UTF-8, otherwise bin (see `BytesFormat`)  |
| `[]T`, `[N]T`, `@Vector` of any other element                 | array                                                    |
| struct                                                        | map, keyed by field name; a tuple becomes an array        |
| tagged `union`                                                | map with one field, named after the active tag            |
| `enum`, enum literal                                          | str with the tag name                                    |
| `std.HashMap`, `std.AutoHashMap`, `std.StringHashMap`, and their `Unmanaged` variants | map |
| a type with `pub fn msgPack`                                  | whatever the method writes                               |

A field of an optional type that holds `null` is written as nil. Set
`emit_null_optional_fields = false` to leave such fields out. A field of type
`void` is always left out.

A value of an enum that the enum does not name, which a non-exhaustive enum
can hold, is written as an int.

For containers built one piece at a time, use a `WriteStream`:

```zig
var stream = pack.writeStream(writer, .{});
try stream.beginArray(2);
try stream.write(1);
try stream.beginMap(1);
try stream.mapKey("k");
try stream.write(@as(f64, 2.5));
try stream.endMap();
try stream.endArray();
```

A stream tracks up to 256 nested containers, at 16 bytes each.
`pack.WriteStream(n).init(writer, options)` makes one that tracks `n`. `write`
of a value that is nested `d` deep takes `d` stack frames.

A mistake, such as closing a container before all its values are written, is
an error and never a panic. The error comes before anything of the value at
fault is written.

#### Options

```zig
pack.PackOptions{
    // How byte slices are encoded: .auto, .string, .binary, or .array.
    .bytes = .auto,
    // Use apint or ap_float when that takes fewer bytes.
    .compact = false,
    // Write only what vanilla MessagePack understands.
    .compatible_mode = false,
    // Write struct fields that hold null optionals.
    .emit_null_optional_fields = true,
}
```

With `.auto`, every byte slice is checked for UTF-8 before it is written,
which takes about half a nanosecond per byte. Data that is known to be binary
is cheaper with `.binary`.

`compatible_mode` changes the output like this:

- `0xd4`, `0xd5` and `0xd8` are never written. `0xd6` and `0xd7` appear only
  as the fixext 4 and fixext 8 of MessagePack, for timestamps.
- Timestamps take the layout of MessagePack: `0xd6 0xff`, `0xd7 0xff`, or
  ext 8.
- An int beyond 64 bits, a complex number, ap_float, ap_decimal, or a typed
  array is `error.NotMsgpackCompatible`.
- A float wider than 64 bits is written as float 64 when that is exact, and
  is an error otherwise.
- An extension with a type code below zero is an error unless it is a
  timestamp. Any other extension is written as ext 8 or larger.

### Decoding into a Zig type

```zig
const User = struct { name: []const u8, age: u8 };

const parsed = try unpack.parseFromSlice(User, allocator, bytes, .{});
defer parsed.deinit();
std.debug.print("{s} is {d}\n", .{ parsed.value.name, parsed.value.age });
```

The result lives in an arena that `deinit` frees. `parseFromTokenSource` reads
from a scanner or a `Scanner.Reader` instead, and `parseFromValue` reads a
`Value` tree.

The `Leaky` variants, `parseFromSliceLeaky`, `parseFromTokenSourceLeaky` and
`parseFromValueLeaky`, take every allocation from the allocator they are
given. They free nothing when they fail, so that allocator is usually an
arena.

A map decodes into a struct, a tagged union, or a hash map. An array decodes
into a slice, an array, a vector, or a tuple. A struct field takes its default
value when the map leaves it out. `msgUnpack` and `msgUnpackFromValue` methods
let a type decode itself; `unpack.innerParse` decodes the next value inside
them.

```zig
unpack.ParseOptions{
    // What to do with a key that comes twice in a map.
    .duplicate_field_behavior = .@"error", // or .use_first, .use_last
    // Leave out map keys that name no struct field, instead of failing.
    .ignore_unknown_fields = false,
    // Copy strings into the result instead of referencing the input.
    .allocate = .alloc_if_needed,
    // Limits and mode of the scanner that reads bytes. Null leaves a
    // scanner that is passed in its options.
    .scanner = null, // or .{ .max_depth = 256, .compatible_mode = false }
}
```

With `alloc_if_needed`, a `[]const u8` references the input, which must
therefore outlive the result. A `[]u8` is always a copy. A `Scanner.Reader`
always copies, because it reuses its buffer.

A `[]const u8` takes a str, a bin, and the payload of any extension.

Typed decoding needs input that is complete, as it is for
`Scanner.initCompleteInput`. A stream is read through `Scanner.Reader`, which
joins a payload that a refill cuts.

In compatible mode the scanner rejects `0xd4`, `0xd5`, and `0xd8`, and reads
`0xd6` and `0xd7` as the fixext 4 and fixext 8 of MessagePack.

#### A document as a tree

`Value` holds a document of any shape:

```zig
const tree = try unpack.parseFromSlice(unpack.Value, allocator, bytes, .{});
defer tree.deinit();
if (tree.value.get(.{ .string = "name" })) |name| {
    std.debug.print("{s}\n", .{name.getString() orelse "?"});
}
```

`Value.parse(allocator, source, options)` builds the tree of the next value
of any source, without looking at what follows it.

Extension values stay raw in a tree. `unpack.unwrap` decodes the bytes that a
packed_msg or deflated_msg extension holds.

#### Tokens

`Scanner` is the layer under both of them:

```zig
var scanner = unpack.Scanner.initCompleteInput(allocator, bytes);
defer scanner.deinit();
while (true) {
    const token = try scanner.next();
    if (token == .end_of_document) break;
    // unpack.tokenType(token) is the kind of the token.
}
```

A scanner reads a complete document or a stream that arrives in pieces: call
`feedInput` and retry after `error.BufferUnderrun`, then `endInput` at the
end. `Scanner.Reader` does that on top of a `std.Io.Reader`. Several values
can follow each other in one stream.

`BufferUnderrun` is the only error that a scanner recovers from. A call that
was cut off, `skipValue` included, continues where it stopped once more input
arrives. After any other error, start a new scanner.

## The official extension types

`msgpackpp.ext` holds one type per extension the specification defines. Each
one encodes with `pack` and decodes with its own type.

| Type                                  | Extension          | Notes                                                     |
| ------------------------------------- | ------------------ | --------------------------------------------------------- |
| `Ext{ .code, .data }`                 | any                | `Ext.packedMsg`, `Ext.deflatedMsg`                        |
| `Timestamp{ .seconds, .nanoseconds }` | timestamp          | `fromUnix`, `fromUnixNano`, `toUnixNano`, `decode`        |
| `ApFloat`, `ApDecimal`                 | ap_float, ap_decimal | `negative`, `mantissa`, `exponent`                      |
| `std.math.Complex(f32)`, `(f64)`      | complex 64, complex 128 |                                                   |
| `TypedArray(T)`                       | num_*_array        | `data`, `dims`, `endian`, `column_major`                  |

`ApFloat` and `ApDecimal` are `(-1)^negative * mantissa * base^exponent`,
where `mantissa` is an unsigned big-endian integer. They carry a number
without doing arithmetic: `ApFloat.fromFloat` decomposes a Zig float exactly,
`toFloat` converts back only when that is exact, and `toInt` reads an integer.
`apintToInt` reads an int that arrived as an apint.

`pack.packDeflatedAlloc` compresses a value into a deflated_msg extension.
`ext.deflate` and `ext.inflate` work on raw deflate streams, and
`ext.DeflateLevel` picks how hard `deflate` tries.

A `TypedArray` is written as dense numeric data. A slice of numbers also
decodes a one-dimensional typed array of its element type:

```zig
const numbers = try unpack.parseFromSlice([]const i32, allocator, bytes, .{});
```

## msgpackpp for Python

`python/` is a wrapper around this package for Python 3.10 and later: one
shared library written in Zig, with no Python layer. It takes the place of
the `msgpack` module, with the same names, options, and exceptions, and the
same bytes for the formats of MessagePack; the formats that MessagePack++
adds have Python values of their own, like `Decimal`, `Fraction`, and
`array.array`.

```sh
zig build python -Dpython-include="$(python3 -c 'import sysconfig; print(sysconfig.get_paths()["include"])')"
```

The result is `zig-out/python/msgpackpp.abi3.so`, built for the limited API,
so one file serves every CPython from 3.10 on. With `-Dpython-api=full` the
same source builds with the whole API of one CPython, which is faster and
serves that CPython alone. `python/README.md` has the type tables, the
options, the two builds, and what differs from `msgpack`; `python/tests/`
holds the tests, which `pip install ./python` runs `zig build` for a wheel.

## Limits

Both directions allow 256 nested containers by default. The scanner also
takes a maximum length for strings, binary, arrays, maps, and extensions. The
defaults accept every length.

Typed decoding uses a native stack frame per level of nesting. The default
limit of 256 is far below what any thread holds. A `max_depth` in the
thousands and above has to be matched by the stack of the thread that decodes.

All failures are errors, never panics, so the package is safe to call from a
shared library such as the Python extension.
