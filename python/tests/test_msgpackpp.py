"""What msgpack++ adds to MessagePack: the big ints, the arbitrary-precision
numbers, complex numbers, typed arrays, packed messages, the `compact` and
`compatible_mode` options, and `datetime`."""

import array
import ctypes
import datetime
import decimal
import fractions
import struct
import zlib

import pytest

import msgpackpp
from msgpackpp import ExtType, Packer, Timestamp

pack, unpack = msgpackpp.packb, msgpackpp.unpackb


# Ints beyond 64 bits.


@pytest.mark.parametrize("value", [2**64, -(2**64), 2**127 - 1, -2**127, 10**60 + 1, -(10**60), 2**1000 + 7])
def test_big_ints(value):
    assert unpack(pack(value)) == value
    assert unpack(pack([value, -value])) == [value, -value]


def test_big_int_formats():
    assert pack(2**64) == b"\xd8\x9e\x01" + b"\x00" * 8
    assert pack(-(2**64)) == b"\xd8\x9d\x01" + b"\x00" * 8
    assert pack(10**60) == b"\xc7\x19\xfe" + (10**60).to_bytes(25, "big")
    assert unpack(b"\xd8\x9e\x01" + b"\x00" * 8) == 2**64
    assert unpack(b"\xc7\x08\xfe" + b"\x00" * 7 + b"\x01") == 1
    with pytest.raises(OverflowError, match="Integer value out of range"):
        pack(2**64, compatible_mode=True)


def test_compact_ints():
    assert pack(2**64, compact=True) == b"\xd8\x9e\x01" + b"\x00" * 8
    assert pack(300, compact=True) == b"\xcd\x01\x2c"
    # What is smaller as ap_float than as float64 goes out as ap_float.
    assert pack(1.5, compact=True) == b"\xd8\x2c\x3f\x03"
    assert pack(3.141592653589793, compact=True) == b"\xcb@\t!\xfbTD-\x18"
    with pytest.raises(OverflowError):
        pack(2**64, compatible_mode=True, compact=True)


# Decimal and Fraction.


@pytest.mark.parametrize("text", ["1.50", "-2.005", "0.00", "0", "-0", "1", "123456789012345678901234567890.12345", "1E-50", "1E+100", "-7E+3", "0.000"])
def test_decimal_is_exact(text):
    value = decimal.Decimal(text)
    assert unpack(pack(value)) == value
    assert repr(unpack(pack(value))) == repr(value)


def test_decimal_bytes():
    # 150 * 10^-2: the sign and the exponent of six bits, then the mantissa.
    assert pack(decimal.Decimal("1.50")) == b"\xd8\x2b\x3e\x96"
    assert pack(decimal.Decimal("-2.005")) == b"\xd8\x3b\xbd\x07\xd5"
    assert unpack(b"\xc7\x05\xfb\x41\xfe\x00\x00\x96") == decimal.Decimal("1.50")
    assert unpack(b"\xc7\x03\xfb\x41\xce\x01") == decimal.Decimal("1E-50")
    assert unpack(b"\xc7\x02\xfc\x3f\x03") == fractions.Fraction(3, 2)
    assert unpack(b"\xc7\x02\xfc\xbe\x05") == fractions.Fraction(-5, 4)
    # An exponent field that is no byte or more than eight bytes long.
    for data in (b"\xc7\x02\xfb\x40\x00", b"\xc7\x02\xfb\x49\x00", b"\xc7\x02\xfc\x40\x00", b"\xc7\x02\xfc\x48\x00"):
        with pytest.raises(ValueError, match="Invalid ap_"):
            unpack(data)


def test_decimal_details():
    assert type(unpack(pack(decimal.Decimal("1.5")))) is decimal.Decimal
    assert unpack(pack(decimal.Decimal("1.50"), compact=True)) == decimal.Decimal("1.5")
    assert unpack(pack(decimal.Decimal("1E+100"), compact=True)) == decimal.Decimal("1E+100")
    for text, expected in (("NaN", b"\xcb\x7f\xf8\x00\x00\x00\x00\x00\x00"), ("sNaN", b"\xcb\x7f\xf8\x00\x00\x00\x00\x00\x00"),
                           ("Infinity", b"\xcb\x7f\xf0\x00\x00\x00\x00\x00\x00"), ("-Infinity", b"\xcb\xff\xf0\x00\x00\x00\x00\x00\x00")):
        assert pack(decimal.Decimal(text)) == expected
    import math

    assert math.isnan(unpack(pack(decimal.Decimal("-NaN"))))
    assert unpack(pack(decimal.Decimal("-Infinity"))) == -float("inf")
    huge = decimal.Decimal("7" + "0" * 5000 + ".5")
    assert unpack(pack(huge)) == huge


@pytest.mark.parametrize("value", [fractions.Fraction(3, 2), fractions.Fraction(-5, 4), fractions.Fraction(1), fractions.Fraction(0),
                                   fractions.Fraction(256), fractions.Fraction(2**70 + 1, 2**10), fractions.Fraction(1, 2**1000), fractions.Fraction(10**400 + 1, 8)])
def test_fraction_is_exact(value):
    assert unpack(pack(value)) == value
    assert type(unpack(pack(value))) is fractions.Fraction


def test_fraction_details():
    # The mantissa is odd: 256 is 1 * 2^8.
    assert pack(fractions.Fraction(256)) == b"\xd8\x2c\x08\x01"
    assert pack(fractions.Fraction(4)) == b"\xd8\x2c\x02\x01"
    assert pack(fractions.Fraction(0)) == b"\xd8\x1c\x00"
    with pytest.raises(TypeError, match="the denominator must be a power of two"):
        pack(fractions.Fraction(1, 3))
    with pytest.raises(TypeError, match="the denominator must be a power of two"):
        pack(fractions.Fraction(5, 6))
    assert pack(1.5) == b"\xcb?\xf8\x00\x00\x00\x00\x00\x00"


# Complex numbers.


def test_complex():
    assert pack(1 + 2j) == b"\xd5\x3f\xf0\x00\x00\x00\x00\x00\x00@\x00\x00\x00\x00\x00\x00\x00"
    assert pack(1 + 2j, compact=True) == b"\xd4?\x80\x00\x00@\x00\x00\x00"
    for value in (1 + 2j, -1.5 - 0.25j, 0j, complex(float("inf"), float("-inf")), complex(3.141592653589793, 0)):
        assert unpack(pack(value)) == value
    assert unpack(pack(complex(float("nan"), 1), compact=True)) != unpack(pack(complex(float("nan"), 1), compact=True))
    assert unpack(b"\xd4\x3f\x80\x00\x00\x40\x00\x00\x00") == 1 + 2j


# Typed arrays.


def test_typed_array_round_trips():
    for typecode, values in (("b", [-1, 2]), ("B", [0, 255]), ("h", [-300, 300]), ("H", [65535]), ("i", [-(2**31), 2**31 - 1]),
                             ("I", [2**32 - 1]), ("q", [-(2**63), 2**63 - 1]), ("Q", [2**64 - 1]), ("l", [5]), ("f", [1.5, -2.5]), ("d", [1.5])):
        values = array.array(typecode, values)
        assert unpack(pack(values)) == list(values)
        assert unpack(pack(values), use_array=True) == values


def test_typed_array_bytes():
    data = struct.pack("<3i", 1, -2, 3)
    assert pack(array.array("i", [1, -2, 3])) == b"\xc7\x0e\xf5\x68\x03" + data
    # The flag: sint, 32 bits, little-endian; then the dimension; then the elements.
    assert unpack(b"\xc7\x0e\xf5\x60\x03" + struct.pack(">3i", 1, -2, 3)) == [1, -2, 3]
    assert unpack(b"\xc7\x05\xf5\x00\x03abc") == [97, 98, 99]
    assert pack(array.array("d", [])) == b"\xc7\x02\xf5\xa8\x00"
    assert unpack(pack(array.array("B", [1, 2])), use_array=True) == array.array("B", [1, 2])


def test_typed_array_shapes():
    def view(values, shape):
        return memoryview(array.array("i", values)).cast("B").cast("i", shape=shape)

    cells = struct.pack(">4i", 1, 2, 3, 4)
    assert unpack(pack(view([1, 2, 3, 4], [2, 2]))) == [[1, 2], [3, 4]]
    assert unpack(pack(view([1, 2, 3], [3, 1]))) == [[1], [2], [3]]
    assert unpack(pack(view([1, 2, 3, 4], [2, 1, 2]))) == [[[1, 2]], [[3, 4]]]
    assert unpack(pack(view([1, 2, 3, 4], [1, 1, 2, 2]))) == [[[[1, 2], [3, 4]]]]
    assert unpack(pack(view([1, 2, 3, 4], [2, 2])), use_array=True) == [array.array("i", [1, 2]), array.array("i", [3, 4])]
    # On the wire: the codes -12, -13, and -14, and the column-major flag.
    assert unpack(b"\xc7\x13\xf4\x60\x02\x02" + cells) == [[1, 2], [3, 4]]
    assert unpack(b"\xc7\x13\xf4\x64\x02\x02" + cells) == [[1, 3], [2, 4]]
    assert unpack(b"\xc7\x19\xf4\x62" + struct.pack(">2I", 2, 2) + cells) == [[1, 2], [3, 4]]
    assert unpack(b"\xc7\x15\xf2\x60\x03\x02\x01\x02" + cells) == [[[1, 2]], [[3, 4]]]
    assert unpack(b"\xc7\x03\xf5\x08\x08\x05") == [True, False, True, False, False, False, False, False]
    assert unpack(b"\xc7\x03\xf5\x08\x08\x05", use_array=True) == [True, False, True, False, False, False, False, False]
    assert unpack(b"\xc7\x06\xf5\x98\x01" + struct.pack("<f", 1.5)) == [1.5]
    assert unpack(b"\xc7\x12\xf5\xe0\x01" + struct.pack(">2d", 1, 2)) == [(1 + 2j)]
    # Short data, and dimensions that do not count the elements.
    for data in (b"\xc7\x03\xf5\x60\x03\x00", b"\xc7\x03\xf5\x70\x01\x00",
                 b"\xc7\x13\xf4\x60" + struct.pack(">2I", 2, 2) + cells, b"\xc7\x0b\xf4\x60\x02\x02" + cells[:8]):
        with pytest.raises(ValueError, match="Invalid typed array"):
            unpack(data)
    # A dimension of zero is an empty array.
    assert unpack(b"\xc7\x02\xf5\x60\x00") == []
    assert unpack(b"\xc7\x06\xf5\x98\x01" + struct.pack("<f", 1.5)) == [1.5]
    assert unpack(b"\xc7\x12\xf5\xe0\x01" + struct.pack(">2d", 1, 2)) == [(1 + 2j)]


def test_typed_array_sources():
    values = array.array("i", [1, 2, 3])
    assert unpack(pack(memoryview(values))) == [1, 2, 3]
    assert pack(memoryview(b"abc")) == b"\xc4\x03abc"
    assert pack(bytearray(b"ab")) == b"\xc4\x02ab"
    assert unpack(pack({"a": array.array("d", [1.5]), "b": [array.array("B", [9])]})) == {"a": [1.5], "b": [[9]]}
    assert unpack(pack((ctypes.c_int * 2)(7, 8))) == [7, 8]
    with pytest.raises(TypeError, match="can not serialize"):
        pack((ctypes.c_char * 2)(b"a", b"b"))
    with pytest.raises(TypeError, match="can not serialize 'memoryview' object"):
        pack(memoryview(values)[::2])
    assert pack(memoryview(values)[::2], default=list) == pack([1, 3])
    # The name of the type differs per platform: c_int is c_long on Windows.
    with pytest.raises(TypeError, match="can not serialize 'ctypes.c_(int|long)' object"):
        pack(ctypes.c_int(3))
    with pytest.raises(TypeError, match="can not serialize 'array.array' object"):
        pack(values, strict_types=True)
    with pytest.raises(TypeError, match="can not serialize 'array.array' object"):
        pack(values, compatible_mode=True)
    assert pack(memoryview(b"ab"), compatible_mode=True) == b"\xc4\x02ab"


# Datetimes.


def test_datetime_option():
    utc = datetime.timezone.utc
    moment = datetime.datetime(2020, 9, 13, 12, 26, 40, 123456, tzinfo=utc)
    assert pack(moment, datetime=True) == pack(Timestamp(1600000000, 123456000))
    assert pack(moment, datetime=True, compatible_mode=True) == pack(Timestamp(1600000000, 123456000), compatible_mode=True)
    assert unpack(pack(moment, datetime=True), timestamp=3) == moment
    east = datetime.datetime(2020, 9, 13, 20, 26, 40, tzinfo=datetime.timezone(datetime.timedelta(hours=8)))
    assert unpack(pack(east, datetime=True), timestamp=3) == east
    assert unpack(pack(east, datetime=True), timestamp=3).tzinfo == datetime.timezone.utc
    west = datetime.timezone(datetime.timedelta(minutes=-330))
    local = datetime.datetime(2020, 9, 13, 12, 26, 40, tzinfo=west)
    assert unpack(pack(local, datetime=True), timestamp=3) == local
    last = datetime.datetime(9999, 12, 31, 23, 59, 59, 999999, tzinfo=utc)
    assert unpack(pack(last, datetime=True), timestamp=3) == last
    old = datetime.datetime(1960, 1, 1, tzinfo=utc)
    assert unpack(pack(old, datetime=True), timestamp=3) == old
    with pytest.raises(TypeError, match="can not serialize 'datetime.datetime' object"):
        pack(moment)
    with pytest.raises(ValueError, match="tzinfo=None"):
        pack(datetime.datetime(2020, 1, 1), datetime=True)
    for value in (datetime.time(1), datetime.timedelta(1)):
        with pytest.raises(TypeError, match="can not serialize 'datetime."):
            pack(value, datetime=True)


def test_date_option():
    utc = datetime.timezone.utc
    day = datetime.date(2020, 9, 13)
    days = (day - datetime.date(1970, 1, 1)).days
    # A date is a timestamp of whole days, in the 16-bit format, and comes
    # back as a date; without the option it is not a timestamp at all.
    assert pack(day, datetime=True) == b"\xd8\x2f" + days.to_bytes(2, "big")
    assert pack(day, datetime=True, compatible_mode=True) == b"\xc7\x02\xff" + days.to_bytes(2, "big")
    back = unpack(pack(day, datetime=True), timestamp=3)
    assert back == day and type(back) is datetime.date
    assert unpack(pack(day, datetime=True)) == Timestamp(days * 86400, 0)
    assert Packer(datetime=True, default=lambda o: "d").pack(day) == pack(day, datetime=True)
    assert Packer(default=lambda o: "d").pack(day) == b"\xa1d"
    with pytest.raises(TypeError, match="can not serialize 'datetime.date' object"):
        pack(day)
    # The bounds of the 16-bit format: its first and last day, and the days
    # of the years outside it, which take the 96-bit format.
    assert pack(datetime.date(1970, 1, 1), datetime=True) == b"\xd8\x2f\x00\x00"
    assert pack(datetime.date(2149, 6, 6), datetime=True) == b"\xd8\x2f\xff\xff"
    edge = datetime.date(2149, 6, 7)
    assert pack(edge, datetime=True) == b"\xd8\xcf\x00\x00\x00\x00" + (65536 * 86400).to_bytes(8, "big")
    # A day of the years outside the 16-bit format rides the 96-bit one, and
    # a 96-bit timestamp is an instant, so it comes back as the aware UTC
    # datetime of its midnight, not as a date.
    assert unpack(pack(edge, datetime=True), timestamp=3) == datetime.datetime(2149, 6, 7, tzinfo=utc)
    early = datetime.date(1969, 12, 31)
    assert pack(early, datetime=True) == b"\xd8\xcf\x00\x00\x00\x00" + (-86400).to_bytes(8, "big", signed=True)
    assert unpack(pack(early, datetime=True), timestamp=3) == datetime.datetime(1969, 12, 31, tzinfo=utc)


# Packed and deflated messages.


def test_packed_and_deflated_messages():
    inner = pack({"k": [1, 2, 3]})
    assert unpack(pack(ExtType(-9, inner))) == {"k": [1, 2, 3]}
    assert unpack(pack(ExtType(-9, pack(ExtType(-9, inner))))) == {"k": [1, 2, 3]}
    compressor = zlib.compressobj(9, zlib.DEFLATED, -15)
    deflated = compressor.compress(inner) + compressor.flush()
    assert unpack(pack(ExtType(-10, deflated))) == {"k": [1, 2, 3]}
    with pytest.raises(ValueError, match="Invalid deflated_msg"):
        unpack(pack(ExtType(-10, b"\xff\xff")))
    # The hook sees them too, and can keep them as they are.
    seen = []
    assert unpack(pack(ExtType(-9, inner)), ext_hook=lambda code, body: seen.append(code) or ExtType(code, body)) == ExtType(-9, inner)
    assert seen == [-9]
    with pytest.raises(TypeError, match="vanilla MessagePack"):
        pack(ExtType(-9, inner), compatible_mode=True)
    deep = pack(ExtType(-9, pack(1)))
    for _ in range(70):
        deep = pack(ExtType(-9, deep))
    with pytest.raises(ValueError, match="nested too deeply"):
        unpack(deep)


def test_packed_messages_depth_of_hooks():
    # The nesting of packed messages is bounded whatever the hooks do.
    inner = pack(1)
    for _ in range(64):
        inner = pack(ExtType(-9, inner))
    assert unpack(inner) == 1


# Compatible mode.


def test_compatible_mode_is_vanilla_output():
    document = {"a": [1, "two", 3.5, b"bytes", None, True], "t": Timestamp(1600000000, 0), "e": ExtType(5, b"x" * 20)}
    data = pack(document, compatible_mode=True)
    assert unpack(data, compatible_mode=True) == document
    try:
        import msgpack
    except ImportError:
        pytest.skip("the msgpack module is not installed")
    theirs = {"a": [1, "two", 3.5, b"bytes", None, True], "t": msgpack.Timestamp(1600000000, 0), "e": msgpack.ExtType(5, b"x" * 20)}
    assert repr(msgpack.unpackb(data)) == repr(msgpack.unpackb(msgpack.packb(theirs)))
    for value, error in ((1 + 1j, TypeError), (decimal.Decimal("1.5"), TypeError), (fractions.Fraction(1, 2), TypeError),
                         (array.array("i", [1]), TypeError), (ExtType(-7, b""), TypeError), (2**70, OverflowError)):
        with pytest.raises(error):
            pack(value, compatible_mode=True)
    import math

    assert math.isnan(unpack(pack(decimal.Decimal("NaN"), compatible_mode=True)))
    # Outside compatible mode, the same bytes are msgpack++ formats.
    assert unpack(b"\xd4\x3f\x80\x00\x00\x40\x00\x00\x00") == 1 + 2j
    assert unpack(b"\xd8\x25xy") == ExtType(5, b"xy")


def test_hook_results_and_official_types():
    # What a hook returns is the value, for the official types as well.
    hook = lambda code, body: ("ext", code)  # noqa: E731
    assert unpack(pack(2**70), ext_hook=hook) == ("ext", -2)
    assert unpack(pack(fractions.Fraction(3, 2)), ext_hook=hook) == ("ext", -4)
    assert unpack(pack(decimal.Decimal("1.5")), ext_hook=hook) == ("ext", -5)
    assert unpack(pack(array.array("i", [1])), ext_hook=hook) == ("ext", -11)
    assert unpack(pack(Timestamp(1, 2)), ext_hook=hook) == Timestamp(1, 2)
