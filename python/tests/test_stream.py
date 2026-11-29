"""The streaming `Unpacker`: input in pieces, files, the header readers,
the errors, and the limits."""

import io

import pytest

import msgpackpp
from msgpackpp import ExtType, Packer, Timestamp, Unpacker
from msgpackpp import exceptions

pack = msgpackpp.packb


def drain(unpacker):
    return list(unpacker)


class Chunks:
    """A file whose `read` hands out the given pieces, then nothing."""

    def __init__(self, *pieces):
        self.pieces = list(pieces)
        self.calls = 0

    def read(self, size=-1):
        self.calls += 1
        return self.pieces.pop(0) if self.pieces else b""


class Raw(io.RawIOBase):
    """A file on the raw interface, which reads in small pieces."""

    def __init__(self, data, piece=3):
        self.data = bytearray(data)
        self.piece = piece

    def readable(self):
        return True

    def readinto(self, buffer):
        count = min(len(buffer), self.piece, len(self.data))
        buffer[:count] = self.data[:count]
        del self.data[:count]
        return count


# Input in pieces


def test_feed_and_iterate():
    unpacker = Unpacker()
    with pytest.raises(TypeError, match="a bytes-like object is required, not 'str'"):
        unpacker.feed("ab")
    unpacker.feed(pack([1, "two", {"three": 3}]) + pack(4))
    assert drain(unpacker) == [[1, "two", {"three": 3}], 4]
    assert drain(unpacker) == []
    with pytest.raises(exceptions.OutOfData, match="No more data to unpack."):
        unpacker.unpack()
    assert unpacker.tell() == 0 or unpacker.tell() > 0
    unpacker.feed(pack(5))
    assert unpacker.unpack() == 5
    assert drain(unpacker) == []


def test_byte_by_byte():
    unpacker = Unpacker()
    document = pack({"a": [1, 2], "b": (None, True, 1.5)}) + pack(b"x") + pack("y")
    values, positions = [], []
    for index, byte in enumerate(document):
        unpacker.feed(bytes([byte]))
        values.extend(unpacker)
        positions.append(unpacker.tell())
    assert values == [{"a": [1, 2], "b": [None, True, 1.5]}, b"x", "y"]
    assert positions == list(range(1, len(document) + 1))
    with pytest.raises(StopIteration, match="No more data to unpack."):
        next(unpacker)
    with pytest.raises(StopIteration):
        next(iter(unpacker))


def test_resumes_inside_values():
    unpacker = Unpacker()
    unpacker.feed(b"\x93\x01\x02")
    with pytest.raises(exceptions.OutOfData):
        unpacker.unpack()
    assert unpacker.tell() == 3
    unpacker.feed(b"\x03\x2a")
    assert unpacker.unpack() == [1, 2, 3]
    assert unpacker.unpack() == 42
    # A str, a bin, and an ext that come in pieces.
    for data, expected in ((b"\xa5abcde", "abcde"), (b"\xc4\x04abcd", b"abcd"), (b"\xc7\x02\x05ab", ExtType(5, b"ab"))):
        unpacker.feed(data[:2])
        with pytest.raises(exceptions.OutOfData):
            unpacker.unpack()
        unpacker.feed(data[2:])
        assert unpacker.unpack() == expected
    # A map that waits for its second entry.
    unpacker.feed(b"\x82\xa1a\x01\xa1b")
    with pytest.raises(exceptions.OutOfData):
        unpacker.unpack()
    unpacker.feed(b"\x02")
    assert unpacker.unpack() == {"a": 1, "b": 2}
    # A str as the last element of a list.
    unpacker.feed(b"\x92\x01\xa3ab")
    with pytest.raises(exceptions.OutOfData):
        unpacker.unpack()
    unpacker.feed(b"c")
    assert unpacker.unpack() == [1, "abc"]


def test_methods_do_not_switch_inside_a_value():
    unpacker = Unpacker()
    unpacker.feed(b"\x92\x01")
    with pytest.raises(exceptions.OutOfData):
        unpacker.unpack()
    for method in (unpacker.skip, unpacker.read_array_header, unpacker.read_map_header, lambda: unpacker.read_bytes(1)):
        with pytest.raises(ValueError, match="Cannot switch unpacking methods while an object is incomplete"):
            method()
    with pytest.raises(exceptions.OutOfData):
        unpacker.unpack()
    unpacker.feed(b"\x02")
    assert unpacker.unpack() == [1, 2]
    # The same goes for a skip that waits.
    unpacker.feed(b"\x92\x01")
    with pytest.raises(exceptions.OutOfData):
        unpacker.skip()
    with pytest.raises(ValueError, match="Cannot switch unpacking methods"):
        unpacker.unpack()
    unpacker.feed(b"\x02")
    unpacker.skip()
    with pytest.raises(exceptions.OutOfData):
        unpacker.unpack()


def test_skip_and_headers():
    unpacker = Unpacker()
    unpacker.feed(pack({"k": [1, "ab", [2, 3]], "j": 5}) + pack([7, 8]) + b"\x01\x02\x03")
    out = [unpacker.read_map_header(), unpacker.unpack(), unpacker.read_array_header(), unpacker.unpack()]
    unpacker.skip()
    out += [unpacker.unpack(), unpacker.unpack()]
    unpacker.skip()
    out += [unpacker.read_array_header(), unpacker.unpack(), unpacker.unpack(), unpacker.read_bytes(3), unpacker.read_bytes(0)]
    assert out == [2, "k", 3, 1, [2, 3], "j", 2, 7, 8, b"\x01\x02\x03", b""]
    with pytest.raises(exceptions.OutOfData):
        unpacker.unpack()


def test_skipping_a_key_keeps_its_value():
    # As in msgpack, a skip reads one value; the value of a key is its own.
    unpacker = Unpacker()
    unpacker.feed(pack({"a": 1, "b": 2}) + pack("after"))
    assert unpacker.read_map_header() == 2
    assert unpacker.unpack() == "a"
    unpacker.skip()
    assert unpacker.unpack() == "b"
    unpacker.skip()
    assert unpacker.unpack() == "after"


def test_header_readers_at_their_end():
    unpacker = Unpacker()
    unpacker.feed(pack([1, 2, 3]) + pack(9))
    assert unpacker.read_array_header() == 3
    assert [unpacker.unpack() for _ in range(3)] == [1, 2, 3]
    assert unpacker.unpack() == 9
    with pytest.raises(exceptions.OutOfData):
        unpacker.read_array_header()
    # A reader that reads fewer values than the header says goes on with the next value.
    unpacker = Unpacker()
    unpacker.feed(pack([[1], 2]) + pack(3))
    assert unpacker.read_array_header() == 2
    assert unpacker.read_array_header() == 1
    assert [unpacker.unpack(), unpacker.unpack(), unpacker.unpack()] == [1, 2, 3]
    # Headers and keys through a reader are not under strict_map_key.
    unpacker = Unpacker()
    unpacker.feed(pack({1: [2]}))
    assert unpacker.read_map_header() == 1
    assert unpacker.unpack() == 1
    assert unpacker.unpack() == [2]
    unpacker = Unpacker()
    unpacker.feed(b"\x01")
    with pytest.raises(ValueError, match="Unexpected type header on stream"):
        unpacker.read_array_header()


def test_read_bytes():
    unpacker = Unpacker()
    unpacker.feed(b"\x01\x02")
    # Fewer bytes than asked for are what there is.
    assert unpacker.read_bytes(3) == b"\x01\x02"
    assert unpacker.read_bytes(0) == b""
    with pytest.raises(ValueError, match="must be non-negative"):
        unpacker.read_bytes(-1)
    with pytest.raises(TypeError, match="an integer is required"):
        unpacker.read_bytes("x")
    # Across pieces of input, and straight from a file.
    unpacker = Unpacker()
    unpacker.feed(b"\x01\x02")
    unpacker.feed(b"\x03\x04")
    assert unpacker.read_bytes(3) == b"\x01\x02\x03"
    assert unpacker.read_bytes(3) == b"\x04"
    file = Unpacker(io.BytesIO(b"\x01\x02\x03"))
    assert file.read_bytes(2) == b"\x01\x02"
    assert file.read_bytes(5) == b"\x03"


# Files


def test_files():
    data = pack([1, "a" * 40, {"k": b"x" * 300}]) + pack(7)
    assert drain(Unpacker(io.BytesIO(data))) == [[1, "a" * 40, {"k": b"x" * 300}], 7]
    chunks = Chunks(data[:5], data[5:50], data[50:])
    assert (drain(Unpacker(chunks)), chunks.calls) == ([[1, "a" * 40, {"k": b"x" * 300}], 7], 4)
    assert drain(Unpacker(Raw(data), read_size=4)) == [[1, "a" * 40, {"k": b"x" * 300}], 7]
    # An empty read ends the file, for good.
    chunks = Chunks(data[:5], b"", data[5:])
    assert drain(Unpacker(chunks)) == []
    with pytest.raises(exceptions.OutOfData, match="No more data to unpack."):
        Unpacker(Chunks(data[:10])).unpack()
    assert drain(Unpacker(Chunks(data[:10]))) == []
    # The rest of what is asked for comes from the file directly.
    unpacker = Unpacker(Chunks(b"\x92\x01", b"\x02"))
    assert unpacker.unpack() == [1, 2]
    assert unpacker.tell() == 3


def test_file_errors():
    with pytest.raises(AssertionError, match="not be able to use with `file_like`"):
        Unpacker(io.BytesIO(b"\x01")).feed(b"\x02")
    with pytest.raises(TypeError, match="expected bytes, str found"):
        drain(Unpacker(Chunks("ab")))
    with pytest.raises(TypeError, match="expected bytes, memoryview found"):
        drain(Unpacker(Chunks(memoryview(b"\x01"))))
    assert drain(Unpacker(Chunks(None))) == []
    with pytest.raises(AttributeError):
        Unpacker(5)

    class NoRead:
        read = 5

    with pytest.raises(TypeError, match="must be a callable"):
        Unpacker(NoRead())
    with pytest.raises(TypeError, match="expected bytes, bytearray found"):
        drain(Unpacker(Chunks(bytearray(b"\x01"))))


def test_unpack_reads_the_whole_file():
    assert msgpackpp.unpack(io.BytesIO(b"\x01")) == 1
    assert msgpackpp.load(io.BytesIO(b"\x03")) == 3
    with pytest.raises(exceptions.ExtraData):
        msgpackpp.unpack(io.BytesIO(b"\x01\x02"))
    with pytest.raises(ValueError, match="incomplete input"):
        msgpackpp.unpack(io.BytesIO(b"\x92\x01"))
    with pytest.raises(ValueError, match="incomplete input"):
        msgpackpp.unpack(io.BytesIO(b""))
    with pytest.raises(TypeError, match="a bytes-like object is required, not 'str'"):
        msgpackpp.unpack(io.StringIO("x"))


# Errors


def test_a_bad_byte_stays():
    unpacker = Unpacker()
    unpacker.feed(b"\xc1")
    for _ in range(3):
        with pytest.raises(exceptions.FormatError):
            unpacker.unpack()
        with pytest.raises(exceptions.FormatError):
            next(unpacker)
    unpacker.feed(b"\x01")
    with pytest.raises(exceptions.FormatError):
        unpacker.unpack()


def test_errors_in_a_stream():
    unpacker = Unpacker()
    unpacker.feed(b"\x81\x01\x02")
    with pytest.raises(ValueError, match="int is not allowed for map key"):
        drain(unpacker)
    unpacker = Unpacker(strict_map_key=False)
    unpacker.feed(b"\x81\x01\x02")
    assert drain(unpacker) == [{1: 2}]
    unpacker = Unpacker()
    unpacker.feed(b"\x81\x91\x01\x02")
    with pytest.raises(ValueError, match="list is not allowed for map key"):
        drain(unpacker)
    unpacker = Unpacker()
    unpacker.feed(b"\x81\x91\x01\x02")
    unpacker.read_map_header()
    assert [unpacker.unpack(), unpacker.unpack()] == [[1], 2]
    unpacker = Unpacker()
    unpacker.feed(b"\x91" * 1025 + b"\x01\x2a")
    with pytest.raises(exceptions.StackError):
        unpacker.unpack()
    # What follows is read on: the rest of the arrays, then the next value.
    assert isinstance(unpacker.unpack(), list)
    assert unpacker.unpack() == 42


def test_limits():
    unpacker = Unpacker(max_buffer_size=10)
    unpacker.feed(b"\x01" * 6)
    with pytest.raises(exceptions.BufferFull):
        unpacker.feed(b"\x02" * 6)
    assert drain(unpacker) == [1] * 6
    unpacker = Unpacker(max_buffer_size=0)
    unpacker.feed(b"\x01" * 1000)
    assert len(drain(unpacker)) == 1000
    unpacker = Unpacker(max_str_len=1)
    unpacker.feed(b"\xa2ab")
    with pytest.raises(ValueError, match="2 exceeds max_str_len\\(1\\)"):
        drain(unpacker)
    assert drain(Unpacker(io.BytesIO(b"\x01" * 10), max_buffer_size=4)) == [1] * 10
    # A file that hands out the same value forever is an endless stream of
    # values, as it is for msgpack; what is asked for from it is bounded.
    class Endless:
        def __init__(self):
            self.sizes = []

        def read(self, size):
            self.sizes.append(size)
            return b"\x01"

    endless = Endless()
    unpacker = Unpacker(endless, read_size=8, max_buffer_size=20)
    assert [next(unpacker) for _ in range(100)] == [1] * 100
    assert set(endless.sizes) == {8}


def test_options_in_a_stream():
    unpacker = Unpacker(use_list=False)
    unpacker.feed(b"\x92\x01\x92\x02\x81\xa1a\x01")
    assert drain(unpacker) == [(1, (2, {"a": 1}))]
    unpacker = Unpacker(list_hook=lambda l: ("L", l), object_hook=lambda d: ("D", d))
    unpacker.feed(b"\x92\x01\x93\x02\x81\xa1a\x01\x81\xa1b\x02")
    assert drain(unpacker) == [("L", [1, ("L", [2, ("D", {"a": 1}), ("D", {"b": 2})])])]
    unpacker = Unpacker(object_pairs_hook=lambda pairs: ("P", pairs))
    unpacker.feed(b"\x92\x01\x93\x02\x81\xa1a\x01\x81\xa1b\x02")
    assert drain(unpacker) == [[1, [2, ("P", [("a", 1)]), ("P", [("b", 2)])]]]
    unpacker = Unpacker(raw=True)
    unpacker.feed(b"\xa1a\xc4\x01b")
    assert drain(unpacker) == [b"a", b"b"]
    unpacker = Unpacker(timestamp=3, compatible_mode=True)
    unpacker.feed(b"\xd6\xff\x5f\x5e\x10\x00")
    assert drain(unpacker)[0].year == 2020
    unpacker = Unpacker(unicode_errors="replace")
    unpacker.feed(b"\xa2\xff\xfe")
    assert drain(unpacker) == ["\ufffd\ufffd"]


def test_hook_failures_in_a_stream():
    calls = []

    def hook(value):
        calls.append(1)
        if len(calls) % 2:
            raise RuntimeError("hook")
        return value

    unpacker = Unpacker(list_hook=hook)
    unpacker.feed(b"\x91\x01\x92\x02\x03\x04")
    out = []
    for _ in range(5):
        try:
            out.append(next(unpacker))
        except StopIteration:
            out.append("stop")
        except RuntimeError as error:
            out.append(str(error))
    # The list whose hook failed is consumed and dropped; the stream goes on after it.
    assert out == ["hook", [2, 3], 4, "stop", "stop"]


def test_reentrancy():
    # While a hook runs, the unpacker is in use, and says so.
    errors = []

    def hook(value):
        for call in (lambda: unpacker.feed(b"\x01"), unpacker.unpack, unpacker.skip,
                     lambda: unpacker.read_bytes(1), unpacker.read_array_header, unpacker.__init__):
            try:
                call()
            except RuntimeError as error:
                errors.append(str(error))
        return value

    unpacker = Unpacker(object_hook=hook)
    unpacker.feed(b"\x80")
    assert unpacker.unpack() == {}
    assert len(errors) == 6
    assert {error.split(" cannot")[0].split(" cannot ")[0] for error in errors} == {
        "Unpacker.feed()", "Unpacker", "Unpacker.read_bytes()", "Unpacker.__init__()"}
    # Afterwards it is free again.
    unpacker.feed(b"\x80")
    assert unpacker.unpack() == {}


def test_subclass_and_lifetime():
    class Mine(Unpacker):
        def unpack(self):
            return ("sub", super().unpack())

    mine = Mine()
    mine.feed(pack([1]) + pack(2))
    # Iteration reads through the type's own `__next__`, as in msgpack.
    assert drain(mine) == [[1], 2]
    mine.feed(pack(3))
    assert mine.unpack() == ("sub", 3)
    # Deleted in the middle of a value, and used again after one.
    unpacker = Unpacker()
    unpacker.feed(b"\x92\x91\x01")
    with pytest.raises(exceptions.OutOfData):
        unpacker.unpack()
    del unpacker
    unpacker = Unpacker()
    unpacker.feed(b"\x82\xa1a\x01\xa1b")
    with pytest.raises(exceptions.OutOfData):
        unpacker.unpack()
    unpacker.feed(b"\x02")
    assert unpacker.unpack() == {"a": 1, "b": 2}
    # The values stay valid after more input.
    unpacker = Unpacker()
    unpacker.feed(b"\xa3abc\xc4\x02cd")
    first = [unpacker.unpack(), unpacker.unpack()]
    unpacker.feed(b"\x01" * 100)
    drain(unpacker)
    assert first == ["abc", b"cd"]
