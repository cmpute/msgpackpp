//! The exceptions of the module, in a submodule `msgpackpp.exceptions`.
//!
//! They mirror the hierarchy of msgpack, whose names and bases are these:
//!
//!   UnpackException(Exception)
//!     BufferFull, OutOfData
//!     FormatError(ValueError, UnpackException)
//!     StackError(ValueError, UnpackException)
//!   ExtraData(ValueError)
//!
//! msgpack also has `PackException`, `PackValueError`, `PackOverflowError`
//! and `UnpackValueError`, which are the builtins `Exception`, `ValueError`,
//! `OverflowError` and `ValueError` there.

const std = @import("std");
const py = @import("py.zig");
const c = py.c;
const State = @import("lib.zig").State;

const submodule_name = "msgpackpp.exceptions";

/// Makes a class with `type(name, bases, dict)`.
fn makeClass(name: [*:0]const u8, bases: []const *py.Object, doc: ?[*:0]const u8) py.Error!*py.Object {
    const dict = try py.dictNew();
    defer py.decref(dict);

    const module_name = try py.str(submodule_name);
    defer py.decref(module_name);
    const module_key = try py.object(c.PyUnicode_InternFromString("__module__"));
    defer py.decref(module_key);
    try py.dictSet(dict, module_key, module_name);
    if (doc) |text| {
        const doc_key = try py.object(c.PyUnicode_InternFromString("__doc__"));
        defer py.decref(doc_key);
        const doc_value = try py.strZ(text);
        defer py.decref(doc_value);
        try py.dictSet(dict, doc_key, doc_value);
    }

    const name_object = try py.str(std.mem.span(name));
    defer py.decref(name_object);
    const bases_tuple = try py.tupleNew(bases.len);
    defer py.decref(bases_tuple);
    for (bases, 0..) |base, i| {
        py.incref(base);
        _ = c.PyTuple_SetItem(bases_tuple, @intCast(i), base);
    }
    return py.call(py.asObject(py.dynamic.type_type), .{ name_object, bases_tuple, dict });
}

fn builtin(name: [*:0]const u8) py.Error!*py.Object {
    const builtins = try py.object(c.PyImport_ImportModule("builtins"));
    defer py.decref(builtins);
    return py.attr(builtins, name);
}

/// Creates the exceptions, the submodule that holds them, and the names of
/// the main module that refer to them.
pub fn define(module: *py.Object, state: *State) py.Error!void {
    const exception = try builtin("Exception");
    defer py.decref(exception);
    const value_error = py.dynamic.exc_value_error;
    const unpack_exception = &state.unpack_exception;

    unpack_exception.take(try makeClass("UnpackException", &.{exception}, "Base class for some exceptions raised while unpacking."));
    state.buffer_full.take(try makeClass("BufferFull", &.{unpack_exception.get().?}, null));
    state.out_of_data.take(try makeClass("OutOfData", &.{unpack_exception.get().?}, null));
    state.format_error.take(try makeClass("FormatError", &.{ value_error, unpack_exception.get().? }, "Invalid msgpack format"));
    state.stack_error.take(try makeClass("StackError", &.{ value_error, unpack_exception.get().? }, "Too nested"));
    state.extra_data.take(try makeClass("ExtraData", &.{value_error}, "ExtraData is raised when there is trailing data."));

    const submodule = try py.object(c.PyModule_New(submodule_name));
    defer py.decref(submodule);
    try py.status(c.PyModule_AddObjectRef(submodule, "UnpackException", unpack_exception.get().?));
    try py.status(c.PyModule_AddObjectRef(submodule, "BufferFull", state.buffer_full.get().?));
    try py.status(c.PyModule_AddObjectRef(submodule, "OutOfData", state.out_of_data.get().?));
    try py.status(c.PyModule_AddObjectRef(submodule, "FormatError", state.format_error.get().?));
    try py.status(c.PyModule_AddObjectRef(submodule, "StackError", state.stack_error.get().?));
    try py.status(c.PyModule_AddObjectRef(submodule, "ExtraData", state.extra_data.get().?));
    // The names msgpack has for the builtins it raises while packing.
    try py.status(c.PyModule_AddObjectRef(submodule, "PackException", exception));
    try py.status(c.PyModule_AddObjectRef(submodule, "PackValueError", value_error));
    try py.status(c.PyModule_AddObjectRef(submodule, "PackOverflowError", py.dynamic.exc_overflow_error));
    try py.status(c.PyModule_AddObjectRef(submodule, "UnpackValueError", value_error));

    // `import msgpackpp.exceptions` finds the submodule through sys.modules.
    const modules = c.PyImport_GetModuleDict();
    const path = try py.str(submodule_name);
    defer py.decref(path);
    try py.dictSet(modules, path, submodule);

    try py.status(c.PyModule_AddObjectRef(module, "exceptions", submodule));
    try py.status(c.PyModule_AddObjectRef(module, "PackException", exception));
    try py.status(c.PyModule_AddObjectRef(module, "PackValueError", value_error));
    try py.status(c.PyModule_AddObjectRef(module, "PackOverflowError", py.dynamic.exc_overflow_error));
    try py.status(c.PyModule_AddObjectRef(module, "UnpackValueError", value_error));
    try py.status(c.PyModule_AddObjectRef(module, "UnpackException", unpack_exception.get().?));
    try py.status(c.PyModule_AddObjectRef(module, "BufferFull", state.buffer_full.get().?));
    try py.status(c.PyModule_AddObjectRef(module, "OutOfData", state.out_of_data.get().?));
    try py.status(c.PyModule_AddObjectRef(module, "FormatError", state.format_error.get().?));
    try py.status(c.PyModule_AddObjectRef(module, "StackError", state.stack_error.get().?));
    try py.status(c.PyModule_AddObjectRef(module, "ExtraData", state.extra_data.get().?));
}
