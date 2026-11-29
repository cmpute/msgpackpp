//! The C API of Python behind Zig types.
//!
//! Pointers are non-null where the C API returns an object or fails, and one
//! error, `error.Python`, stands for "an exception is set".

const std = @import("std");
pub const c = @import("cpython");

/// Whether the C API was translated without `Py_LIMITED_API`. The macros
/// of CPython are then inline functions with the layout of this very
/// interpreter, and the hot paths use them. With the limited API they are
/// calls, and one file serves every interpreter from 3.10 on.
pub const full_api = @hasDecl(c, "PyList_GET_ITEM");

/// A Python object.
pub const Object = c.PyObject;

/// A Python type.
pub const Type = c.PyTypeObject;

/// `error.Python`: an exception is set. `error.OutOfMemory`: a Zig
/// allocation failed and no exception is set.
pub const Error = error{ Python, OutOfMemory };

/// The allocator for what the module keeps between calls. Debug builds
/// count what is live, which `_liveAllocations()` of the module reports.
pub const allocator = if (@import("builtin").mode == .debug) counting.c_allocator() else std.heap.c_allocator;

/// The blocks that were allocated and not freed. It counts, and does not
/// find where a leak is; that is what the leaks of the tests are for.
pub fn liveAllocations() usize {
    if (@import("builtin").mode == .debug) return counting.live.load(.monotonic);
    return 0;
}

const counting = struct {
    var live: std.atomic.Value(usize) = .init(0);

    fn c_allocator() Allocator {
        return .{ .ptr = undefined, .vtable = &vtable };
    }

    const vtable = Allocator.VTable{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const block = std.heap.c_allocator.rawAlloc(len, alignment, ret_addr);
        if (block != null) _ = live.fetchAdd(1, .monotonic);
        return block;
    }

    fn resize(_: *anyopaque, block: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        return std.heap.c_allocator.rawResize(block, alignment, new_len, ret_addr);
    }

    fn remap(_: *anyopaque, block: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return std.heap.c_allocator.rawRemap(block, alignment, new_len, ret_addr);
    }

    fn free(_: *anyopaque, block: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = live.fetchSub(1, .monotonic);
        std.heap.c_allocator.rawFree(block, alignment, ret_addr);
    }
};

const Allocator = std.mem.Allocator;

// Singletons

pub fn none() *Object {
    return &c._Py_NoneStruct;
}

pub fn yes() *Object {
    return @ptrCast(@alignCast(&c._Py_TrueStruct));
}

pub fn no() *Object {
    return @ptrCast(@alignCast(&c._Py_FalseStruct));
}

/// The object with one more reference, for a C API that steals one.
pub inline fn kept(o: *Object) *Object {
    incref(o);
    return o;
}

pub fn boolOf(b: bool) *Object {
    return if (b) yes() else no();
}

pub fn notImplemented() *Object {
    return &c._Py_NotImplementedStruct;
}

pub fn isNone(o: *const Object) bool {
    return o == &c._Py_NoneStruct;
}

// Reference counts

/// DEBUG: per-pointer reference accounting, for the tests of memory. Only
/// a Debug build records; in the release builds the helpers below skip it.
const track_refs = @import("builtin").mode == .debug;
pub const LedgerEntry = struct { delta: i64 = 0, type_ptr: ?*Type = null };
pub var ledger: ?std.AutoHashMap(*anyopaque, LedgerEntry) = null;
/// DEBUG: the ledger of the last tracked window, which `_ref_leaks` drains.
pub var closed_ledger: ?std.AutoHashMap(*anyopaque, LedgerEntry) = null;

pub fn tracking(on: bool) void {
    if (!track_refs) return;
    if (on and ledger == null) {
        ledger = std.AutoHashMap(*anyopaque, LedgerEntry).init(allocator);
    } else if (!on and ledger != null) {
        if (closed_ledger) |*old| old.deinit();
        closed_ledger = ledger;
        ledger = null;
    }
}

fn record(o: *Object, delta: i64) void {
    if (comptime !track_refs) return;
    if (ledger) |*map| {
        const entry = map.getOrPut(@ptrCast(o)) catch return;
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .delta = 0, .type_ptr = o.ob_type };
        }
        entry.value_ptr.*.delta += delta;
    }
}

pub var none_increfs: usize = 0;
pub var none_decrefs: usize = 0;

pub inline fn incref(o: *Object) void {
    if (o == &c._Py_NoneStruct) none_increfs += 1;
    record(o, 1);
    if (full_api) c.Py_INCREF(o) else c.Py_IncRef(o);
}

pub inline fn decref(o: *Object) void {
    if (o == &c._Py_NoneStruct) none_decrefs += 1;
    record(o, -1);
    if (full_api) c.Py_DECREF(o) else c.Py_DecRef(o);
}

pub fn decrefOpt(o: ?*Object) void {
    if (o) |x| decref(x);
}

/// A reference that a field or a local owns, and that is set more than once.
pub const Owned = struct {
    object: ?*Object = null,

    pub fn get(self: *const Owned) ?*Object {
        return self.object;
    }

    /// Takes a reference to `value` and drops the one held.
    pub fn set(self: *Owned, value: ?*Object) void {
        if (value) |v| c.Py_IncRef(v);
        decrefOpt(self.object);
        self.object = value;
    }

    /// Keeps the reference to `value`, which has to be new or already owned.
    pub fn take(self: *Owned, value: *Object) void {
        decrefOpt(self.object);
        self.object = value;
    }

    pub fn clear(self: *Owned) void {
        decrefOpt(self.object);
        self.object = null;
    }
};

// Results of the C API

/// A C result that is null when an exception is set.
pub inline fn object(p: [*c]Object) Error!*Object {
    if (p == null) return error.Python;
    const o: *Object = @ptrCast(p.?);
    record(o, 1);
    return o;
}

/// A C result that may be null for a borrowed reference that is absent.
pub fn optional(p: [*c]Object) Error!?*Object {
    if (p == null and c.PyErr_Occurred() != null) return error.Python;
    return p;
}

/// A C result that is zero on success.
pub fn status(r: c_int) Error!void {
    if (r != 0) return error.Python;
}

/// A C result that is below zero on failure.
pub fn count(r: c.Py_ssize_t) Error!usize {
    if (r < 0) return error.Python;
    return @intCast(r);
}

/// Reports a Zig allocation failure as `MemoryError`, for a function that
/// returns null when it fails.
pub fn fail(err: Error) Error {
    if (err == error.OutOfMemory) _ = c.PyErr_NoMemory();
    return error.Python;
}

// Types

pub fn typeOf(o: *Object) *Type {
    return o.ob_type.?;
}

/// A type as the object that it is.
pub fn asObject(t: *Type) *Object {
    return @ptrCast(@alignCast(t));
}

/// A function for a method table.
pub fn cFunction(comptime func: anytype) c.PyCFunction {
    return @ptrCast(&func);
}

/// The name of the type of `o`, as a str that the caller owns.
pub fn typeNameOf(o: *Object) Error!*Object {
    return attr(asObject(typeOf(o)), "__name__");
}

/// A function pointer, or a pointer to a static array, for a slot of a
/// type. The argument is the pointer itself: `py.slot(&function)`.
pub fn slot(pointer: anytype) ?*anyopaque {
    const P = @TypeOf(pointer);
    if (@typeInfo(P) != .pointer) @compileError("py.slot takes a pointer, like &function or &array");
    return @ptrCast(@constCast(pointer));
}

// Exceptions

pub fn raise(exception: [*c]Object, message: [*:0]const u8) Error {
    c.PyErr_SetString(exception, message);
    return error.Python;
}

pub fn typeError(message: [*:0]const u8) Error {
    return raise(c.PyExc_TypeError, message);
}

pub fn valueError(message: [*:0]const u8) Error {
    return raise(c.PyExc_ValueError, message);
}

pub fn overflowError(message: [*:0]const u8) Error {
    return raise(c.PyExc_OverflowError, message);
}

/// The bytes of a byte slice or of a null-terminated string.
fn textOf(text: anytype) []const u8 {
    return switch (@typeInfo(@TypeOf(text))) {
        .pointer => |ptr| switch (ptr.size) {
            .many => std.mem.span(text),
            else => text,
        },
        else => text,
    };
}

/// Copies text into `buffer` and returns it as a C string.
fn cString(buffer: *[512]u8, text: []const u8) [*c]const u8 {
    const n = @min(text.len, buffer.len - 1);
    @memcpy(buffer[0..n], text[0..n]);
    buffer[n] = 0;
    return buffer;
}

/// `PyErr_Format` with one `%s`.
pub fn formatError(exception: [*c]Object, comptime format: [*:0]const u8, text: anytype) Error {
    var buffer: [512]u8 = undefined;
    _ = c.PyErr_Format(exception, format, cString(&buffer, textOf(text)));
    return error.Python;
}

/// `PyErr_Format` with `%s` and then `%d`.
pub fn formatErrorCount(exception: [*c]Object, comptime format: [*:0]const u8, text: anytype, number: c_int) Error {
    var buffer: [512]u8 = undefined;
    _ = c.PyErr_Format(exception, format, cString(&buffer, textOf(text)), number);
    return error.Python;
}

/// `PyErr_Format` with two `%s`.
pub fn formatErrorPair(exception: [*c]Object, comptime format: [*:0]const u8, first: anytype, second: anytype) Error {
    var buffer: [2][512]u8 = undefined;
    _ = c.PyErr_Format(exception, format, cString(&buffer[0], textOf(first)), cString(&buffer[1], textOf(second)));
    return error.Python;
}

/// The message CPython and msgpack give for an object that cannot be
/// serialized.
pub fn notSerializable(o: *Object) Error {
    const name = try qualifiedNameOf(typeOf(o));
    defer decref(name);
    return formatError(c.PyExc_TypeError, "can not serialize '%s' object", try utf8(name));
}

/// `notSerializable` with what is wrong with the object.
pub fn notSerializableBecause(o: *Object, detail: [*:0]const u8) Error {
    const name = try qualifiedNameOf(typeOf(o));
    defer decref(name);
    return formatErrorPair(c.PyExc_TypeError, "can not serialize '%s' object: %s", try utf8(name), detail);
}

/// The name of a type the way CPython names it in messages, with its
/// module unless that is the builtins: `datetime.date`, but `int`.
pub fn qualifiedNameOf(t: *Type) Error!*Object {
    const type_ = asObject(t);
    const name = try attr(type_, "__name__");
    errdefer decref(name);
    const module = attr(type_, "__module__") catch {
        c.PyErr_Clear();
        return name;
    };
    defer decref(module);
    if (std.mem.eql(u8, try utf8(module), "builtins")) return name;
    const dot = try strZ(".");
    defer decref(dot);
    const joined = try object(c.PyUnicode_Concat(module, dot));
    defer decref(joined);
    return object(c.PyUnicode_Concat(joined, name));
}

// Arguments

/// Hands the positional and the keyword arguments of a call out by name.
///
/// `names` are the parameters in order and `out` has a slot for each. A
/// slot stays null for a parameter that was not given; the caller reports
/// the ones that are required. More positional arguments than names, a
/// name that is not a parameter, and a parameter given twice are errors.
pub fn arguments(args: *Object, kwargs: ?*Object, function: [*:0]const u8, names: []const [*:0]const u8, out: []?*Object) Error!void {
    const positional = try sizeOf(args);
    if (positional > names.len) {
        return formatErrorCount(c.PyExc_TypeError, "%s() takes at most %d arguments", function, @intCast(names.len));
    }
    for (0..positional) |i| out[i] = try tupleItem(args, i);
    const keywords = kwargs orelse return;
    var position: c.Py_ssize_t = 0;
    var key: [*c]Object = null;
    var value: [*c]Object = null;
    while (c.PyDict_Next(keywords, &position, &key, &value) != 0) {
        for (names, 0..) |name, i| {
            if (c.PyUnicode_CompareWithASCIIString(key, name) == 0) {
                if (out[i] != null) return formatErrorPair(c.PyExc_TypeError, "%s() got multiple values for argument '%s'", function, name);
                out[i] = value;
                break;
            }
        } else {
            return formatErrorPair(c.PyExc_TypeError, "%s() got an unexpected keyword argument '%s'", function, try utf8(key));
        }
    }
}

// The number protocol

/// `a + b`.
pub fn add(a: *Object, b: *Object) Error!*Object {
    return object(c.PyNumber_Add(a, b));
}

/// `a - b`.
pub fn subtract(a: *Object, b: *Object) Error!*Object {
    return object(c.PyNumber_Subtract(a, b));
}

/// `a * b`.
pub fn multiply(a: *Object, b: *Object) Error!*Object {
    return object(c.PyNumber_Multiply(a, b));
}

/// `a // b`.
pub fn floorDivide(a: *Object, b: *Object) Error!*Object {
    return object(c.PyNumber_FloorDivide(a, b));
}

/// `a / b`.
pub fn trueDivide(a: *Object, b: *Object) Error!*Object {
    return object(c.PyNumber_TrueDivide(a, b));
}

/// `divmod(a, b)`, a tuple of two.
pub fn divmod(a: *Object, b: *Object) Error!*Object {
    return object(c.PyNumber_Divmod(a, b));
}

/// `int(o)`.
pub fn intOf(o: *Object) Error!*Object {
    return object(c.PyNumber_Long(o));
}

/// `-o`.
pub fn negate(o: *Object) Error!*Object {
    return object(c.PyNumber_Negative(o));
}

/// `a << b`.
pub fn shiftLeft(a: *Object, b: *Object) Error!*Object {
    return object(c.PyNumber_Lshift(a, b));
}

// Floats and complex numbers

pub inline fn floatOf(value: f64) Error!*Object {
    return object(c.PyFloat_FromDouble(value));
}

pub fn complexOf(real: f64, imaginary: f64) Error!*Object {
    return object(c.PyComplex_FromDoubles(real, imaginary));
}

// Calls

/// Calls `callable` with the objects of `args`, a tuple of `*Object`.
pub fn call(callable: *Object, args: anytype) Error!*Object {
    const names = @typeInfo(@TypeOf(args)).@"struct".field_names;
    const tuple: *Object = try object(c.PyTuple_New(@intCast(names.len)));
    defer decref(tuple);
    inline for (names, 0..) |name, i| {
        const arg: *Object = @field(args, name);
        c.Py_IncRef(arg);
        _ = c.PyTuple_SetItem(tuple, @intCast(i), arg);
    }
    return object(c.PyObject_Call(callable, tuple, null));
}

/// Calls `callable` with the objects of `args`, a tuple of `*Object`, and
/// with keyword arguments: each field of `kwargs` is one, by its name.
pub fn callKw(callable: *Object, args: anytype, kwargs: anytype) Error!*Object {
    const arg_names = @typeInfo(@TypeOf(args)).@"struct".field_names;
    const tuple: *Object = try object(c.PyTuple_New(@intCast(arg_names.len)));
    defer decref(tuple);
    inline for (arg_names, 0..) |name, i| {
        const arg: *Object = @field(args, name);
        c.Py_IncRef(arg);
        _ = c.PyTuple_SetItem(tuple, @intCast(i), arg);
    }
    const dict: *Object = try object(c.PyDict_New());
    defer decref(dict);
    inline for (@typeInfo(@TypeOf(kwargs)).@"struct".field_names) |name| {
        const key = try strZ(name);
        defer decref(key);
        try status(c.PyDict_SetItem(dict, key, @field(kwargs, name)));
    }
    return object(c.PyObject_Call(callable, tuple, dict));
}

/// The attribute `name` of `o`.
pub fn attr(o: *Object, name: [*:0]const u8) Error!*Object {
    return object(c.PyObject_GetAttrString(o, name));
}

/// The bound method `name` of `o`.
pub fn method(o: *Object, name: [*:0]const u8) Error!*Object {
    return object(c.PyObject_GetAttrString(o, name));
}

/// Calls the method `name` of `o` with the objects of `args`. The bound
/// method itself is released.
pub fn callMethod(o: *Object, name: [*:0]const u8, args: anytype) Error!*Object {
    const bound = try method(o, name);
    defer decref(bound);
    return call(bound, args);
}

/// Calls the method `name` of `o` with positional and keyword arguments.
pub fn callMethodKw(o: *Object, name: [*:0]const u8, args: anytype, kwargs: anytype) Error!*Object {
    const bound = try method(o, name);
    defer decref(bound);
    return callKw(bound, args, kwargs);
}

// Strings

pub fn strZ(text: [*:0]const u8) Error!*Object {
    return object(c.PyUnicode_FromString(text));
}

pub fn str(s: []const u8) Error!*Object {
    return object(c.PyUnicode_FromStringAndSize(if (s.len == 0) "" else @ptrCast(s.ptr), @intCast(s.len)));
}

/// Decodes UTF-8 with `errors` as the handler, or the strict one when it is
/// null.
pub inline fn strUtf8(s: []const u8, errors: ?[*:0]const u8) Error!*Object {
    return object(c.PyUnicode_DecodeUTF8(if (s.len == 0) "" else @ptrCast(s.ptr), @intCast(s.len), errors));
}

/// The UTF-8 form of a str. It stays valid as long as the str lives.
pub fn utf8(o: *Object) Error![]const u8 {
    var len: c.Py_ssize_t = 0;
    const p = c.PyUnicode_AsUTF8AndSize(o, &len);
    if (p == null) return error.Python;
    return p[0..@intCast(len)];
}

// Bytes

pub inline fn bytes(s: []const u8) Error!*Object {
    return object(c.PyBytes_FromStringAndSize(if (s.len == 0) "" else @ptrCast(s.ptr), @intCast(s.len)));
}

pub inline fn bytesOf(o: *Object) Error![]const u8 {
    if (full_api) {
        const p: [*]const u8 = @ptrCast(c.PyBytes_AS_STRING(o));
        return p[0..@intCast(c.PyBytes_GET_SIZE(o))];
    }
    var p: [*c]u8 = null;
    var len: c.Py_ssize_t = 0;
    try status(c.PyBytes_AsStringAndSize(o, &p, &len));
    return p[0..@intCast(len)];
}

/// The bytes of any bytes-like object: a reference to `o` when it is a
/// `bytes`, and a new object otherwise.
pub fn bytesOfAny(o: *Object) Error!*Object {
    if (c.PyBytes_CheckExact(o) != 0) {
        c.Py_IncRef(o);
        return o;
    }
    return object(c.PyBytes_FromObject(o));
}

// Ints

pub inline fn intFrom(i: i64) Error!*Object {
    return object(c.PyLong_FromLongLong(i));
}

pub inline fn intFromUnsigned(i: u64) Error!*Object {
    return object(c.PyLong_FromUnsignedLongLong(i));
}

pub fn intFromSize(i: usize) Error!*Object {
    return object(c.PyLong_FromSize_t(@intCast(i)));
}

/// An int from big-endian bytes of any length, through `int.from_bytes`,
/// which has no limit on the size.
pub fn intFromBytes(source: []const u8) Error!*Object {
    const data = try bytes(source);
    defer decref(data);
    const order = try strZ("big");
    defer decref(order);
    return callMethod(asObject(&c.PyLong_Type), "from_bytes", .{ data, order });
}

/// The value of an int that is known to be small enough.
pub fn intAs(comptime T: type, o: *Object) Error!T {
    const v = c.PyLong_AsLongLong(o);
    if (v == -1 and c.PyErr_Occurred() != null) return error.Python;
    return std.math.cast(T, v) orelse overflowError("Python int too large to convert to a Zig integer");
}

/// Whether `o` is of the class `type_` or of a subclass of it. The
/// question is put to the type, which is one call, and not to the object,
/// which looks up `__instancecheck__` first.
pub fn isA(o: *Object, type_: *Type) bool {
    const own = typeOf(o);
    if (own == type_) return true;
    return c.PyType_IsSubtype(own, type_) != 0;
}

/// The truth of `a < b`.
pub fn less(a: *Object, b: *Object) Error!bool {
    const result = c.PyObject_RichCompareBool(a, b, c.Py_LT);
    if (result < 0) return error.Python;
    return result != 0;
}

/// The truth of `a == b`.
pub fn equal(a: *Object, b: *Object) Error!bool {
    const result = c.PyObject_RichCompareBool(a, b, c.Py_EQ);
    if (result < 0) return error.Python;
    return result != 0;
}

/// `a >> b`.
pub fn shiftRight(a: *Object, b: *Object) Error!*Object {
    return object(c.PyNumber_Rshift(a, b));
}

/// `abs(o)`.
pub fn absolute(o: *Object) Error!*Object {
    return object(c.PyNumber_Absolute(o));
}

/// The number of one of an int, which is zero for zero. `o` may be owned
/// by the caller, which goes on owning it.
pub fn bitLength(o: *Object) Error!usize {
    const bits = try callMethod(o, "bit_length", .{});
    defer decref(bits);
    return intAs(usize, bits);
}

/// The bytes of the magnitude of an int, big-endian and without leading
/// zeros: a single zero byte for zero.
pub fn magnitudeBytes(magnitude: *Object) Error!*Object {
    const bits = try bitLength(magnitude);
    const length = try intFromSize((bits + 7) / 8);
    defer decref(length);
    const order = try strZ("big");
    defer decref(order);
    return callMethod(magnitude, "to_bytes", .{ length, order });
}

// Lists, tuples, dictionaries

pub fn listNew(capacity: usize) Error!*Object {
    return object(c.PyList_New(@intCast(capacity)));
}

pub fn listAppend(list: *Object, item: *Object) Error!void {
    try status(c.PyList_Append(list, item));
}

/// A borrowed item of a list.
pub inline fn listItem(list: *Object, index: usize) Error!*Object {
    if (full_api) return @ptrCast(c.PyList_GET_ITEM(list, @as(c.Py_ssize_t, @intCast(index))));
    return object(c.PyList_GetItem(list, @intCast(index)));
}

/// Puts an item of a list in its place. The list takes over the reference.
pub inline fn listSet(list: *Object, index: usize, item: *Object) Error!void {
    if (full_api) {
        c.PyList_SET_ITEM(list, @intCast(index), item);
        return;
    }
    try status(c.PyList_SetItem(list, @intCast(index), item));
}

/// The number of items of a list or a tuple.
pub inline fn lengthOf(sequence: *Object) Error!usize {
    if (full_api) {
        if (c.PyList_Check(sequence) != 0) return @intCast(c.PyList_GET_SIZE(sequence));
        return @intCast(c.PyTuple_GET_SIZE(sequence));
    }
    return sizeOf(sequence);
}

/// A float.
pub inline fn floatAs(value: *Object) Error!f64 {
    if (full_api) return c.PyFloat_AS_DOUBLE(value);
    const result = c.PyFloat_AsDouble(value);
    if (result == -1 and c.PyErr_Occurred() != null) return error.Python;
    return result;
}

pub fn tupleNew(length: usize) Error!*Object {
    return object(c.PyTuple_New(@intCast(length)));
}

/// A borrowed item of a tuple.
pub inline fn tupleItem(tuple: *Object, index: usize) Error!*Object {
    if (full_api) {
        // The macro reads the flexible array of the tuple, which the
        // translator declares with one element, so that is read through a
        // many-pointer, as the macro does.
        const items: [*]?*Object = @ptrCast(&(py_cast: {
            const cast: *c.PyTupleObject = @ptrCast(@alignCast(tuple));
            break :py_cast cast.ob_item;
        }));
        return items[index].?;
    }
    return object(c.PyTuple_GetItem(tuple, @intCast(index)));
}

pub fn dictNew() Error!*Object {
    return object(c.PyDict_New());
}

pub fn dictSet(dict: *Object, key: *Object, value: *Object) Error!void {
    try status(c.PyDict_SetItem(dict, key, value));
}

/// The number of items of a list, tuple, dict, set, or other sized object.
pub fn sizeOf(o: *Object) Error!usize {
    return count(c.PyObject_Size(o));
}

// Buffers

pub const Buffer = c.Py_buffer;

pub fn getBuffer(o: *Object, view: *Buffer, flags: c_int) Error!void {
    try status(c.PyObject_GetBuffer(o, view, flags));
}

pub fn releaseBuffer(view: *Buffer) void {
    c.PyBuffer_Release(view);
}
