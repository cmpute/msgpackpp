import timeit
import msgpack, msgpackpp, ormsgpack

with open(r"C:\Users\cmput\Workspace\msgpack++\ormsgpack\benchmarks\samples\github.mpack", "rb") as fin:
    data = msgpack.load(fin)
# data = list(range(-5000, 5000))

print(len(msgpack.packb(data)))
print(len(ormsgpack.packb(data)))
print(len(msgpackpp.pack(data)))
print(msgpackpp.pack(data) == msgpack.packb(data))

print(timeit.timeit("msgpack.packb(data)", globals=dict(data=data, msgpack=msgpack), number=1000))
print(timeit.timeit("ormsgpack.packb(data)", globals=dict(data=data, ormsgpack=ormsgpack), number=1000))
print(timeit.timeit("msgpackpp.pack(data)", globals=dict(data=data, msgpackpp=msgpackpp), number=1000))
