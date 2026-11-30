//! The `msgpackpp` extension module.
//!
//! Everything is defined here, in Zig: the functions, the types, and the
//! exceptions. The module keeps its state per interpreter.

const std = @import("std");
const py = @import("py.zig");
const c = py.c;

const exceptions = @import("exceptions.zig");

/// The type codes of the official extensions, which the wrapper writes and reads.
pub const ExtMarker = @import("msgpackpp").ExtMarker;

/// What the module keeps between calls: its types, its exceptions, and the
/// classes of other modules that it uses.
pub const State = struct {
    unpack_exception: py.Owned = .{},
    buffer_full: py.Owned = .{},
    out_of_data: py.Owned = .{},
    format_error: py.Owned = .{},
    stack_error: py.Owned = .{},
    extra_data: py.Owned = .{},

    // Types.
    ext_type: py.Owned = .{},
    timestamp: py.Owned = .{},
    packer: py.Owned = .{},
    unpacker: py.Owned = .{},

    // Classes of other modules, which are imported on first use.
    decimal_type: py.Owned = .{},
    fraction_type: py.Owned = .{},
    array_type: py.Owned = .{},
    datetime_type: py.Owned = .{},
    date_type: py.Owned = .{},
    /// The Unix epoch as an aware `datetime`, which dates the datetimes
    /// that the packer writes.
    epoch: py.Owned = .{},
};

/// The class `name` of the module `module_name`, which is imported on
/// first use and kept in the field `slot` of the state. The result is
/// borrowed.
pub fn imported(state: *State, comptime slot: []const u8, module_name: [*:0]const u8, name: [*:0]const u8) py.Error!*py.Object {
    if (@field(state, slot).get()) |class| return class;
    const module = try py.object(c.PyImport_ImportModule(module_name));
    defer py.decref(module);
    const class = try py.attr(module, name);
    @field(state, slot).take(class);
    return class;
}

/// `datetime.datetime(1970, 1, 1, tzinfo=datetime.timezone.utc)`, which
/// is made on first use. The result is borrowed.
pub fn epoch(state: *State) py.Error!*py.Object {
    if (state.epoch.get()) |value| return value;
    const class = try imported(state, "datetime_type", "datetime", "datetime");
    const module = try py.object(c.PyImport_ImportModule("datetime"));
    defer py.decref(module);
    const timezone = try py.attr(module, "timezone");
    defer py.decref(timezone);
    const utc = try py.attr(timezone, "utc");
    defer py.decref(utc);
    const year = try py.intFrom(1970);
    defer py.decref(year);
    const one = try py.intFrom(1);
    defer py.decref(one);
    const value = try py.callKw(class, .{ .year = year, .month = one, .day = one }, .{ .tzinfo = utc });
    state.epoch.take(value);
    return value;
}

/// The state of the module that `module` is.
pub fn stateOf(module: *py.Object) *State {
    return @ptrCast(@alignCast(c.PyModule_GetState(module).?));
}

/// The attribute through which a type of the module holds the module, so
/// that a subclass made in Python finds it through its bases.
const module_attribute = "_msgpackpp_module";

/// Links a type that was made with `module` to it.
pub fn attach(type_: *py.Type, module: *py.Object) py.Error!void {
    try py.status(c.PyObject_SetAttrString(py.asObject(type_), module_attribute, module));
}

/// The module behind a class of the module, or behind a subclass of one.
/// The result is borrowed.
pub fn moduleOfClass(class: *py.Object) py.Error!*py.Object {
    const type_: *py.Type = @ptrCast(@alignCast(class));
    const module = c.PyType_GetModule(type_);
    if (module != null) return module;
    // A subclass made in Python has no module of its own; it has the
    // attribute of its base instead.
    c.PyErr_Clear();
    return py.attr(class, module_attribute);
}

/// The state of the module behind a class of the module or a subclass.
pub fn stateOfClass(class: *py.Object) py.Error!*State {
    return stateOf(try moduleOfClass(class));
}

/// A build for the whole API of one CPython has the layout of that version
/// in it, and does not load into another one. The limited API has no such
/// layout, and its build goes with every interpreter from the minimum on.
fn checkInterpreter() py.Error!void {
    if (!py.full_api) return;
    const running: [*:0]const u8 = @ptrCast(c.Py_GetVersion());
    const built = std.fmt.comptimePrint("{d}.{d}", .{ c.PY_MAJOR_VERSION, c.PY_MINOR_VERSION });
    if (std.mem.startsWith(u8, std.mem.span(running), built)) return;
    return py.formatErrorPair(py.dynamic.exc_import_error, "msgpackpp was built for CPython %s, and this is Python %s", built, std.mem.span(running));
}

fn exec(module: *py.Object) py.Error!void {
    try checkInterpreter();
    py.initDynamic();
    const state = stateOf(module);
    try exceptions.define(module, state);
    try @import("ext_type.zig").define(module, state);
    try @import("timestamp.zig").define(module, state);
    try @import("pack.zig").define(module, state);
    try @import("unpack.zig").define(module, state);
    try defineExt(module, state);

    const version = try py.tupleNew(3);
    defer py.decref(version);
    inline for (.{ 0, 1, 0 }, 0..) |part, i| {
        const number = try py.intFrom(part);
        _ = c.PyTuple_SetItem(version, @intCast(i), number);
    }
    // Whether this is the build with the whole API of one CPython, which
    // tests and the packaging can tell from the file name as well.
    try py.status(c.PyModule_AddObjectRef(module, "_full_api", py.boolOf(py.full_api)));
    try py.status(c.PyModule_AddObjectRef(module, "version", version));
    try py.status(c.PyModule_AddObjectRef(module, "__version__", try py.strZ(version_text)));
}

const version_text = "0.1.0";

/// `msgpackpp.ext` holds `ExtType` and `Timestamp`, as msgpack does.
fn defineExt(module: *py.Object, state: *State) py.Error!void {
    const submodule = try py.object(c.PyModule_New("msgpackpp.ext"));
    defer py.decref(submodule);
    try py.status(c.PyModule_AddObjectRef(submodule, "ExtType", state.ext_type.get().?));
    try py.status(c.PyModule_AddObjectRef(submodule, "Timestamp", state.timestamp.get().?));

    const path = try py.strZ("msgpackpp.ext");
    defer py.decref(path);
    try py.dictSet(c.PyImport_GetModuleDict(), path, submodule);
    try py.status(c.PyModule_AddObjectRef(module, "ext", submodule));
}

fn execSlot(module: [*c]py.Object) callconv(.c) c_int {
    exec(py.object(module) catch return -1) catch |err| {
        _ = py.fail(err) catch {};
        return -1;
    };
    return 0;
}

/// The blocks of the module's allocator that are live, in a Debug build.
/// DEBUG: switches the per-pointer reference accounting on and off.
fn fRefLedger(module: [*c]py.Object, args: [*c]py.Object) callconv(.c) [*c]py.Object {
    _ = module;
    const on = c.PyObject_IsTrue(@ptrCast(args)) == 1;
    py.tracking(on);
    return py.boolOf(on);
}

/// DEBUG: the imbalanced pointers of the ledger, as (delta, type) pairs.
/// A pointer with a negative delta is likely freed, and only the delta is
/// reported; a positive one is alive, and its type name comes with it.
fn fRefLeaks(module: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    _ = module;
    const list = py.listNew(0) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
    if (py.closed_ledger) |*map| {
        // The names of the types, resolved once per type for the dump.
        var names = std.AutoHashMap(*py.Type, ?*py.Object).init(py.allocator);
        defer {
            var it = names.iterator();
            while (it.next()) |name_entry| py.decrefOpt(name_entry.value_ptr.*);
            names.deinit();
        }
        var iterator = map.iterator();
        while (iterator.next()) |entry| {
            const value = entry.value_ptr.*;
            if (value.delta == 0) continue;
            const pair = py.tupleNew(2) catch continue;
            const delta_object = py.intFrom(value.delta) catch continue;
            _ = c.PyTuple_SetItem(pair, 0, delta_object);
            var label: ?*py.Object = null;
            if (value.type_ptr) |type_ptr| {
                const slot = names.getOrPut(type_ptr) catch null;
                if (slot) |got| {
                    if (!got.found_existing) {
                        got.value_ptr.* = py.attr(py.asObject(type_ptr), "__name__") catch blk: {
                            c.PyErr_Clear();
                            break :blk null;
                        };
                    }
                    label = got.value_ptr.*;
                }
            }
            const name_object = if (label) |lm| lm else py.strZ("?") catch {
                py.decref(pair);
                continue;
            };
            _ = c.PyTuple_SetItem(pair, 1, py.kept(name_object));
            _ = c.PyList_Append(list, pair);
            py.decref(pair);
        }
    }
    return list;
}

fn fNoneCounts(_: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    const pair = py.tupleNew(2) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
    _ = c.PyTuple_SetItem(pair, 0, py.intFromSize(py.none_increfs) catch null);
    _ = c.PyTuple_SetItem(pair, 1, py.intFromSize(py.none_decrefs) catch null);
    return pair;
}

fn fLiveAllocations(_: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return py.intFromSize(py.liveAllocations()) catch {
        _ = py.fail(error.OutOfMemory) catch {};
        return null;
    };
}

var methods = [_]c.PyMethodDef{
    .{ .ml_name = "_ref_ledger", .ml_meth = py.cFunction(fRefLedger), .ml_flags = c.METH_O, .ml_doc = "_ref_ledger(on)" },
    .{ .ml_name = "_ref_leaks", .ml_meth = py.cFunction(fRefLeaks), .ml_flags = c.METH_NOARGS, .ml_doc = "_ref_leaks()" },
    .{ .ml_name = "_none_counts", .ml_meth = py.cFunction(fNoneCounts), .ml_flags = c.METH_NOARGS, .ml_doc = "_none_counts()" },
    .{ .ml_name = "_live_allocations", .ml_meth = py.cFunction(fLiveAllocations), .ml_flags = c.METH_NOARGS, .ml_doc = "_live_allocations()" },
    .{ .ml_name = null, .ml_meth = null, .ml_flags = 0, .ml_doc = null },
};

var slots = [_]c.PyModuleDef_Slot{
    .{ .slot = c.Py_mod_exec, .value = @ptrCast(@constCast(&execSlot)) },
    .{ .slot = 0, .value = null },
};

const module_def = c.PyModuleDef{
    .m_name = "msgpackpp",
    .m_doc = "MessagePack++: a serializer and deserializer for Python.",
    .m_size = @sizeOf(State),
    .m_methods = @ptrCast(&methods),
    .m_slots = @ptrCast(&slots),
};

/// `PyModuleDef_Init` fills the object header in, so the definition is a
/// variable.
var definition = module_def;

pub export fn PyInit_msgpackpp() [*c]py.Object {
    const result = c.PyModuleDef_Init(&definition);
    return result;
}
