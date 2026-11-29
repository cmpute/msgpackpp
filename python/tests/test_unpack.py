"""Unpacking in one call: what msgpack makes of the same bytes, the options
and hooks, and the errors."""

import math

import pytest

import msgpackpp
from msgpackpp import ExtType, Timestamp
from msgpackpp import exceptions

from conftest import assert_same_as_msgpack

try:
    import msgpack
except ImportError:
    msgpack = None


# The vanilla formats, byte for byte what msgpack makes of them.


@pytest.mark.parametrize("data", [
    b"\x2a", b"\xe0", b"\xcf" + b"\xff" * 8, b"\xd3\x80" + b"\x00" * 7, b"\xc0", b"\xc3", b"\xc2",
    b"\xcb\x3f\xf8\x00\x00\x00\x00\x00\x00", b"\xca\x41\x45\x70\xa4", b"\xa5hello", b"\xd9\x20" + b"x" * 32,
    b"\xc4\x03abc", b"\xa0", b"\xc4\x00", b"\x93\x01\x02\x03", b"\x90", b"\x82\xa1a\x01\xa1b\x02", b"\x80",
    b"\x91\x81\xa1a\x92\x01\xa1b", b"\x81\x01\x02", b"\x81\xcb\x00\x00\x00\x00\x00\x00\x00\x00\x02", b"\x81\xc0\x02",
    b"\x81\xc3\x02", b"\x81\xc4\x01a\x01", b"\x82\xa1a\x01\xa1a\x02", b"\x91\x91\x01\x02", b"\xa2\xff\xfe",
    b"\x01\x02", b"\x92\x01", b"", b"\xc1", b"\xa5ab", b"\x91" * 1024 + b"\x01", b"\x91" * 1025 + b"\x01",
    b"\xda\x00\x05hello", b"\xdb\x00\x00\x00\x05hello", b"\xc5\x00\x03abc",
])
def test_same_as_msgpack(data):
    assert_same_as_msgpack(data)


@pytest.mark.parametrize("data", [
    b"\xd6\xff\x00\x00\x00\x00", b"\xd7\xff" + b"\x00" * 8, b"\xc7\x0c\xff" + b"\x00" * 12, b"\xc7\x02\x05xy",
])
def test_same_as_msgpack_in_compatible_mode(data):
    # What the bytes 0xd4 to 0xd8 are to vanilla MessagePack.
    assert_same_as_msgpack(data, ours={"compatible_mode": True})


@pytest.mark.parametrize("data, options", [
    (b"\x81\x01\x02", {"strict_map_key": False}),
    (b"\x81\x91\x01\x02", {"strict_map_key": False}),
    (b"\xa2ab", {"raw": True}),
    (b"\xc4\x02ab", {"raw": True}),
    (b"\xa2\xff\xfe", {"unicode_errors": "replace"}),
    (b"\xa2\xff\xfe", {"unicode_errors": "ignore"}),
    (b"\xa2\xff\xfe", {"unicode_errors": "bogus"}),
    (b"\x92\x01\x92\x02", {"use_list": False}),
    (b"\x90\x80", {"use_list": False}),
    (b"\x81\xa1a\x01", {"object_hook": lambda d: ("oh", d)}),
    (b"\x81\xa1a\x01", {"object_pairs_hook": lambda pairs: ("oph", pairs)}),
    (b"\x92\x01\x02", {"list_hook": lambda l: ("lh", l)}),
    (b"\xa2ab", {"max_str_len": 1}),
    (b"\xc4\x02ab", {"max_bin_len": 1}),
    (b"\x92\x01\x02", {"max_array_len": 1}),
    (b"\x81\xa1a\x01", {"max_map_len": 0}),
    (b"\x81\xa1a\x01", {"object_hook": lambda d: 1 / 0}),
    (b"\x81\xa1a\x01", {"object_pairs_hook": lambda p: 1 / 0}),
    (b"\x91\x01\x02", {"list_hook": lambda l: 1 / 0}),
])
def test_same_as_msgpack_with_options(data, options):
    assert_same_as_msgpack(data, **options)


def test_vanilla_bytes_in_both_modes():
    document = [{"id": i, "name": "user%d" % i, "tags": ["a", "b"], "score": 1.5, "active": True, "note": None} for i in range(100)]
    data = msgpackpp.packb(document, compatible_mode=True)
    assert msgpackpp.unpackb(data) == document
    assert msgpackpp.unpackb(data, compatible_mode=True) == document
    if msgpack is not None:
        assert msgpack.unpackb(data) == document
        assert msgpackpp.unpackb(msgpack.packb(document)) == document


# The arguments.


def test_bytes_like_sources():
    assert msgpackpp.unpackb(bytearray(b"\x01")) == 1
    assert msgpackpp.unpackb(memoryview(b"\x01")) == 1
    for source in ("ab", None, 5, [1]):
        with pytest.raises(TypeError, match="a bytes-like object is required"):
            msgpackpp.unpackb(source)
    with pytest.raises(TypeError, match="unexpected keyword argument 'nope'"):
        msgpackpp.unpackb(b"\x01", nope=1)
    for option in ("file_like", "read_size", "max_buffer_size"):
        with pytest.raises(TypeError, match="unexpected keyword argument"):
            msgpackpp.unpackb(b"\x01", **{option: None})
    with pytest.raises(TypeError, match="takes exactly 1 argument"):
        msgpackpp.unpackb()
    with pytest.raises(TypeError, match="takes exactly 1 argument"):
        msgpackpp.unpackb(b"\x01", b"\x02")


def test_compatible_mode_rejects_the_msgpackpp_bytes():
    for data in (b"\xd4\x3f\x80\x00\x00", b"\xd5" + b"\x00" * 16, b"\xd8\x00", b"\xd4", b"\xd5"):
        with pytest.raises(exceptions.FormatError):
            msgpackpp.unpackb(data, compatible_mode=True)
    # Outside compatible mode they are values.
    assert msgpackpp.unpackb(b"\xd4\x3f\x80\x00\x00\x40\x00\x00\x00") == 1 + 2j
    assert msgpackpp.unpackb(b"\xd8\x00") == ExtType(0, b"")


def test_option_checks():
    with pytest.raises(TypeError, match="object_hook must be a callable."):
        msgpackpp.unpackb(b"\x01", object_hook=5)
    with pytest.raises(TypeError, match="ext_hook must be a callable."):
        msgpackpp.unpackb(b"\x01", ext_hook=5)
    with pytest.raises(TypeError, match="object_pairs_hook and object_hook are mutually exclusive."):
        msgpackpp.unpackb(b"\x80", object_hook=lambda d: d, object_pairs_hook=lambda p: p)
    with pytest.raises(ValueError, match="timestamp must be 0..3"):
        msgpackpp.unpackb(b"\x01", timestamp=4)
    with pytest.raises(TypeError):
        msgpackpp.unpackb(b"\x01", timestamp="x")
    with pytest.raises(ValueError, match="must be non-negative"):
        msgpackpp.Unpacker(max_str_len=-1)
    with pytest.raises(ValueError, match="read_size should be less or equal to max_buffer_size"):
        msgpackpp.Unpacker(read_size=10, max_buffer_size=5)


def test_hooks_once_and_nested():
    calls = []

    def hook(obj):
        calls.append(1)
        return obj

    data = msgpackpp.packb([{"a": {"b": 1}}, {"c": 2}])
    assert msgpackpp.unpackb(data, object_hook=hook) == [{"a": {"b": 1}}, {"c": 2}]
    assert len(calls) == 3
    # A hook result is what goes into the parent, and is what a key is taken from.
    assert msgpackpp.unpackb(b"\x81\xa1a\x01", object_hook=lambda d: "k") == "k"
    assert msgpackpp.unpackb(b"\x81\x91\x01\x02", list_hook=lambda l: "k", strict_map_key=False) == {"k": 2}
    # Without a hook that helps, the list is what goes for the key.
    with pytest.raises(TypeError, match="unhashable type: 'list'"):
        msgpackpp.unpackb(b"\x81\x91\x01\x02", list_hook=lambda l: [1], strict_map_key=False)
    with pytest.raises(TypeError, match="unhashable type: 'list'"):
        msgpackpp.unpackb(b"\x81\x91\x01\x02", strict_map_key=False)
    with pytest.raises(ValueError, match="list is not allowed for map key"):
        msgpackpp.unpackb(b"\x81\x91\x01\x02")
    with pytest.raises(ValueError, match="dict is not allowed for map key"):
        msgpackpp.unpackb(b"\x81\x80\x01")
    # The strict check is on the key before the hook that takes the pairs.
    with pytest.raises(ValueError, match="list is not allowed for map key"):
        msgpackpp.unpackb(b"\x81\x91\x01\x02", object_pairs_hook=lambda p: p)
    assert msgpackpp.unpackb(b"\x81\x91\x01\x02", object_pairs_hook=lambda p: p, strict_map_key=False) == [([1], 2)]


def test_ext_hook_gets_every_ext_but_timestamps():
    data = b"\x93\xc7\x01\x07a" + b"\xd7\xff" + b"\x00" * 8 + b"\xc7\x04\x09abcd"
    seen = []
    result = msgpackpp.unpackb(data, ext_hook=lambda code, body: seen.append((code, body)) or "x", compatible_mode=True)
    assert result == ["x", Timestamp(0, 0), "x"]
    assert seen == [(7, b"a"), (9, b"abcd")]
    # Returning ExtType is how a hook passes a type on.
    assert msgpackpp.unpackb(b"\xc7\x01\x05a", ext_hook=msgpackpp.ExtType) == ExtType(5, b"a")
    assert msgpackpp.unpackb(b"\xc7\x01\x05a") == ExtType(5, b"a")
    assert msgpackpp.unpackb(b"\xc7\x03\x2aabc") == ExtType(42, b"abc")


def test_timestamps():
    seconds, nanoseconds = 1600000000, 123456789
    for kind, check in ((0, lambda v: v == Timestamp(seconds, nanoseconds)), (1, lambda v: v == seconds + nanoseconds / 1e9),
                        (2, lambda v: v == seconds * 10**9 + nanoseconds), (3, lambda v: v.year == 2020)):
        # timestamp 32, 64, and 96, the three layouts of MessagePack.
        for layout in (b"\xd6\xff\x5f\x5e\x10\x00", b"\xd7\xff\x1d\x6f\x34\x54\x5f\x5e\x10\x00", b"\xc7\x0c\xff" + b"\x07\x5b\xcd\x15" + b"\x00\x00\x00\x00\x5f\x5e\x10\x00"):
            ours = msgpackpp.unpackb(layout, timestamp=kind, compatible_mode=True)
            assert ours is not None
            if msgpack is not None:
                assert repr(ours) == repr(msgpack.unpackb(layout, timestamp=kind))
    assert msgpackpp.unpackb(b"\xd7\xff\x1d\x6f\x34\x54\x5f\x5e\x10\x00", timestamp=0, compatible_mode=True) == Timestamp(seconds, nanoseconds)
    # The layout of msgpack++ holds the same timestamp.
    packed = msgpackpp.packb(Timestamp(seconds, nanoseconds))
    assert msgpackpp.unpackb(packed) == Timestamp(seconds, nanoseconds)
    assert msgpackpp.unpackb(packed, timestamp=3).microsecond == 123456


# The errors.


def test_errors_and_their_types():
    with pytest.raises(exceptions.ExtraData, match="received extra data"):
        msgpackpp.unpackb(b"\x01\x02")
    with pytest.raises(ValueError, match="Unpack failed: incomplete input"):
        msgpackpp.unpackb(b"\x92\x01")
    with pytest.raises(exceptions.FormatError):
        msgpackpp.unpackb(b"\xc1")
    with pytest.raises(exceptions.StackError):
        msgpackpp.unpackb(b"\x91" * 1025 + b"\x01")
    with pytest.raises(ValueError, match="2 exceeds max_str_len\\(1\\)"):
        msgpackpp.unpackb(b"\xa2ab", max_str_len=1)
    with pytest.raises(ValueError, match="2 exceeds max_array_len\\(1\\)"):
        msgpackpp.unpackb(b"\x92\x01\x02", max_array_len=1)
    with pytest.raises(ValueError, match="1 exceeds max_map_len\\(0\\)"):
        msgpackpp.unpackb(b"\x81\xa1a\x01", max_map_len=0)
    with pytest.raises(ValueError, match="4 exceeds max_ext_len\\(1\\)"):
        msgpackpp.unpackb(b"\xc7\x04\x05xyzw", max_ext_len=1)
    with pytest.raises(UnicodeDecodeError):
        msgpackpp.unpackb(b"\xa2\xff\xfe")
    with pytest.raises(ZeroDivisionError):
        msgpackpp.unpackb(b"\x81\xa1a\x01", object_hook=lambda d: 1 / 0)
    with pytest.raises(KeyboardInterrupt):
        msgpackpp.unpackb(b"\x80", object_hook=lambda d: (_ for _ in ()).throw(KeyboardInterrupt()))


def test_unpack_from_a_file():
    import io

    data = msgpackpp.packb({"a": [1, 2]}) + b""
    assert msgpackpp.unpack(io.BytesIO(data)) == {"a": [1, 2]}
    with pytest.raises(exceptions.ExtraData):
        msgpackpp.unpack(io.BytesIO(b"\x01\x02"))
    with pytest.raises(ValueError, match="incomplete input"):
        msgpackpp.unpack(io.BytesIO(b"\x92\x01"))
    with pytest.raises(AttributeError):
        msgpackpp.unpack(5)

    class Reads:
        def __init__(self):
            self.calls = 0

        def read(self, size=-1):
            self.calls += 1
            return [b"\x01", b""][self.calls - 1]

    assert msgpackpp.unpack(Reads()) == 1
