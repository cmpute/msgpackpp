//! `Timestamp`: the timestamp extension type, seconds from the Unix epoch
//! and nanoseconds within the second.
//!
//! The seconds are a Python int, which may be larger than what the wire
//! format holds. Arithmetic goes through the number protocol of Python, so
//! that every width works and fails as Python does.

const std = @import("std");
const py = @import("py.zig");
const c = py.c;
const lib = @import("lib.zig");
const State = lib.State;
const ext = @import("msgpackpp").ext;

/// The largest count of nanoseconds within a second.
const max_nanoseconds: u32 = 999_999_999;

/// An instance.
pub const TimestampObject = extern struct {
    ob_base: py.Object,
    /// An int.
    seconds: ?*py.Object = null,
    nanoseconds: u32 = 0,
};

fn cast(self: [*c]py.Object) *TimestampObject {
    return @ptrCast(@alignCast(self));
}

/// The seconds and the nanoseconds of `o`. The seconds are borrowed.
pub fn parts(o: *py.Object) struct { seconds: *py.Object, nanoseconds: u32 } {
    const timestamp = cast(o);
    return .{ .seconds = timestamp.seconds.?, .nanoseconds = timestamp.nanoseconds };
}

/// The seconds of `o` as an i64, which is what the wire format holds.
pub fn secondsAsI64(o: *py.Object) py.Error!i64 {
    const value = c.PyLong_AsLongLong(parts(o).seconds);
    if (value == -1 and c.PyErr_Occurred() != null) {
        c.PyErr_Clear();
        return py.overflowError("Timestamp seconds are out of the range of the msgpack format");
    }
    return value;
}

/// Makes a timestamp of `class`, which is this type or a subclass.
pub fn create(class: *py.Type, seconds: *py.Object, nanoseconds: u32) py.Error!*py.Object {
    const instance = try py.object(c.PyType_GenericNew(class, null, null));
    const timestamp = cast(instance);
    timestamp.seconds = seconds;
    py.incref(seconds);
    timestamp.nanoseconds = nanoseconds;
    return instance;
}

/// Whether `o` is a `Timestamp`, or an instance of a subclass of it: such a
/// type has the attributes of `Timestamp`, wherever the class came from.
pub fn isInstance(o: *py.Object) bool {
    const attributes = c.PyType_GetSlot(py.typeOf(o), c.Py_tp_getset) orelse return false;
    return @intFromPtr(attributes) == @intFromPtr(&getset);
}

// Arguments

const arg_names = [_][*:0]const u8{ "seconds", "nanoseconds" };

/// Every call that takes seconds requires an int.
fn secondsOf(o: *py.Object) py.Error!*py.Object {
    if (!py.isA(o, py.dynamic.long_type)) return py.typeError("seconds must be an integer");
    return o;
}

fn nanosecondsOf(o: *py.Object) py.Error!u32 {
    const out_of_range = "nanoseconds must be a non-negative integer less than 999999999.";
    if (!py.isA(o, py.dynamic.long_type)) return py.valueError(out_of_range);
    const value = c.PyLong_AsUnsignedLong(o);
    if (value == std.math.maxInt(c_ulong) and c.PyErr_Occurred() != null) {
        // Negative, or larger than an unsigned long.
        c.PyErr_Clear();
        return py.valueError(out_of_range);
    }
    if (value > max_nanoseconds) return py.valueError(out_of_range);
    return @intCast(value);
}

fn new(class: [*c]py.Object, args: [*c]py.Object, kwargs: [*c]py.Object) callconv(.c) [*c]py.Object {
    return make(@ptrCast(@alignCast(class)), args, kwargs) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn make(class: *py.Type, args: *py.Object, kwargs: [*c]py.Object) py.Error!*py.Object {
    var given = [2]?*py.Object{ null, null };
    try py.arguments(args, kwargs, "Timestamp", &arg_names, &given);
    const seconds = try secondsOf(given[0] orelse return py.typeError("Timestamp() missing required argument 'seconds'"));
    const nanoseconds = if (given[1]) |n| try nanosecondsOf(n) else 0;
    return create(class, seconds, nanoseconds);
}

// Life cycle

fn dealloc(self: [*c]py.Object) callconv(.c) void {
    const timestamp = cast(self);
    py.decrefOpt(timestamp.seconds);
    timestamp.seconds = null;
    const type_ = py.typeOf(@ptrCast(self));
    // AArch64 keeps functions on four-byte boundaries, which the cast has
    // to say; x86-64 does not, which is why this compiles there without it.
    const free: ?*const fn (?*anyopaque) callconv(.c) void = @ptrCast(@alignCast(c.PyType_GetSlot(type_, c.Py_tp_free)));
    if (free) |f| f(@ptrCast(self));
    py.decref(py.asObject(type_));
}

// Attributes

fn getSeconds(self: [*c]py.Object, _: ?*anyopaque) callconv(.c) [*c]py.Object {
    const seconds = cast(self).seconds orelse py.none();
    py.incref(seconds);
    return seconds;
}

fn getNanoseconds(self: [*c]py.Object, _: ?*anyopaque) callconv(.c) [*c]py.Object {
    return c.PyLong_FromUnsignedLong(cast(self).nanoseconds);
}

fn setSeconds(self: [*c]py.Object, value: [*c]py.Object, _: ?*anyopaque) callconv(.c) c_int {
    const timestamp = cast(self);
    const seconds = py.object(value) catch |err| {
        _ = py.fail(err) catch {};
        return -1;
    };
    _ = secondsOf(seconds) catch |err| {
        _ = py.fail(err) catch {};
        return -1;
    };
    if (seconds != timestamp.seconds) {
        py.incref(seconds);
        py.decrefOpt(timestamp.seconds);
        timestamp.seconds = seconds;
    }
    return 0;
}

fn setNanoseconds(self: [*c]py.Object, value: [*c]py.Object, _: ?*anyopaque) callconv(.c) c_int {
    const nanoseconds = py.object(value) catch |err| {
        _ = py.fail(err) catch {};
        return -1;
    };
    const n = nanosecondsOf(nanoseconds) catch |err| {
        _ = py.fail(err) catch {};
        return -1;
    };
    cast(self).nanoseconds = n;
    return 0;
}

var getset = [_]c.PyGetSetDef{
    .{ .name = "seconds", .get = getSeconds, .set = setSeconds, .doc = "Seconds since the Unix epoch.", .closure = null },
    .{ .name = "nanoseconds", .get = getNanoseconds, .set = setNanoseconds, .doc = "Nanoseconds within the second, below 1,000,000,000.", .closure = null },
    .{ .name = null, .get = null, .set = null, .doc = null, .closure = null },
};

// Comparison, hashing, text

fn repr(self: [*c]py.Object) callconv(.c) [*c]py.Object {
    const timestamp = cast(self);
    return c.PyUnicode_FromFormat("Timestamp(seconds=%R, nanoseconds=%d)", timestamp.seconds.?, @as(c_int, @intCast(timestamp.nanoseconds)));
}

fn hash(self: [*c]py.Object) callconv(.c) c.Py_hash_t {
    const timestamp = cast(self);
    const seconds_hash = c.PyObject_Hash(timestamp.seconds.?);
    if (seconds_hash == -1) return -1;
    const multiplier: c.Py_hash_t = @bitCast(@as(u64, 0x9E3779B97F4A7C15));
    const mixed: c.Py_hash_t = seconds_hash ^ (@as(c.Py_hash_t, timestamp.nanoseconds) *% multiplier);
    return if (mixed == -1) -2 else mixed;
}

fn richcompare(self: [*c]py.Object, other: [*c]py.Object, operation: c_int) callconv(.c) [*c]py.Object {
    return compare(@ptrCast(self), @ptrCast(other), operation) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn compare(self: *py.Object, other: *py.Object, operation: c_int) py.Error!*py.Object {
    if (operation != c.Py_EQ and operation != c.Py_NE) return py.kept(py.notImplemented());
    if (!isInstance(other)) return py.kept(py.notImplemented());
    const a = parts(self);
    const b = parts(other);
    var equal = a.nanoseconds == b.nanoseconds;
    if (equal) {
        const same = c.PyObject_RichCompareBool(a.seconds, b.seconds, c.Py_EQ);
        if (same < 0) return error.Python;
        equal = same != 0;
    }
    return py.kept(py.boolOf(if (operation == c.Py_EQ) equal else !equal));
}

// Methods

fn mToBytes(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return toBytes(@ptrCast(self)) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn toBytes(self: *py.Object) py.Error!*py.Object {
    const p = parts(self);
    const timestamp = ext.Timestamp.init(try secondsAsI64(self), p.nanoseconds).?;
    const encoded = timestamp.encode().?;
    return py.bytes(encoded.bytes[0..encoded.len]);
}

/// `seconds * 10**9 + nanoseconds`.
fn unixNano(self: *py.Object) py.Error!*py.Object {
    const p = parts(self);
    const billion = try py.intFrom(1_000_000_000);
    defer py.decref(billion);
    const scaled = try py.multiply(p.seconds, billion);
    defer py.decref(scaled);
    const nanoseconds = try py.intFromUnsigned(p.nanoseconds);
    defer py.decref(nanoseconds);
    return py.add(scaled, nanoseconds);
}

fn mToUnix(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return toUnix(@ptrCast(self)) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn toUnix(self: *py.Object) py.Error!*py.Object {
    const total = try unixNano(self);
    defer py.decref(total);
    const billion = try py.intFrom(1_000_000_000);
    defer py.decref(billion);
    return py.trueDivide(total, billion);
}

fn mToUnixNano(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return unixNano(@ptrCast(self)) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

/// The `datetime` module, its `datetime` and `timedelta` classes, and the
/// UTC epoch as an aware datetime.
pub const Datetime = struct {
    module: *py.Object,
    class: *py.Object,
    delta: *py.Object,
    epoch: *py.Object,

    fn load() py.Error!Datetime {
        const module = try py.object(c.PyImport_ImportModule("datetime"));
        errdefer py.decref(module);
        const class = try py.attr(module, "datetime");
        errdefer py.decref(class);
        const delta = try py.attr(module, "timedelta");
        errdefer py.decref(delta);
        const timezone = try py.attr(module, "timezone");
        defer py.decref(timezone);
        const utc = try py.attr(timezone, "utc");
        defer py.decref(utc);
        const year = try py.intFrom(1970);
        defer py.decref(year);
        const month = try py.intFrom(1);
        defer py.decref(month);
        const day = try py.intFrom(1);
        defer py.decref(day);
        const epoch = try py.callKw(class, .{ year, month, day }, .{ .tzinfo = utc });
        return .{ .module = module, .class = class, .delta = delta, .epoch = epoch };
    }

    fn deinit(self: *const Datetime) void {
        py.decref(self.epoch);
        py.decref(self.delta);
        py.decref(self.class);
        py.decref(self.module);
    }
};

fn mToDatetime(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return toDatetime(@ptrCast(self)) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

/// The UTC datetime of the timestamp, to the microsecond.
fn toDatetime(self: *py.Object) py.Error!*py.Object {
    const p = parts(self);
    return toDatetimeValue(p.seconds, p.nanoseconds);
}

/// The aware UTC datetime of `seconds` and `nanoseconds` from the epoch, to
/// the microsecond. The seconds are an int.
pub fn toDatetimeValue(seconds: *py.Object, nanoseconds: u32) py.Error!*py.Object {
    const datetime = try Datetime.load();
    defer datetime.deinit();

    // A datetime has no more than microseconds.
    const microseconds = try py.intFromUnsigned(nanoseconds / 1000);
    defer py.decref(microseconds);
    const delta = try py.callKw(datetime.delta, .{}, .{ .seconds = seconds, .microseconds = microseconds });
    defer py.decref(delta);
    return py.add(datetime.epoch, delta);
}

/// A timestamp of the `Timestamp` class of the module, from seconds that are
/// an int.
pub fn ofClass(class: *py.Object, seconds: *py.Object, nanoseconds: u32) py.Error!*py.Object {
    return create(@ptrCast(@alignCast(class)), seconds, nanoseconds);
}

// Class methods

fn mFromBytes(class: [*c]py.Object, data: [*c]py.Object) callconv(.c) [*c]py.Object {
    return fromBytes(@ptrCast(@alignCast(class)), @ptrCast(data)) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

/// A payload of 4, 8, or 12 bytes.
fn fromBytes(class: *py.Type, data: *py.Object) py.Error!*py.Object {
    const bytes = try py.bytesOfAny(data);
    defer py.decref(bytes);
    const raw = try py.bytesOf(bytes);
    const decoded = ext.Timestamp.decode(raw) orelse return py.valueError("Timestamp type can only be created from 16, 32, 64, or 96-bit byte objects");
    const seconds = try py.intFrom(decoded.seconds);
    defer py.decref(seconds);
    return create(class, seconds, decoded.nanoseconds);
}

fn mFromUnix(class: [*c]py.Object, unix_time: [*c]py.Object) callconv(.c) [*c]py.Object {
    return fromUnix(@ptrCast(@alignCast(class)), @ptrCast(unix_time)) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn fromUnix(class: *py.Type, unix_time: *py.Object) py.Error!*py.Object {
    const one = try py.intFrom(1);
    defer py.decref(one);
    const billion = try py.intFrom(1_000_000_000);
    defer py.decref(billion);
    // The seconds are the floor. What is left is at least zero, so
    // cutting it off at the point rounds down there too.
    const floored = try py.floorDivide(unix_time, one);
    defer py.decref(floored);
    const seconds = try py.intOf(floored);
    defer py.decref(seconds);
    const fraction = try py.subtract(unix_time, seconds);
    defer py.decref(fraction);
    const scaled = try py.multiply(fraction, billion);
    defer py.decref(scaled);
    const nanoseconds = try py.intOf(scaled);
    defer py.decref(nanoseconds);
    return create(class, seconds, try nanosecondsOf(nanoseconds));
}

fn mFromUnixNano(class: [*c]py.Object, nanoseconds: [*c]py.Object) callconv(.c) [*c]py.Object {
    return fromUnixNano(@ptrCast(@alignCast(class)), @ptrCast(nanoseconds)) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn fromUnixNano(class: *py.Type, nanoseconds: *py.Object) py.Error!*py.Object {
    const billion = try py.intFrom(1_000_000_000);
    defer py.decref(billion);
    const pair = try py.divmod(nanoseconds, billion);
    defer py.decref(pair);
    const seconds = try py.tupleItem(pair, 0);
    const rest = try py.tupleItem(pair, 1);
    return create(class, try secondsOf(seconds), try nanosecondsOf(rest));
}

fn mFromDatetime(class: [*c]py.Object, datetime: [*c]py.Object) callconv(.c) [*c]py.Object {
    return fromDatetime(@ptrCast(@alignCast(class)), @ptrCast(datetime)) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

/// A datetime with a `tzinfo` is converted to UTC; one without is taken
/// as UTC already.
fn fromDatetime(class: *py.Type, datetime: *py.Object) py.Error!*py.Object {
    const tz = try py.attr(datetime, "tzinfo");
    defer py.decref(tz);

    const helper = try Datetime.load();
    defer helper.deinit();
    const timezone = try py.attr(helper.module, "timezone");
    defer py.decref(timezone);
    const utc_zone = try py.attr(timezone, "utc");
    defer py.decref(utc_zone);
    const in_utc = if (py.isNone(tz))
        try py.callMethodKw(datetime, "replace", .{}, .{ .tzinfo = utc_zone })
    else
        try py.callMethod(datetime, "astimezone", .{});
    defer py.decref(in_utc);
    const microsecond = try py.callKw(helper.delta, .{}, .{ .microseconds = try py.intFrom(1) });
    defer py.decref(microsecond);
    const since_epoch = try py.subtract(in_utc, helper.epoch);
    defer py.decref(since_epoch);
    const microseconds = try py.floorDivide(since_epoch, microsecond);
    defer py.decref(microseconds);
    const million = try py.intFrom(1_000_000);
    defer py.decref(million);
    const pair = try py.divmod(microseconds, million);
    defer py.decref(pair);
    const seconds = try py.tupleItem(pair, 0);
    const rest = try py.tupleItem(pair, 1);
    const thousand = try py.intFrom(1000);
    defer py.decref(thousand);
    const nanoseconds = try py.multiply(rest, thousand);
    defer py.decref(nanoseconds);
    return create(class, seconds, try nanosecondsOf(nanoseconds));
}

var methods = [_]c.PyMethodDef{
    .{ .ml_name = "to_bytes", .ml_meth = py.cFunction(mToBytes), .ml_flags = c.METH_NOARGS, .ml_doc = "Pack this Timestamp object into bytes." },
    .{ .ml_name = "to_datetime", .ml_meth = py.cFunction(mToDatetime), .ml_flags = c.METH_NOARGS, .ml_doc = "Get the timestamp as a UTC datetime." },
    .{ .ml_name = "to_unix", .ml_meth = py.cFunction(mToUnix), .ml_flags = c.METH_NOARGS, .ml_doc = "Get the timestamp as a floating-point value." },
    .{ .ml_name = "to_unix_nano", .ml_meth = py.cFunction(mToUnixNano), .ml_flags = c.METH_NOARGS, .ml_doc = "Get the timestamp as a unixtime in nanoseconds." },
    .{ .ml_name = "from_bytes", .ml_meth = py.cFunction(mFromBytes), .ml_flags = c.METH_CLASS | c.METH_O, .ml_doc = "Unpack bytes into a `Timestamp` object." },
    .{ .ml_name = "from_unix", .ml_meth = py.cFunction(mFromUnix), .ml_flags = c.METH_CLASS | c.METH_O, .ml_doc = "Create a Timestamp from posix timestamp in seconds." },
    .{ .ml_name = "from_unix_nano", .ml_meth = py.cFunction(mFromUnixNano), .ml_flags = c.METH_CLASS | c.METH_O, .ml_doc = "Create a Timestamp from posix timestamp in nanoseconds." },
    .{ .ml_name = "from_datetime", .ml_meth = py.cFunction(mFromDatetime), .ml_flags = c.METH_CLASS | c.METH_O, .ml_doc = "Create a Timestamp from datetime with tzinfo." },
    .{ .ml_name = null, .ml_meth = null, .ml_flags = 0, .ml_doc = null },
};

const doc: [*:0]const u8 = "Timestamp represents the Timestamp extension type in msgpack++.";

var slots = [_]c.PyType_Slot{
    .{ .slot = c.Py_tp_new, .pfunc = py.slot(&new) },
    .{ .slot = c.Py_tp_dealloc, .pfunc = py.slot(&dealloc) },
    .{ .slot = c.Py_tp_repr, .pfunc = py.slot(&repr) },
    .{ .slot = c.Py_tp_hash, .pfunc = py.slot(&hash) },
    .{ .slot = c.Py_tp_richcompare, .pfunc = py.slot(&richcompare) },
    .{ .slot = c.Py_tp_getset, .pfunc = py.slot(&getset) },
    .{ .slot = c.Py_tp_methods, .pfunc = py.slot(&methods) },
    .{ .slot = c.Py_tp_doc, .pfunc = @ptrCast(@constCast(doc)) },
    .{ .slot = 0, .pfunc = null },
};

var spec = c.PyType_Spec{
    .name = "msgpackpp.Timestamp",
    .basicsize = @sizeOf(TimestampObject),
    .itemsize = 0,
    .flags = c.Py_TPFLAGS_DEFAULT | c.Py_TPFLAGS_BASETYPE,
    .slots = @ptrCast(&slots),
};

/// Creates the type and adds it to the module.
pub fn define(module: *py.Object, state: *State) py.Error!void {
    const type_: *py.Type = @ptrCast(@alignCast(try py.object(c.PyType_FromModuleAndSpec(module, &spec, null))));
    state.timestamp.take(py.asObject(type_));
    try lib.attach(type_, module);
    try py.status(c.PyModule_AddObjectRef(module, "Timestamp", py.asObject(type_)));
}
