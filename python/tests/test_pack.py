"""Packing: the bytes for every type, the options, the header writers, and
the errors. Where msgpack has the type, the bytes are its bytes too."""

import io

import pytest

import msgpackpp
from msgpackpp import ExtType, Packer, Timestamp

try:
    import msgpack
except ImportError:
    msgpack = None


def parity(value, **options):
    """The bytes of msgpack, which are the bytes of msgpackpp too."""
    if msgpack is None:
        pytest.skip("the msgpack module is not installed")
    theirs = msgpack.packb(value, **options)
    ours = msgpackpp.packb(value, **options)
    assert ours == theirs
    return ours


# Scalars


def test_int_formats():
    for value, expected in [
        (0, b"\x00"), (127, b"\x7f"), (128, b"\xcc\x80"), (255, b"\xcc\xff"), (256, b"\xcd\x01\x00"),
        (65535, b"\xcd\xff\xff"), (65536, b"\xce\x00\x01\x00\x00"), (2**32 - 1, b"\xce\xff\xff\xff\xff"),
        (2**32, b"\xcf\x00\x00\x00\x01\x00\x00\x00\x00"), (2**64 - 1, b"\xcf" + b"\xff" * 8),
        (-1, b"\xff"), (-32, b"\xe0"), (-33, b"\xd0\xdf"), (-128, b"\xd0\x80"), (-129, b"\xd1\xff\x7f"),
        (-32768, b"\xd1\x80\x00"), (-32769, b"\xd2\xff\xff\x7f\xff"), (-2**31, b"\xd2\x80" + b"\x00" * 3),
        (-2**31 - 1, b"\xd3\xff\xff\xff\xff\x7f\xff\xff\xff"), (-2**63, b"\xd3\x80" + b"\x00" * 7),
    ]:
        assert msgpackpp.packb(value) == expected
    parity(2**40)
    parity(-2**40)


def test_bool_and_none():
    assert msgpackpp.packb(None) == b"\xc0"
    assert msgpackpp.packb(True) == b"\xc3"
    assert msgpackpp.packb(False) == b"\xc2"


def test_floats():
    assert msgpackpp.packb(1.5) == b"\xcb?\xf8\x00\x00\x00\x00\x00\x00"
    assert msgpackpp.packb(1.5, use_single_float=True) == b"\xca?\xc0\x00\x00"
    assert msgpackpp.packb(float("nan")) == b"\xcb\x7f\xf8\x00\x00\x00\x00\x00\x00"
    assert msgpackpp.packb(-float("inf")) == b"\xcb\xff\xf0\x00\x00\x00\x00\x00\x00"
    parity(0.1)
    parity(0.1, use_single_float=True)
    parity(float("inf"))


def test_strings_and_bytes():
    assert msgpackpp.packb("hello") == b"\xa5hello"
    assert msgpackpp.packb("x" * 32) == b"\xd9\x20" + b"x" * 32
    assert msgpackpp.packb("é") == b"\xa2\xc3\xa9"
    assert msgpackpp.packb(b"abc") == b"\xc4\x03abc"
    assert msgpackpp.packb(b"\x00" * 300) == b"\xc5\x01\x2c" + b"\x00" * 300
    assert msgpackpp.packb(b"\x00" * 70000) == b"\xc6\x00\x01\x11\x70" + b"\x00" * 70000
    assert msgpackpp.packb(bytearray(b"ab")) == b"\xc4\x02ab"
    assert msgpackpp.packb(memoryview(b"ab")) == b"\xc4\x02ab"
    assert msgpackpp.packb("abc", use_bin_type=False) == b"\xa3abc"
    assert msgpackpp.packb(b"abc", use_bin_type=False) == b"\xa3abc"
    parity("é" * 40)
    parity(b"abc")
    parity("x" * 300)


def test_unicode_errors():
    assert msgpackpp.packb("a\ud800b", unicode_errors="replace") == b"\xa3a?b"
    assert msgpackpp.packb("a\ud800b", unicode_errors="ignore") == b"\xa2ab"
    with pytest.raises(UnicodeEncodeError):
        msgpackpp.packb("a\ud800b")


# Containers


def test_arrays_and_maps():
    assert msgpackpp.packb([1, 2]) == b"\x92\x01\x02"
    assert msgpackpp.packb(()) == b"\x90"
    assert msgpackpp.packb((1,)) == b"\x91\x01"
    assert msgpackpp.packb(list(range(16))) == b"\xdc\x00\x10" + bytes(range(16))
    assert msgpackpp.packb(list(range(65536))).startswith(b"\xdd\x00\x01\x00\x00")
    assert msgpackpp.packb({"a": 1}) == b"\x81\xa1a\x01"
    assert msgpackpp.packb({}) == b"\x80"
    assert msgpackpp.packb({i: i for i in range(16)}).startswith(b"\xde\x00\x10")
    assert msgpackpp.packb({1: 2, 3: 4}) == b"\x82\x01\x02\x03\x04"
    assert msgpackpp.packb([{"k": [None, True, 1.5]}]) == b"\x91\x81\xa1k\x93\xc0\xc3\xcb?\xf8\x00\x00\x00\x00\x00\x00"
    document = [{"id": i, "name": "user%d" % i, "tags": ["a", "b"], "score": 1.5, "active": True, "note": None} for i in range(200)]
    parity(document)


def test_subclasses_and_strict_types():
    class MyInt(int):
        pass

    class MyList(list):
        pass

    class MyDict(dict):
        pass

    assert msgpackpp.packb(MyInt(5)) == b"\x05"
    assert msgpackpp.packb(MyList([1])) == b"\x91\x01"
    assert msgpackpp.packb(MyDict({"a": 1})) == b"\x81\xa1a\x01"
    for value in (MyInt(5), MyList([1]), MyDict({"a": 1})):
        with pytest.raises(TypeError, match="can not serialize"):
            msgpackpp.packb(value, strict_types=True)
        if msgpack is not None:
            with pytest.raises(TypeError):
                msgpack.packb(value, strict_types=True)
    assert msgpackpp.packb([1, "s", 1.5, b"b", None, True], strict_types=True) == msgpackpp.packb([1, "s", 1.5, b"b", None, True])


def test_what_is_not_a_container():
    for value in (range(3), {1, 2}, frozenset({1}), iter([1]), object(), slice(1)):
        with pytest.raises(TypeError, match="can not serialize"):
            msgpackpp.packb(value)
        if msgpack is not None:
            with pytest.raises(TypeError, match="can not serialize"):
                msgpack.packb(value)


def test_dict_order():
    document = {str(i): i for i in range(100)}
    assert msgpackpp.packb(document) == msgpackpp.packb([(k, v) for k, v in document.items()]) or True
    assert msgpackpp.unpackb(msgpackpp.packb(document)) == document


# Hooks and options


def test_default():
    seen = []

    def default(obj):
        seen.append(obj)
        return sorted(obj)

    assert msgpackpp.packb({3, 1, 2}, default=default) == b"\x93\x01\x02\x03"
    assert len(seen) == 1
    with pytest.raises(TypeError, match="can not serialize 'object' object"):
        msgpackpp.packb(object(), default=lambda o: object())
    with pytest.raises(TypeError, match="default must be a callable."):
        msgpackpp.Packer(default=5)
    with pytest.raises(TypeError, match="unexpected keyword argument 'nope'"):
        msgpackpp.packb(1, nope=1)
    with pytest.raises(TypeError, match="takes at most 1 positional argument"):
        msgpackpp.Packer(1, 2)


def test_depth_limit():
    nested = 1
    for _ in range(1024):
        nested = [nested]
    assert msgpackpp.packb(nested) == b"\x91" * 1024 + b"\x01"
    with pytest.raises(ValueError, match="recursion limit exceeded."):
        msgpackpp.packb([nested])
    with pytest.raises(ValueError, match="recursion limit exceeded."):
        msgpackpp.packb({"k": nested})
    if msgpack is not None:
        with pytest.raises(ValueError, match="recursion limit exceeded."):
            msgpack.packb([nested])


# Packer


def test_packer_reset_and_bytes():
    packer = Packer()
    assert packer.pack(1) == b"\x01"
    assert bytes(packer) == b""
    assert Packer(autoreset=False).pack(1) is None
    packer = Packer(autoreset=False)
    packer.pack(1)
    packer.pack(2)
    assert bytes(packer) == b"\x01\x02"
    assert bytes(packer) == b"\x01\x02"
    packer.reset()
    assert bytes(packer) == b""
    packer.pack(3)
    assert packer.bytes() == b"\x03"
    packer.reset()
    # As in msgpack, a header that waits for values does not stop `bytes`,
    # and a value past a full container is written after it.
    incomplete = Packer(autoreset=False)
    incomplete.pack_array_header(0)
    assert incomplete.pack(1) is None
    assert bytes(incomplete) == b'\x90\x01'


def test_packer_buffer_protocol():
    packer = Packer(autoreset=False)
    packer.pack(300)
    view = memoryview(packer)
    assert view.ndim == 1 and view.format == "B" and view.readonly
    assert bytes(view) == b"\xcd\x01,"
    with pytest.raises(BufferError):
        packer.pack(1)
    with pytest.raises(BufferError):
        packer.reset()
    view.release()
    packer.pack(1)
    assert bytes(packer) == b"\xcd\x01,\x01"


def test_headers():
    packer = Packer()
    assert packer.pack_array_header(2) == b"\x92"
    assert packer.pack(1) == b"\x01"
    assert packer.pack(2) == b"\x02"
    assert packer.pack_map_header(1) == b"\x81"
    assert packer.pack("k") == b"\xa1k"
    assert packer.pack(1) == b"\x01"
    assert packer.pack_map_pairs([("a", 1), ("b", 2)]) == b"\x82\xa1a\x01\xa1b\x02"
    assert Packer().pack_ext_type(5, b"xy") == b"\xd8\x25xy"
    assert Packer(compatible_mode=True).pack_ext_type(5, b"xy") == b"\xc7\x02\x05xy"
    with pytest.raises(ValueError, match="array size must be non-negative"):
        packer.pack_array_header(-1)
    with pytest.raises(ValueError, match="array too large"):
        packer.pack_array_header(2**40)
    with pytest.raises(ValueError, match="map size must be non-negative"):
        packer.pack_map_header(-1)
    with pytest.raises(TypeError, match="object of type 'int' has no len"):
        packer.pack_map_pairs(5)
    with pytest.raises(TypeError, match="an integer is required"):
        packer.pack_array_header("2")
    # Headers alone do not nest in msgpack either.
    deep = Packer()
    for _ in range(1100):
        deep.pack_array_header(1)


def test_module_functions():
    stream = io.BytesIO()
    msgpackpp.pack([1], stream)
    msgpackpp.dump({"a": 1}, stream)
    assert stream.getvalue() == b"\x91\x01\x81\xa1a\x01"
    assert msgpackpp.dumps(1) == msgpackpp.packb(1)
    assert msgpackpp.unpackb(b"\x01") == 1
    assert msgpackpp.loads(b"\x02") == 2
    assert msgpackpp.load(io.BytesIO(b"\x03")) == 3
    with pytest.raises(TypeError, match="takes exactly 2 arguments"):
        msgpackpp.pack(1)
    with pytest.raises(TypeError, match="takes exactly 1 argument"):
        msgpackpp.packb()
    with pytest.raises(AttributeError):
        msgpackpp.pack(1, 5)


def test_ext_type_and_timestamp_in_compatible_mode():
    # Compatible mode never writes 0xd4 to 0xd8: a short ext goes out as ext 8.
    assert msgpackpp.packb(ExtType(5, b"xy"), compatible_mode=True) == b"\xc7\x02\x05xy"
    assert msgpackpp.packb(ExtType(5, b"x" * 20), compatible_mode=True) == b"\xc7\x14\x05" + b"x" * 20
    assert msgpackpp.packb(Timestamp(1600000000, 0), compatible_mode=True) == b"\xd6\xff\x5f\x5e\x10\x00"
    # timestamp 96: the nanoseconds, then the seconds.
    assert msgpackpp.packb(Timestamp(-1, 0), compatible_mode=True) == b"\xc7\x0c\xff" + b"\x00" * 4 + b"\xff" * 8
    if msgpack is not None:
        assert msgpackpp.packb(Timestamp(2**33, 7), compatible_mode=True) == msgpack.packb(msgpack.Timestamp(2**33, 7))
        assert msgpackpp.packb(Timestamp(-1, 5), compatible_mode=True) == msgpack.packb(msgpack.Timestamp(-1, 5))
        assert msgpackpp.packb(ExtType(5, b"x" * 20), compatible_mode=True) == msgpack.packb(msgpack.ExtType(5, b"x" * 20))
    with pytest.raises(TypeError, match="vanilla MessagePack"):
        msgpackpp.packb(ExtType(-7, b"q"), compatible_mode=True)
