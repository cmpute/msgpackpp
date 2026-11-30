MessagePack++ for Python
========================

`msgpackpp` serializes and deserializes the [MessagePack++ format](../spec/spec.md) for Python 3.10 and later. It is one shared library written in Zig around [the Zig package](..), with no Python layer and no dependency beyond the interpreter. It takes the place of the `msgpack` module: the names, the options, the exceptions, and the bytes for the formats of MessagePack are the same, and the formats that MessagePack++ adds have Python values of their own.

Build
-----

The extension needs [Zig 0.17](https://ziglang.org/download/) and the headers of the interpreter:

```sh
zig build python -Dpython-include="$(python3 -c 'import sysconfig; print(sysconfig.get_paths()["include"])')"
```

The result is `zig-out/python/msgpackpp.abi3.so` (or `msgpackpp.pyd` on Windows). It is built for the limited API (`abi3`), so one file serves every Python from 3.10 on that platform. Put its directory on `sys.path`, or build a wheel:

```sh
pip install ./python
```

`pip` runs the same `zig build` through `setup.py`, with the `ziglang` package pinned to 0.17.1 in `pyproject.toml`. The package itself declares `minimum_zig_version = "0.17.0"` and builds with either.

A wheel is built on one machine and runs on another, so a build for the host is held to a floor instead of the machine that built it: on Linux, glibc 2.17 — CentOS 7 and everything since, the floor of the `manylinux_2_17` wheels that PyPI takes, which the CI produces with `auditwheel`; on macOS, 11.0; on x86-64, the instruction set of `x86_64_v2` — Haswell (2013) and every AMD Zen; on Linux arm64, the baseline of armv8-a. A file that carries its builder's AVX-512 dies on a machine without it with SIGILL, and one that carries its builder's glibc refuses to load on an older distribution — the CI caught the first. `-Dcpu=` names another CPU, and `MSGPACKPP_CPU` does the same through `setup.py`, for a file that serves newer machines alone.

There is a second, faster build from the same source, with the whole API of one CPython. It reads the objects directly where the limited API makes a call, and it serves that CPython alone:

```sh
zig build python -Dpython-api=full \
    -Dpython-include="$(python3.12 -c 'import sysconfig; print(sysconfig.get_paths()["include"])')" \
    -Dpython-ext-suffix="$(python3.12 -c 'import sysconfig; print(sysconfig.get_config_var("EXT_SUFFIX"))')"
MSGPACKPP_PYTHON_API=full pip install ./python
```

The file takes the name the interpreter looks for, `msgpackpp.cpython-312-x86_64-linux-gnu.so`, so that it can sit next to the `abi3` one and the interpreter takes its own. The wheel is `cp312-cp312`; published next to the `cp310-abi3` one, pip gives every interpreter the one for it, and only the interpreters without a build of their own take the `abi3` wheel. A build with the whole API refuses to load into another CPython, with an `ImportError` that says which one it was built for.

Usage
-----

```python
import msgpackpp

packed = msgpackpp.packb({"id": 1, "name": "Alice", "tags": ["admin"], "score": 0.9861})
back = msgpackpp.unpackb(packed)

# Streams, with the other names of msgpack.
with open("data.bin", "wb") as out:
    msgpackpp.dump([1, 2, 3], out)
with open("data.bin", "rb") as source:
    msgpackpp.load(source)

# A socket or a pipe, in pieces of any size.
unpacker = msgpackpp.Unpacker()
while chunk := read_something():
    unpacker.feed(chunk)
    for value in unpacker:
        handle(value)

# A file, read as it goes.
for value in msgpackpp.Unpacker(open("data.bin", "rb")):
    handle(value)
```

`Packer` keeps its output when `autoreset` is false, so that `pack_array_header`, `pack_map_header`, `pack_map_pairs`, and `pack_ext_type` can write a container piece by piece. Its buffer is a `memoryview` of what is packed so far, and it cannot change while a view of it exists.

What goes with what
-------------------

The formats of MessagePack, which are what `msgpack` reads and writes:

| Python                      | Format                                   | Option                      |
|-----------------------------|------------------------------------------|-----------------------------|
| `None`                      | nil                                      |                             |
| `bool`                      | bool                                     |                             |
| `int`                       | the smallest of the nine int formats     |                             |
| `float`                     | float 64, or float 32                    | `use_single_float`          |
| `str`                       | str, str 8, str 16, str 32               | `unicode_errors`            |
| `bytes`, `bytearray`, `memoryview` of bytes | bin, or str             | `use_bin_type`              |
| `list`, `tuple`             | array                                    |                             |
| `dict`                      | map                                      |                             |
| `ExtType(code, data)`       | ext 8 or larger, or fixext 1, 2, 4, 8, 16 |                           |
| `Timestamp(seconds, nanoseconds)` | timestamp 32, 64, or 96            |                             |
| a `datetime` with a `tzinfo`| timestamp                                | `datetime=True`             |
| a `date`                    | timestamp 16, the whole days; a date of the years outside 1970–2149 takes timestamp 96 | `datetime=True` |
| anything else               | what `default(obj)` returns              | `default`                   |

Decoding is by the same table, with these choices:

| Format                | Python                          | Option                            |
|-----------------------|---------------------------------|-----------------------------------|
| str                   | `str`, or `bytes`               | `raw=True`                        |
| bin                   | `bytes`                         |                                   |
| array                 | `list`, or `tuple`              | `use_list=False`, `list_hook`     |
| map                   | `dict`                          | `object_hook`, `object_pairs_hook`|
| ext                   | `ExtType`, or what the hook returns | `ext_hook`                    |
| timestamp             | `Timestamp`, float seconds, int nanoseconds, or `datetime`; the 16-bit one, of whole days, is a `date` | `timestamp=0`, `1`, `2`, `3` |

A map key has to be a `str` or `bytes`, or the result is `ValueError`, unless `strict_map_key` is false. `strict_types=True` writes only the exact types of the table, no subclasses.

What MessagePack++ adds, in both directions:

| Python                         | Format      | Notes                                                     |
|--------------------------------|-------------|-----------------------------------------------------------|
| `int` beyond 64 bits           | apint       | exact; `OverflowError` in compatible mode                 |
| `decimal.Decimal`              | ap_decimal  | exact; the trailing zeros stay; `compact` drops them      |
| `Decimal("NaN")`, `"Infinity"` | float 64    | NaN or infinity                                           |
| `fractions.Fraction`           | ap_float    | exact; the denominator has to be a power of two           |
| `complex`                      | complex 128, or complex 64 with `compact` when that is exact | |
| `array.array`, any contiguous buffer with a format | typed array, 1 to 4 dimensions | the innermost dimension comes back as `array.array` with `use_array=True` |
| `ExtType(-9, data)`            | packed_msg  | the message inside is unpacked on decoding                |
| `ExtType(-10, data)`           | deflated_msg| the deflated message inside is unpacked on decoding       |

The extension type that a `Decimal`, a `Fraction`, a typed array, or a packed message comes back as is decided by the bytes: an ap_decimal is a `Decimal` whatever packed it, and a `-4` ext is a `Fraction`. An `ext_hook` sees every ext but the timestamps, the ones that MessagePack++ defines included, and what it returns is the value.

```python
from decimal import Decimal
from fractions import Fraction
import array

msgpackpp.unpackb(msgpackpp.packb([2**100, Decimal("1.50"), Fraction(3, 16), 1 + 2j, array.array("d", [1.5])]))
# [1267650600228229401496703205376, Decimal('1.50'), Fraction(3, 16), (1+2j), [1.5]]
```

Options
-------

`Packer`, `packb`, `pack`, and their aliases take:

| Option            | Default | Effect                                                              |
|-------------------|---------|---------------------------------------------------------------------|
| `default`         | `None`  | called once for an object that has no format                        |
| `use_single_float`| `False` | a `float` as float 32                                              |
| `autoreset`       | `True`  | `pack` returns the bytes and empties the buffer                     |
| `use_bin_type`    | `True`  | `bytes` as bin, and `str` of 32 bytes and up as str 8              |
| `strict_types`    | `False` | only the exact types have a format                                  |
| `datetime`        | `False` | a `datetime` with a `tzinfo` as a timestamp, and a `date` as one of whole days; a naive `datetime` is `ValueError` |
| `unicode_errors`  | strict  | the handler for a `str` that is not UTF-8, like `"replace"`        |
| `buf_size`        | 256 KiB | room for the buffer of a `Packer`, before it grows                 |
| `compatible_mode` | `False` | only what vanilla MessagePack understands; see below                |
| `compact`         | `False` | apint, ap_float, complex 64, and a normalized `Decimal` where they are smaller |

`Unpacker`, `unpackb`, `unpack`, and their aliases take:

| Option              | Default    | Effect                                                           |
|---------------------|------------|------------------------------------------------------------------|
| `file_like`         | `None`     | what `read(size)` is called on; `feed()` is then an error        |
| `read_size`         | 1 MiB      | how much is read from it at a time                               |
| `use_list`          | `True`     | an array as a `list`; false gives a `tuple`                      |
| `raw`               | `False`    | a str as `bytes`                                                 |
| `timestamp`         | `0`        | `Timestamp`, float seconds, int nanoseconds, or `datetime`; a 16-bit timestamp is a `date` |
| `strict_map_key`    | `True`     | a map key has to be `str` or `bytes`                             |
| `unicode_errors`    | strict     | the handler for a str that is not UTF-8                          |
| `object_hook`       | `None`     | called with each `dict` for its value                            |
| `object_pairs_hook` | `None`     | called with the list of pairs for the value of a map             |
| `list_hook`         | `None`     | called with each `list` for its value                            |
| `ext_hook`          | `None`     | called with the code and the bytes of each ext but timestamps    |
| `max_buffer_size`   | 100 MiB    | the most that may wait in an `Unpacker`; `BufferFull` beyond     |
| `max_str_len`, `max_bin_len`, `max_array_len`, `max_map_len`, `max_ext_len` | that of `max_buffer_size` for an `Unpacker`, none for `unpackb` | `ValueError` beyond |
| `use_array`         | `False`    | the innermost dimension of a typed array as an `array.array`     |
| `compatible_mode`   | `False`    | read `0xd4` to `0xd8` as vanilla MessagePack does; see below     |

`Unpacker` also has `skip()`, `read_array_header()`, `read_map_header()`, `read_bytes(n)`, and `tell()`, as in `msgpack`. While a value is incomplete, the method that started it has to finish it; another one raises `ValueError("Cannot switch unpacking methods while an object is incomplete")`.

The exceptions are those of `msgpack`, under the same names: `UnpackException` with `BufferFull`, `OutOfData`, `FormatError`, and `StackError`; `ExtraData` for what follows a complete document; and `PackException`, `PackValueError`, `PackOverflowError`, and `UnpackValueError`, which are the builtins. They are in `msgpackpp.exceptions` and in `msgpackpp`.

Compatible mode
---------------

The default writes every value in the format of MessagePack++, which `msgpack` does not read: `0xd4` to `0xd8` have other meanings. With `compatible_mode=True` the output is byte for byte what `msgpack` writes for the same values, except that `0xd4`, `0xd5`, and `0xd8` are never used: a short ext goes out as ext 8. An int beyond 64 bits, a complex number, a `Decimal` with digits, a `Fraction`, and a typed array have no vanilla format and are errors (`OverflowError` or `TypeError`), unless `default` handles them. A NaN or an infinity of `Decimal` is a float 64.

On the way back, `compatible_mode=True` reads `0xd6` and `0xd7` as the fixext 4 and 8 of MessagePack, which are the timestamps 32 and 64, and rejects `0xd4`, `0xd5`, and `0xd8` with `FormatError`. The other formats of MessagePack++ that arrive through ext 8, like a typed array, decode as they always do.

What differs from `msgpack`
---------------------------

- The formats of MessagePack++ have values: `array.array` is a typed array, where `msgpack` writes it as bin; a `Decimal` and a `Fraction` are exact numbers; an `int` of any size is fine.
- `ext_hook` is called for every ext but the timestamps. `msgpack` does the same; this is listed because the extension types of MessagePack++ pass through the hook as well.
- A negative length limit is a `ValueError`; `msgpack` accepts it and then rejects everything.
- `read_bytes(-1)` is a `ValueError`; `msgpack` fails with `SystemError`.
- After `FormatError` the stream stays on the bad byte, as in `msgpack`: every call raises again until the `Unpacker` is made anew. After a hook raises, the container the hook was called for is consumed and dropped; `msgpack` reads its elements again as values of their own.
- The depth limit is 1024 containers in both directions, as in `msgpack` 1.2.4.
- The name of a type in `can not serialize 'x' object` is qualified as CPython qualifies it, with the module for the types of CPython: `datetime.date`, `decimal.Decimal`.

The two builds
---------------

The limited API is the same from 3.10 on, and one file serves them all: for every value, the type, the items of a list, and the reference counts go through functions, because the layout of the objects is not known to the build. With the whole API of one interpreter, the macros of CPython read the fields themselves, which is what the hot paths use: the items of lists and tuples, the place of a list item, the length of a sequence, a float, the bytes of a `bytes`, and a reference count. Everything else, like `PyLong_FromLongLong` and `PyUnicode_DecodeUTF8`, is a function in both.

The same source makes both. `py.zig` is the one layer that knows the C API, and it tells the two apart by whether the translated headers have the macros (`@hasDecl(c, "PyList_GET_ITEM")`); nothing else in the module changes. ReleaseSafe, the best of a few runs on one machine:

| Work | limited API | whole API | Gain |
|---|---:|---:|---:|
| pack 2000 records | 1.95 ms | 1.64 ms | 16% |
| unpack the same | 2.64 ms | 2.54 ms | 4% |
| pack 39000 fixints | 0.90 ms | 0.78 ms | 13% |
| unpack the same | 0.48 ms | 0.41 ms | 15% |
| pack 20000 floats | 0.49 ms | 0.41 ms | 15% |
| unpack the same | 0.42 ms | 0.39 ms | 7% |
| pack 5000 tuples of five | 0.75 ms | 0.54 ms | 28% |
| unpack 50000 doubles into lists | 0.95 ms | 0.79 ms | 17% |
| unpack 5000 strings | 0.20 ms | 0.20 ms | 0% |

`msgpackpp._full_api` says which one is loaded. In the repository, `.github/workflows/python.yml` builds both on every platform with a runner and tests each with the Python it serves.

Debug builds
------------

A Debug build of the extension counts the blocks of its allocator, which `msgpackpp._live_allocations()` reports. The tests in `tests/` check that it returns to where it was after everything they do, and that the refcounts of the objects the module touches do not move.

Tests
-----

```sh
cd python
python -m pytest
```

The tests take the module from `zig-out/python` at the root of the repository, or from `MSGPACKPP_PATH`; an installed one is found on its own. Where `msgpack` is installed, the same bytes go through both modules and have to give the same value or the same exception; without it, those tests skip. They run the same on a build with the whole API, where the reference counts are the macros of CPython.
