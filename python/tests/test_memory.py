"""What the module keeps between calls: nothing. The refcounts of the
objects it touches do not move, and in a Debug build the blocks of its
allocator are all freed."""

import array
import datetime
import decimal
import fractions
import gc
import io
import sys

import pytest

import msgpackpp
from msgpackpp import ExtType, Packer, Timestamp, Unpacker
from msgpackpp import exceptions

document = {
    "id": 1234567890123, "name": "Alice", "tags": ["admin", "eu"], "score": 0.9861, "active": True, "note": None,
    "ints": [1, -2, 2**70, -(2**70)], "text": ["a", "x" * 300, "é"], "raw": [b"abc", bytearray(b"de")],
    "ext": ExtType(5, b"q"), "when": Timestamp(1600000000, 123456), "amount": decimal.Decimal("1234.50"),
    "ratio": fractions.Fraction(3, 16), "complex": 1 + 2j, "samples": array.array("i", [1, 2, 3]), "big": 10**60,
}
packed = msgpackpp.packb(document, datetime=True)

watched = [None, True, False, 1, 2**30, 1.5, "k", b"", msgpackpp.Packer, msgpackpp.Unpacker, ExtType, Timestamp,
           decimal.Decimal, fractions.Fraction, array.array, datetime.datetime, msgpackpp.packb, msgpackpp.unpackb,
           exceptions.OutOfData, exceptions.FormatError, exceptions.ExtraData, msgpackpp.ext, msgpackpp.exceptions]


def refcounts():
    gc.collect()
    return [sys.getrefcount(obj) for obj in watched]


def allocations():
    gc.collect()
    return msgpackpp._live_allocations()


def nothing_left(name, run, rounds=50):
    run()
    gc.collect()
    before_blocks = allocations()
    before_refs = refcounts()
    for _ in range(rounds):
        run()
    assert refcounts() == before_refs, f"a refcount moved in {name}"
    # Only a Debug build counts its blocks; the others report zero.
    if before_blocks != 0 or allocations() != 0:
        assert allocations() == before_blocks, f"a block leaked in {name}"


def test_packb():
    nothing_left("packb", lambda: (msgpackpp.packb(document, datetime=True), msgpackpp.packb(document, datetime=True, compact=True)), rounds=200)


def test_unpackb():
    def run():
        msgpackpp.unpackb(packed)
        msgpackpp.unpackb(packed, use_list=False)
        msgpackpp.unpackb(packed, timestamp=3)
        msgpackpp.unpackb(packed, use_array=True)
        msgpackpp.unpackb(packed, object_hook=lambda d: d, list_hook=lambda l: l)
        msgpackpp.unpackb(packed, ext_hook=lambda code, body: ExtType(code, body))
        msgpackpp.unpackb(packed, object_pairs_hook=lambda pairs: dict(pairs))
    nothing_left("unpackb", run, rounds=200)


def test_packer():
    def run():
        packer = Packer(autoreset=False)
        for _ in range(3):
            packer.pack(document)
        view = memoryview(packer)
        view.release()
        bytes(packer)
        packer.reset()
        del packer
        Packer(datetime=True, default=str).pack({1, datetime.datetime(2020, 1, 1, tzinfo=datetime.timezone.utc)})
    nothing_left("Packer", run)


def test_unpacker():
    class Raw(io.RawIOBase):
        def __init__(self, data):
            self.data = bytearray(data)

        def readable(self):
            return True

        def readinto(self, buffer):
            count = min(len(buffer), 7, len(self.data))
            buffer[:count] = self.data[:count]
            del self.data[:count]
            return count

    def run():
        unpacker = Unpacker()
        for byte in packed * 2:
            unpacker.feed(bytes([byte]))
            for _ in unpacker:
                pass
        for _ in Unpacker(io.BytesIO(packed * 10)):
            pass
        for _ in Unpacker(Raw(packed * 10), read_size=13):
            pass
    nothing_left("Unpacker", run)


def test_header_readers_and_errors():
    def run():
        unpacker = Unpacker()
        unpacker.feed(packed)
        unpacker.read_map_header()
        unpacker.skip()
        for _ in unpacker:
            pass
        unpacker.feed(msgpackpp.packb([7, 8]) + b"\x01\x02\x03")
        assert unpacker.read_array_header() == 2
        unpacker.unpack()
        unpacker.unpack()
        unpacker.read_bytes(3)
        with pytest.raises(exceptions.OutOfData):
            unpacker.unpack()
        for data in (b"\xc1", b"\x01\x02", b"\x92\x01", b"", b"\x81\x01\x02", b"\x81\x91\x01\x02", b"\xc7\x02\xfb\x40\x00"):
            with pytest.raises(ValueError):
                msgpackpp.unpackb(data)
        with pytest.raises(ZeroDivisionError):
            msgpackpp.unpackb(packed, object_hook=lambda d: 1 / 0)
        with pytest.raises(TypeError):
            msgpackpp.packb({1, 2})
        with pytest.raises(TypeError):
            msgpackpp.packb(fractions.Fraction(1, 3))
        with pytest.raises(ValueError):
            msgpackpp.packb(datetime.datetime(2020, 1, 1), datetime=True)
        broken = Unpacker()
        broken.feed(b"\xc1")
        with pytest.raises(exceptions.FormatError):
            broken.unpack()
        full = Unpacker(max_buffer_size=5)
        full.feed(b"\x01" * 4)
        with pytest.raises(exceptions.BufferFull):
            full.feed(b"\x02" * 2)
    nothing_left("readers and errors", run)


def test_abandoned_and_subclassed():
    class Mine(Unpacker):
        pass

    class MineToo(Packer):
        pass

    def run():
        unpacker = Mine()
        unpacker.feed(b"\x81\xa1a\x92\x01\xa3a")
        with pytest.raises(exceptions.OutOfData):
            unpacker.unpack()
        del unpacker
        for _ in Unpacker(io.BytesIO(b"\x81\xa1a\x91")):
            pass
        packer = MineToo()
        packer.pack_array_header(2)
        packer.pack(1)
        del packer
        packer = Packer(default=object)
        with pytest.raises(TypeError):
            packer.pack(object())
        del packer
    nothing_left("abandoned mid value", run)


def test_cycles_with_an_unpacker():
    def run():
        cycles = []
        for _ in range(5):
            unpacker = Unpacker(object_hook=dict)
            cycle = [unpacker]
            cycle.append(cycle)
            unpacker.feed(b"\x80")
            cycles.append(cycle)
        del cycles
        gc.collect()
    nothing_left("cycles", run)


def test_bound_methods_and_reinit():
    def run():
        packer = Packer()
        unpacker = Unpacker()
        bound = (packer.pack, unpacker.unpack, unpacker.feed, packer.bytes)
        del bound, packer, unpacker
        packer = Packer()
        packer.__init__(default=str, buf_size=10)
        packer.__init__(use_bin_type=False)
        del packer
        unpacker = Unpacker()
        unpacker.__init__(object_hook=dict, max_buffer_size=10)
        unpacker.__init__(io.BytesIO(b"\x01"))
        unpacker.__init__(read_size=3)
        del unpacker
    nothing_left("bound methods and __init__", run)
