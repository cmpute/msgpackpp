//! `ExtType`: an extension value, a type code and its payload.
//!
//! The codes from 0 to 127 are for applications. The negative ones are the
//! types of the specification; one that the module does not decode is an
//! `ExtType` too, so that it passes through unchanged.

const std = @import("std");
const py = @import("py.zig");
const c = py.c;
const State = @import("lib.zig").State;

/// An instance. `data` is always a bytes object.
pub const ExtObject = extern struct {
    ob_base: py.Object,
    code: i8,
    data: ?*py.Object = null,
};

fn cast(self: [*c]py.Object) *ExtObject {
    return @ptrCast(@alignCast(self));
}

/// Reads the code and the data of an `ExtType`. Both refer to `o`.
pub fn parts(o: *py.Object) struct { code: i8, data: *py.Object } {
    const ext = cast(o);
    return .{ .code = ext.code, .data = ext.data.? };
}

/// Makes an `ExtType` of `type_`, which is this type or a subclass of it.
pub fn create(type_: *py.Type, code: i8, data: *py.Object) py.Error!*py.Object {
    const instance = try py.object(c.PyType_GenericNew(type_, null, null));
    const ext = cast(instance);
    ext.code = code;
    ext.data = data;
    py.incref(data);
    return instance;
}

// Construction

const arg_names = [_][*:0]const u8{ "code", "data" };

fn new(type_: [*c]py.Object, args: [*c]py.Object, kwargs: [*c]py.Object) callconv(.c) [*c]py.Object {
    return make(type_, args, kwargs) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn make(type_: [*c]py.Object, args: [*c]py.Object, kwargs: [*c]py.Object) py.Error!*py.Object {
    const class: *py.Type = @ptrCast(@alignCast(type_));
    var given = [2]?*py.Object{ null, null };
    try py.arguments(args, kwargs, "ExtType", &arg_names, &given);
    const code_object = given[0] orelse return py.typeError("ExtType() missing required argument 'code'");
    const data = given[1] orelse return py.typeError("ExtType() missing required argument 'data'");
    return create(class, try codeOf(code_object), try dataOf(data));
}

/// The code of an `ExtType` from an int, which has to be in range.
fn codeOf(code_object: *py.Object) py.Error!i8 {
    if (!py.isA(code_object, py.dynamic.long_type)) return py.typeError("code must be int");
    const code = c.PyLong_AsLong(code_object);
    if (code == -1 and c.PyErr_Occurred() != null) return error.Python;
    if (code < -128 or code > 127) return py.valueError("code must be -128~127");
    return @intCast(code);
}

/// The payload of an `ExtType`, which has to be bytes.
fn dataOf(data: *py.Object) py.Error!*py.Object {
    if (!py.isA(data, py.dynamic.bytes_type)) return py.typeError("data must be bytes");
    return data;
}

// Life cycle

fn dealloc(self: [*c]py.Object) callconv(.c) void {
    const ext = cast(self);
    py.decrefOpt(ext.data);
    ext.data = null;
    const type_ = py.typeOf(@ptrCast(self));
    // AArch64 keeps functions on four-byte boundaries, which the cast has
    // to say; x86-64 does not, which is why this compiles there without it.
    const free: ?*const fn (?*anyopaque) callconv(.c) void = @ptrCast(@alignCast(c.PyType_GetSlot(type_, c.Py_tp_free)));
    if (free) |f| f(@ptrCast(self));
    py.decref(py.asObject(type_));
}

// Attributes

fn getCode(self: [*c]py.Object, _: ?*anyopaque) callconv(.c) [*c]py.Object {
    return c.PyLong_FromLong(@intCast(cast(self).code));
}

fn getData(self: [*c]py.Object, _: ?*anyopaque) callconv(.c) [*c]py.Object {
    const data = cast(self).data.?;
    py.incref(data);
    return data;
}

// The attributes can be set, as on any class of msgpack.

fn setCode(self: [*c]py.Object, value: [*c]py.Object, _: ?*anyopaque) callconv(.c) c_int {
    const code = codeOf(@ptrCast(value)) catch |err| {
        _ = py.fail(err) catch {};
        return -1;
    };
    cast(self).code = code;
    return 0;
}

fn setData(self: [*c]py.Object, value: [*c]py.Object, _: ?*anyopaque) callconv(.c) c_int {
    const data = dataOf(@ptrCast(value)) catch |err| {
        _ = py.fail(err) catch {};
        return -1;
    };
    const ext = cast(self);
    py.incref(data);
    py.decrefOpt(ext.data);
    ext.data = data;
    return 0;
}

var getset = [_]c.PyGetSetDef{
    .{ .name = "code", .get = getCode, .set = setCode, .doc = "The type code, from -128 to 127.", .closure = null },
    .{ .name = "data", .get = getData, .set = setData, .doc = "The payload, as bytes.", .closure = null },
    .{ .name = null, .get = null, .set = null, .doc = null, .closure = null },
};

// Comparison, hashing, text

fn repr(self: [*c]py.Object) callconv(.c) [*c]py.Object {
    const ext = cast(self);
    return c.PyUnicode_FromFormat("ExtType(code=%d, data=%R)", @as(c_int, ext.code), ext.data.?);
}

fn hash(self: [*c]py.Object) callconv(.c) c.Py_hash_t {
    const ext = cast(self);
    const data_hash = c.PyObject_Hash(ext.data.?);
    if (data_hash == -1) return -1;
    const multiplier: c.Py_hash_t = @bitCast(@as(u64, 0x9E3779B97F4A7C15));
    const mixed: c.Py_hash_t = data_hash ^ (@as(c.Py_hash_t, ext.code) *% multiplier);
    return if (mixed == -1) -2 else mixed;
}

fn richcompare(self: [*c]py.Object, other: [*c]py.Object, operation: c_int) callconv(.c) [*c]py.Object {
    return compare(self, other, operation) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

/// Whether `o` is an `ExtType`, or an instance of a subclass of it: such a
/// type has the attributes of `ExtType`, wherever the class came from.
pub fn isInstance(o: *py.Object) bool {
    const attributes = c.PyType_GetSlot(py.typeOf(o), c.Py_tp_getset) orelse return false;
    return @intFromPtr(attributes) == @intFromPtr(&getset);
}

fn compare(self: *py.Object, other: *py.Object, operation: c_int) py.Error!*py.Object {
    if (operation != c.Py_EQ and operation != c.Py_NE) return py.kept(py.notImplemented());
    if (!isInstance(other)) return py.kept(py.notImplemented());

    const a = parts(self);
    const b = parts(other);
    var equal = a.code == b.code;
    if (equal) {
        const same = c.PyObject_RichCompareBool(a.data, b.data, c.Py_EQ);
        if (same < 0) return error.Python;
        equal = same != 0;
    }
    return py.kept(py.boolOf(if (operation == c.Py_EQ) equal else !equal));
}

const doc: [*:0]const u8 = "ExtType represents ext type in msgpack++.";

var slots = [_]c.PyType_Slot{
    .{ .slot = c.Py_tp_new, .pfunc = py.slot(&new) },
    .{ .slot = c.Py_tp_dealloc, .pfunc = py.slot(&dealloc) },
    .{ .slot = c.Py_tp_repr, .pfunc = py.slot(&repr) },
    .{ .slot = c.Py_tp_hash, .pfunc = py.slot(&hash) },
    .{ .slot = c.Py_tp_richcompare, .pfunc = py.slot(&richcompare) },
    .{ .slot = c.Py_tp_getset, .pfunc = py.slot(&getset) },
    .{ .slot = c.Py_tp_doc, .pfunc = @ptrCast(@constCast(doc)) },
    .{ .slot = 0, .pfunc = null },
};

var spec = c.PyType_Spec{
    .name = "msgpackpp.ExtType",
    .basicsize = @sizeOf(ExtObject),
    .itemsize = 0,
    .flags = c.Py_TPFLAGS_DEFAULT | c.Py_TPFLAGS_BASETYPE,
    .slots = @ptrCast(&slots),
};

/// Creates the type and adds it to the module.
pub fn define(module: *py.Object, state: *State) py.Error!void {
    const type_: *py.Type = @ptrCast(@alignCast(try py.object(c.PyType_FromModuleAndSpec(module, &spec, null))));
    state.ext_type.take(py.asObject(type_));
    try @import("lib.zig").attach(type_, module);
    try py.status(c.PyModule_AddObjectRef(module, "ExtType", py.asObject(type_)));
}
