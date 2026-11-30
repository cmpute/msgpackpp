"""`ExtType`, `Timestamp`, the exceptions, and the submodules."""

import datetime
import os

import pytest

import msgpackpp
from msgpackpp import ExtType, Timestamp
from msgpackpp import exceptions
from msgpackpp.ext import ExtType as ExtTypeFromExt, Timestamp as TimestampFromExt


def test_module_layout():
    assert msgpackpp.version == (0, 1, 0)
    assert msgpackpp.__version__ == "0.1.0"
    # The build with the limited API goes by `abi3` (`msgpackpp.pyd` on
    # Windows), the one with the whole API by the version of its interpreter.
    name = os.path.basename(msgpackpp.__file__)
    assert msgpackpp._full_api == (not (name.endswith(".abi3.so") or name == "msgpackpp.pyd"))
    for name in ("packb", "pack", "dumps", "dump", "unpackb", "unpack", "loads", "load", "Packer", "Unpacker", "ExtType", "Timestamp"):
        assert hasattr(msgpackpp, name)
    assert ExtTypeFromExt is ExtType and TimestampFromExt is Timestamp
    assert "msgpackpp.ext" in __import__("sys").modules
    assert "msgpackpp.exceptions" in __import__("sys").modules


def test_exception_hierarchy():
    assert issubclass(exceptions.UnpackException, Exception)
    assert issubclass(exceptions.BufferFull, exceptions.UnpackException)
    assert issubclass(exceptions.OutOfData, exceptions.UnpackException)
    assert issubclass(exceptions.FormatError, ValueError) and issubclass(exceptions.FormatError, exceptions.UnpackException)
    assert issubclass(exceptions.StackError, ValueError) and issubclass(exceptions.StackError, exceptions.UnpackException)
    assert issubclass(exceptions.ExtraData, ValueError)
    assert not issubclass(exceptions.ExtraData, exceptions.UnpackException)
    # The names that msgpack gives the builtins.
    assert exceptions.PackException is Exception
    assert exceptions.PackValueError is ValueError
    assert exceptions.PackOverflowError is OverflowError
    assert exceptions.UnpackValueError is ValueError
    for name in ("PackException", "PackValueError", "PackOverflowError", "UnpackValueError"):
        assert getattr(msgpackpp, name) is getattr(exceptions, name)
    for name in ("UnpackException", "BufferFull", "OutOfData", "FormatError", "StackError", "ExtraData"):
        assert getattr(msgpackpp, name) is getattr(exceptions, name)


def test_ext_type():
    ext = ExtType(5, b"xy")
    assert (ext.code, ext.data) == (5, b"xy")
    assert repr(ext) == "ExtType(code=5, data=b'xy')"
    assert ext == ExtType(5, b"xy") and ext != ExtType(5, b"x") and ext != ExtType(6, b"xy") and ext != "xy"
    assert hash(ext) == hash(ExtType(5, b"xy"))
    assert len({ExtType(5, b"xy"), ExtType(5, b"xy"), ExtType(6, b"xy")}) == 2
    assert msgpackpp.unpackb(msgpackpp.packb(ext)) == ext
    assert msgpackpp.unpackb(msgpackpp.packb([ext])) == [ext]
    # -1 is the timestamp, which decodes as one; every other code is opaque.
    for code in (-128, -7, 0, 127):
        assert msgpackpp.unpackb(msgpackpp.packb(ExtType(code, b""))) == ExtType(code, b"")
    with pytest.raises(TypeError, match="code must be int"):
        ExtType("a", b"")
    with pytest.raises(ValueError, match="code must be -128~127"):
        ExtType(128, b"")
    with pytest.raises(ValueError, match="code must be -128~127"):
        ExtType(-129, b"")
    with pytest.raises(TypeError, match="data must be bytes"):
        ExtType(1, "x")
    ext.code = 7
    ext.data = b"z"
    assert (ext.code, ext.data) == (7, b"z")
    with pytest.raises(ValueError, match="code must be -128~127"):
        ext.code = 200
    with pytest.raises(TypeError, match="data must be bytes"):
        ext.data = "z"
    with pytest.raises(AttributeError):
        ext.nope = 1


def test_ext_type_passes_unknown_types_through():
    # The msgpack++ types that have no Python value go out and come back as they are.
    for code, data in ((-7, b"q"), (-8, b""), (42, b"abc")):
        assert msgpackpp.unpackb(msgpackpp.packb(ExtType(code, data))) == ExtType(code, data)


def test_timestamp():
    stamp = Timestamp(1600000000, 123456789)
    assert (stamp.seconds, stamp.nanoseconds) == (1600000000, 123456789)
    assert repr(stamp) == "Timestamp(seconds=1600000000, nanoseconds=123456789)"
    assert stamp == Timestamp(1600000000, 123456789) and stamp != Timestamp(1600000000, 0)
    assert hash(stamp) == hash(Timestamp(1600000000, 123456789))
    assert stamp.to_bytes() == b"\x1d\x6f\x34\x54\x5f\x5e\x10\x00"
    assert Timestamp.from_bytes(stamp.to_bytes()) == stamp
    assert stamp.to_unix() == 1600000000.1234567
    assert stamp.to_unix_nano() == 1600000000123456789
    assert stamp.to_datetime() == datetime.datetime(2020, 9, 13, 12, 26, 40, 123456, tzinfo=datetime.timezone.utc)
    assert Timestamp.from_unix(5) == Timestamp(5, 0)
    assert Timestamp.from_unix(1.5) == Timestamp(1, 500000000)
    assert Timestamp.from_unix_nano(1600000000123456789) == stamp
    # A datetime holds microseconds, so the last three digits are lost.
    assert Timestamp.from_datetime(stamp.to_datetime()) == Timestamp(1600000000, 123456000)
    assert Timestamp.from_datetime(datetime.datetime(1970, 1, 2)) == Timestamp(86400, 0)
    assert Timestamp(-1, 999999999).to_datetime() == datetime.datetime(1969, 12, 31, 23, 59, 59, 999999, tzinfo=datetime.timezone.utc)
    assert Timestamp(0, 0).to_bytes() == b"\x00\x00\x00\x00"
    # A day timestamp reads back into the instant of its midnight.
    assert Timestamp.from_bytes(b"\x00\x00") == Timestamp(0, 0)
    assert Timestamp.from_bytes(b"\x47\x56") == Timestamp(18262 * 86400, 0)
    for args in ((0, 10**9), ("s", 0), (0, -1)):
        with pytest.raises((TypeError, ValueError)):
            Timestamp(*args)
    stamp.seconds = 1
    stamp.nanoseconds = 2
    assert (stamp.seconds, stamp.nanoseconds) == (1, 2)


def test_timestamp_round_trips_in_both_layouts():
    for seconds, nanoseconds in ((0, 0), (1600000000, 123456789), (2**33, 7), (-1, 999999999), (2**34 - 1, 0)):
        stamp = Timestamp(seconds, nanoseconds)
        assert msgpackpp.unpackb(msgpackpp.packb(stamp)) == stamp
        assert msgpackpp.unpackb(msgpackpp.packb(stamp, compatible_mode=True), compatible_mode=True) == stamp
