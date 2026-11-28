# msgpackpp for Zig

A serializer and deserializer for the [MessagePack++ format](../spec/spec.md),
written for Zig 0.17. It depends on nothing outside `std`.

## Adding the package

In `build.zig.zon`:

```zig
.dependencies = .{
    .msgpackpp = .{
        .url = "https://path/to/msgpackpp",
        .hash = "...",
        // Or, for a checkout next to your project:
        // .path = "../msgpackpp/zig",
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

Run the tests with `zig build test`.

## Encoding

`pack.pack` writes a Zig value to a `std.Io.Writer`. `pack.packAlloc` returns
the bytes instead.

```zig
const msgpackpp = @import("msgpackpp");
const pack = msgpackpp.pack;
const unpack = msgpackpp.unpack;

const bytes = try pack.packAlloc(allocator, .{ .name = "ada", .age = 36 }, .{});
defer allocator.free(bytes);
```

What each Zig value becomes:

| Zig value                              | Format                                                   |
| -------------------------------------- | -------------------------------------------------------- |
| `bool`, `null`, `?T`                   | bool, nil (or `T`)                                       |
| `iN`, `uN`, `comptime_int`             | the smallest int format, or apint beyond 64 bits         |
| `f32`, `f64`                           | float 32, float 64                                       |
| `f16`, `f80`, `f128`                   | ap_float, exactly; NaN and infinities become float 64   |
| `[]const u8`, `[]u8`, `[N]u8`          | str when valid UTF-8, otherwise bin (see `BytesFormat`)  |
| `[]T`, `[N]T`, `@Vector`               | array                                                    |
| struct                                 | map, keyed by field name; a tuple becomes an array       |
| tagged `union`                         | map with one field, named after the active tag           |
| `enum`                                 | str with the tag name                                    |
| `std.HashMap`, `std.ArrayHashMap`, ... | map                                                      |
| a type with `pub fn msgPack`           | whatever the method writes                               |

A field of an optional type that holds `null` is written as nil. Set
`emit_null_optional_fields = false` to leave such fields out.

For containers built one piece at a time, use a `WriteStream`:

```zig
var stream = pack.writeStream(writer, .{});
try stream.beginArray(2);
try stream.write(1);
try stream.beginMap(1);
try stream.objectField("k");
try stream.write(@as(f64, 2.5));
try stream.endMap();
try stream.endArray();
```

A stream tracks up to 256 nested containers. `writeStreamMaxDepth` raises that.
A mistake, such as closing a container before all its values are written, is
an error and never a panic.

### Options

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

`compatible_mode` changes the output like this:

- Nothing uses bytes `0xd4` to `0xd8`.
- Timestamps take the layout of MessagePack: `0xd6 0xff`, `0xd7 0xff`, or
  ext 8.
- An int beyond 64 bits, a complex number, ap_float, ap_decimal, or a typed
  array is `error.NotMsgpackCompatible`.
- A float wider than 64 bits is written as float 64 when that is exact, and is
  an error otherwise.
- Any other fixext is written as ext 8.

## Decoding into a Zig type

```zig
const User = struct { name: []const u8, age: u8 };

const parsed = try unpack.parseFromSlice(User, allocator, bytes, .{});
defer parsed.deinit();
std.debug.print("{s} is {d}\n", .{ parsed.value.name, parsed.value.age });
```

The result lives in an arena that `deinit` frees. `parseFromTokenSource` reads
from a scanner instead, and `parseFromValue` reads a `Value` tree.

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
    // Limits and mode of the scanner.
    .scanner = .{ .max_depth = 256, .compatible_mode = false },
}
```

With `alloc_if_needed`, a `[]const u8` references the input, which must
therefore outlive the result. A `[]u8` is always a copy. A `Scanner.Reader`
always copies, because it reuses its buffer.

In compatible mode the scanner rejects `0xd4`, `0xd5`, and `0xd8`, and reads
`0xd6` and `0xd7` as the fixext 4 and fixext 8 of MessagePack.

### A document as a tree

`Value` holds a document of any shape:

```zig
const tree = try unpack.parseFromSlice(unpack.Value, allocator, bytes, .{});
defer tree.deinit();
if (tree.value.get(.{ .string = "name" })) |name| {
    std.debug.print("{s}\n", .{name.getString() orelse "?"});
}
```

Extension values stay raw in a tree. `unpack.unwrap` decodes the bytes that a
packed_msg or deflated_msg extension holds.

### Tokens

`Scanner` is the layer under both of them:

```zig
var scanner = unpack.Scanner.initCompleteInput(allocator, bytes);
defer scanner.deinit();
while (true) {
    const token = try scanner.next();
    if (token == .end_of_document) break;
    // ...
}
```

A scanner reads a complete document or a stream that arrives in pieces: call
`feedInput` and retry after `error.BufferUnderrun`, then `endInput` at the
end. `Scanner.Reader` does that on top of a `std.Io.Reader`. Several values
can follow each other in one stream.

## The official extension types

`msgpackpp.ext` holds one type per extension the specification defines. Each
one encodes with `pack` and decodes with its own type.

| Type                             | Extension      | Notes                                              |
| -------------------------------- | -------------- | -------------------------------------------------- |
| `Ext{ .code, .data }`            | any            | `Ext.packedMsg`, `Ext.deflatedMsg`                 |
| `Timestamp{ .seconds, .nanoseconds }` | timestamp | `fromUnix`, `fromUnixNano`, `toUnixNano`, `decode` |
| `ApFloat`, `ApDecimal`           | ap_float, ap_decimal | `negative`, `mantissa`, `exponent`          |
| `std.math.Complex(f32)`, `(f64)` | complex 64, complex 128 |                                           |
| `TypedArray(T)`                  | num_*_array    | `data`, `dims`, `endian`, `column_major`          |

`ApFloat` and `ApDecimal` are `(-1)^negative * mantissa * base^exponent`,
where `mantissa` is an unsigned big-endian integer. They carry a number
without doing arithmetic: `fromFloat` decomposes a Zig float exactly,
`toFloat` converts back only when that is exact, and `toInt` reads an integer.
`apintToInt` reads an int that arrived as an apint.

`pack.packDeflatedAlloc` compresses a value into a deflated_msg extension,
and `ext.inflate` expands a raw deflate stream.

A `TypedArray` is written as dense numeric data. A slice of numbers also
decodes a one-dimensional typed array of its element type:

```zig
const numbers = try unpack.parseFromSlice([]const i32, allocator, bytes, .{});
```

## Limits

Both directions allow 256 nested containers by default. The scanner also
takes a maximum length for strings, binary, arrays, maps, and extensions.
All of them are errors, never panics, so the package is safe to call from a
shared library such as the Python extension.
