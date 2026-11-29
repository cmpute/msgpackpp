//! `Unpacker`, and the functions `unpackb`, `unpack`, `loads`, and `load`.

const std = @import("std");
const py = @import("py.zig");
const c = py.c;
const lib = @import("lib.zig");
const State = lib.State;
const decode = @import("decode.zig");
const Decoder = decode.Decoder;
const Options = decode.Options;
const Stream = decode.Stream;

/// Everything an unpacker keeps. Its decoder points into it.
pub const UnpackerState = struct {
    options: Options,
    stream: Stream,
    decoder: Decoder,
    /// A call is unpacking, which may be running a hook. The decoder is
    /// one piece of state, so the hook must not use it meanwhile.
    busy: bool = false,

    fn deinit(self: *UnpackerState) void {
        self.decoder.deinit();
        self.stream.deinit();
        self.options.reset();
        py.allocator.destroy(self);
    }

    /// Drops what could make a cycle with the unpacker.
    fn clear(self: *UnpackerState) void {
        self.options.reset();
        self.decoder.clearFrames();
        self.decoder.pending = null;
    }
};

/// An instance: the object header and the state, which is Zig's own.
pub const UnpackerObject = extern struct {
    ob_base: py.Object,
    state: ?*UnpackerState = null,
};

fn cast(self: [*c]py.Object) *UnpackerObject {
    return @ptrCast(@alignCast(self));
}

fn stateOf(self: [*c]py.Object) py.Error!*UnpackerState {
    return cast(self).state orelse py.raise(py.dynamic.exc_runtime_error, "Unpacker is not initialized");
}

/// The state of the module behind an unpacker, which may be of a subclass.
fn moduleState(self: [*c]py.Object) py.Error!*State {
    return lib.stateOfClass(py.asObject(py.typeOf(@ptrCast(self))));
}

fn new(class: [*c]py.Object, args: [*c]py.Object, kwargs: [*c]py.Object) callconv(.c) [*c]py.Object {
    return c.PyType_GenericNew(@ptrCast(@alignCast(class)), args, kwargs);
}

fn init(self: [*c]py.Object, args: [*c]py.Object, kwargs: [*c]py.Object) callconv(.c) c_int {
    initialize(self, args, kwargs) catch |err| {
        _ = py.fail(err) catch {};
        return -1;
    };
    return 0;
}

/// The buffer of msgpack when `max_buffer_size` is 0.
const default_buffer_limit: usize = std.math.maxInt(c_int);

/// The defaults of msgpack: what is read from a file at a time, and the
/// length limits, which come from the buffer limit.
fn defaultReadSize(limit: usize) usize {
    return @min(limit, 1024 * 1024);
}

fn initialize(self: [*c]py.Object, args: [*c]py.Object, kwargs: [*c]py.Object) py.Error!void {
    const object = cast(self);
    if (object.state) |old| {
        if (old.busy) return py.raise(py.dynamic.exc_runtime_error, "Unpacker.__init__() cannot be called while unpacking is in progress");
        old.deinit();
    }
    object.state = null;

    var options = Options{};
    errdefer options.reset();
    var file_like = py.Owned{};
    errdefer file_like.clear();
    try decode.takeOptions(args, kwargs, "__init__", &options, &file_like);
    try decode.checkHooks(&options);

    // The limits of msgpack: the buffer bounds the lengths unless they
    // say otherwise, and the read size is bounded by the buffer.
    const limit = if (options.max_buffer_size == 0) default_buffer_limit else options.max_buffer_size;
    if (options.max_str_len == std.math.maxInt(usize)) options.max_str_len = limit;
    if (options.max_bin_len == std.math.maxInt(usize)) options.max_bin_len = limit;
    if (options.max_ext_len == std.math.maxInt(usize)) options.max_ext_len = limit;
    if (options.max_array_len == std.math.maxInt(usize)) options.max_array_len = limit;
    if (options.max_map_len == std.math.maxInt(usize)) options.max_map_len = limit / 2;
    if (options.read_size == 0) options.read_size = defaultReadSize(limit);
    if (options.read_size > limit) return py.valueError("read_size should be less or equal to max_buffer_size");

    const module = try moduleState(self);
    const state = py.allocator.create(UnpackerState) catch return error.OutOfMemory;
    state.* = .{
        .options = options,
        .stream = .{ .read_size = options.read_size, .file_like = file_like, .limit = options.max_buffer_size },
        .decoder = undefined,
    };
    state.decoder = Decoder.streaming(module, &state.options, &state.stream);
    object.state = state;
}

fn dealloc(self: [*c]py.Object) callconv(.c) void {
    c.PyObject_GC_UnTrack(self);
    const object = cast(self);
    if (object.state) |state| state.deinit();
    object.state = null;
    const type_ = py.typeOf(@ptrCast(self));
    // AArch64 keeps functions on four-byte boundaries, which the cast has
    // to say; x86-64 does not, which is why this compiles there without it.
    const free: ?*const fn (?*anyopaque) callconv(.c) void = @ptrCast(@alignCast(c.PyType_GetSlot(type_, c.Py_tp_free)));
    if (free) |f| f(@ptrCast(self));
    py.decref(py.asObject(type_));
}

fn visit(owned: *const py.Owned, visit_fn: c.visitproc, arg: ?*anyopaque) ?c_int {
    const object = owned.get() orelse return null;
    return visit_fn.?(object, arg);
}

fn traverse(self: [*c]py.Object, visit_fn: c.visitproc, arg: ?*anyopaque) callconv(.c) c_int {
    const state = cast(self).state orelse return 0;
    const owned = [_]*const py.Owned{
        &state.options.unicode_errors,
        &state.options.object_hook,
        &state.options.object_pairs_hook,
        &state.options.list_hook,
        &state.options.ext_hook,
        &state.stream.file_like,
        &state.stream.input,
    };
    for (owned) |reference| {
        if (visit(reference, visit_fn, arg)) |result| return result;
    }
    for (state.stream.pending.items) |chunk| {
        const result = visit_fn.?(chunk, arg);
        if (result != 0) return result;
    }
    for (state.decoder.frames.items) |*frame| {
        if (frame.container) |container| {
            const result = visit_fn.?(container, arg);
            if (result != 0) return result;
        }
        if (visit(&frame.key, visit_fn, arg)) |result| return result;
    }
    return 0;
}

fn clear(self: [*c]py.Object) callconv(.c) c_int {
    if (cast(self).state) |state| state.clear();
    return 0;
}

// Methods

/// Raises the exception of the module that the field `name` of the state
/// holds.
fn fail(state: *UnpackerState, comptime name: []const u8, message: [*:0]const u8) py.Error {
    c.PyErr_SetString(@field(state.decoder.state, name).get().?, message);
    return error.Python;
}

fn stopIteration(message: [*:0]const u8) py.Error {
    c.PyErr_SetString(py.dynamic.exc_stop_iteration, message);
    return error.Python;
}

/// What "no more data" means: `OutOfData` for a call, and the end of the
/// iteration for `next`.
fn noMoreData(state: *UnpackerState, iterating: bool) py.Error {
    if (iterating) return stopIteration("No more data to unpack.");
    return fail(state, "out_of_data", "No more data to unpack.");
}

/// Forbids a call while another one is unpacking.
fn enter(state: *UnpackerState, message: [*:0]const u8) py.Error!void {
    if (state.busy) return py.raise(py.dynamic.exc_runtime_error, message);
    state.busy = true;
}

const recursive = "Unpacker cannot be called recursively while unpacking is in progress";

/// Calls a method of the unpacker with the state, and leaves it when the
/// call is done, however it ends.
fn withState(self: [*c]py.Object, comptime message: [*:0]const u8, comptime run: fn (state: *UnpackerState, self: [*c]py.Object) py.Error!*py.Object) [*c]py.Object {
    const state = stateOf(self) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
    enter(state, message) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
    defer state.busy = false;
    return run(state, self) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn mFeed(self: [*c]py.Object, data: [*c]py.Object) callconv(.c) [*c]py.Object {
    return feed(self, @ptrCast(data)) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn feed(self: [*c]py.Object, data: *py.Object) py.Error!*py.Object {
    const state = try stateOf(self);
    try enter(state, "Unpacker.feed() cannot be called while unpacking is in progress");
    defer state.busy = false;
    if (state.stream.file_like.get() != null) {
        return py.raise(py.dynamic.exc_assertion_error, "unpacker.feed() is not be able to use with `file_like`.");
    }
    if (!py.isA(data, py.dynamic.bytes_type) and !py.isA(data, py.dynamic.bytearray_type) and !py.isA(data, py.dynamic.memoryview_type)) {
        const name = try py.typeNameOf(data);
        defer py.decref(name);
        return py.formatError(py.dynamic.exc_type_error, "a bytes-like object is required, not '%s'", try py.utf8(name));
    }
    const chunk = try py.bytesOfAny(data);
    const size = py.sizeOf(chunk) catch |err| {
        py.decref(chunk);
        return err;
    };
    // What waits for the unpacker is bounded.
    const limit = state.stream.limit;
    if (limit != 0 and state.stream.waiting(&state.decoder) + size > limit) {
        py.decref(chunk);
        return fail(state, "buffer_full", "");
    }
    state.stream.pending.append(py.allocator, chunk) catch |err| {
        py.decref(chunk);
        return py.fail(err);
    };
    state.stream.pending_bytes += size;
    return py.kept(py.none());
}

/// `unpack()` or `next()`. `iterating` tells which one asks.
fn unpackValue(self: [*c]py.Object, iterating: bool) py.Error!*py.Object {
    const state = try stateOf(self);
    try enter(state, recursive);
    defer state.busy = false;
    return state.decoder.next() catch |err| switch (err) {
        error.NoMoreData => return noMoreData(state, iterating),
        else => |other| return other,
    };
}

fn mUnpack(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return unpackValue(self, false) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn mNext(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return unpackValue(self, true) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn mIter(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    py.incref(self);
    return self;
}

fn runSkip(state: *UnpackerState, _: [*c]py.Object) py.Error!*py.Object {
    state.decoder.skip() catch |err| switch (err) {
        error.NoMoreData => return noMoreData(state, false),
        else => |other| return other,
    };
    return py.kept(py.none());
}

fn mSkip(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return withState(self, recursive, runSkip);
}

fn runReadHeader(state: *UnpackerState, comptime is_map: bool) py.Error!*py.Object {
    const count = state.decoder.readHeader(is_map) catch |err| switch (err) {
        error.NoMoreData => return noMoreData(state, false),
        else => |other| return other,
    };
    return py.intFromSize(count);
}

fn mReadArrayHeader(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return withState(self, recursive, runReadArrayHeader);
}

fn runReadArrayHeader(state: *UnpackerState, _: [*c]py.Object) py.Error!*py.Object {
    return runReadHeader(state, false);
}

fn mReadMapHeader(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return withState(self, recursive, runReadMapHeader);
}

fn runReadMapHeader(state: *UnpackerState, _: [*c]py.Object) py.Error!*py.Object {
    return runReadHeader(state, true);
}

fn mReadBytes(self: [*c]py.Object, count: [*c]py.Object) callconv(.c) [*c]py.Object {
    return readBytes(self, @ptrCast(count)) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn readBytes(self: [*c]py.Object, count: *py.Object) py.Error!*py.Object {
    const state = try stateOf(self);
    try enter(state, "Unpacker.read_bytes() cannot be called while unpacking is in progress");
    defer state.busy = false;
    if (!py.isA(count, py.dynamic.long_type)) return py.typeError("an integer is required");
    const n = c.PyLong_AsSsize_t(count);
    if (n < 0) {
        if (c.PyErr_Occurred() != null) return error.Python;
        return py.valueError("read_bytes() argument must be non-negative");
    }
    return state.decoder.readBytes(@intCast(n)) catch |err| switch (err) {
        error.NoMoreData => return noMoreData(state, false),
        else => |other| return other,
    };
}

fn mTell(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return tell(self) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn tell(self: [*c]py.Object) py.Error!*py.Object {
    const state = try stateOf(self);
    return py.intFromUnsigned(state.decoder.tell());
}

var methods = [_]c.PyMethodDef{
    .{ .ml_name = "feed", .ml_meth = py.cFunction(mFeed), .ml_flags = c.METH_O, .ml_doc = "feed(data)" },
    .{ .ml_name = "unpack", .ml_meth = py.cFunction(mUnpack), .ml_flags = c.METH_NOARGS, .ml_doc = "unpack()" },
    .{ .ml_name = "__next__", .ml_meth = py.cFunction(mNext), .ml_flags = c.METH_NOARGS, .ml_doc = null },
    .{ .ml_name = "__iter__", .ml_meth = py.cFunction(mIter), .ml_flags = c.METH_NOARGS, .ml_doc = null },
    .{ .ml_name = "skip", .ml_meth = py.cFunction(mSkip), .ml_flags = c.METH_NOARGS, .ml_doc = "skip()" },
    .{ .ml_name = "read_array_header", .ml_meth = py.cFunction(mReadArrayHeader), .ml_flags = c.METH_NOARGS, .ml_doc = "read_array_header()" },
    .{ .ml_name = "read_map_header", .ml_meth = py.cFunction(mReadMapHeader), .ml_flags = c.METH_NOARGS, .ml_doc = "read_map_header()" },
    .{ .ml_name = "read_bytes", .ml_meth = py.cFunction(mReadBytes), .ml_flags = c.METH_O, .ml_doc = "read_bytes(count)" },
    .{ .ml_name = "tell", .ml_meth = py.cFunction(mTell), .ml_flags = c.METH_NOARGS, .ml_doc = "tell()" },
    .{ .ml_name = null, .ml_meth = null, .ml_flags = 0, .ml_doc = null },
};

const doc: [*:0]const u8 = "Streaming unpacker.";

var slots = [_]c.PyType_Slot{
    .{ .slot = c.Py_tp_new, .pfunc = py.slot(&new) },
    .{ .slot = c.Py_tp_init, .pfunc = py.slot(&init) },
    .{ .slot = c.Py_tp_dealloc, .pfunc = py.slot(&dealloc) },
    .{ .slot = c.Py_tp_traverse, .pfunc = py.slot(&traverse) },
    .{ .slot = c.Py_tp_clear, .pfunc = py.slot(&clear) },
    .{ .slot = c.Py_tp_methods, .pfunc = py.slot(&methods) },
    .{ .slot = c.Py_tp_iter, .pfunc = py.slot(&mIter) },
    .{ .slot = c.Py_tp_iternext, .pfunc = py.slot(&mNext) },
    .{ .slot = c.Py_tp_doc, .pfunc = @ptrCast(@constCast(doc)) },
    .{ .slot = 0, .pfunc = null },
};

var spec = c.PyType_Spec{
    .name = "msgpackpp.Unpacker",
    .basicsize = @sizeOf(UnpackerObject),
    .itemsize = 0,
    .flags = c.Py_TPFLAGS_DEFAULT | c.Py_TPFLAGS_BASETYPE | c.Py_TPFLAGS_HAVE_GC,
    .slots = @ptrCast(&slots),
};

// Module functions

fn fUnpackb(module: [*c]py.Object, args: [*c]py.Object, kwargs: [*c]py.Object) callconv(.c) [*c]py.Object {
    return unpackFunction(@ptrCast(module), args, kwargs, false) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn fUnpack(module: [*c]py.Object, args: [*c]py.Object, kwargs: [*c]py.Object) callconv(.c) [*c]py.Object {
    return unpackFunction(@ptrCast(module), args, kwargs, true) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

/// `unpackb(packed, **options)`, or `unpack(file_like, **options)`, which
/// reads the whole file and unpacks the one object that it holds.
fn unpackFunction(module: *py.Object, args: [*c]py.Object, kwargs: [*c]py.Object, from_file: bool) py.Error!*py.Object {
    const state = lib.stateOf(module);
    const name: [*:0]const u8 = if (from_file) "unpack" else "unpackb";
    const given = try py.sizeOf(args);
    if (given != 1) {
        _ = c.PyErr_Format(py.dynamic.exc_type_error, "%s() takes exactly 1 argument (%d given)", name, @as(c_int, @intCast(given)));
        return error.Python;
    }
    var source = try py.tupleItem(args, 0);
    if (from_file) {
        // As msgpack does: the file is read at once, so that extra data
        // is found.
        source = try py.callMethod(source, "read", .{});
    }

    // The options are keywords, and those of a stream are not for a
    // one-shot call.
    inline for (.{ "file_like", "read_size", "max_buffer_size" }) |stream_option| {
        if (kwargs != null and c.PyDict_GetItemString(kwargs, stream_option) != null) {
            return py.formatErrorPair(py.dynamic.exc_type_error, "%s() got an unexpected keyword argument '%s'", name, stream_option);
        }
    }
    const empty = try py.tupleNew(0);
    defer py.decref(empty);
    var options = Options{};
    defer options.reset();
    var file_like = py.Owned{};
    defer file_like.clear();
    try decode.takeOptions(empty, kwargs, name, &options, &file_like);
    try decode.checkHooks(&options);

    if (!py.isA(source, py.dynamic.bytes_type) and !py.isA(source, py.dynamic.bytearray_type) and !py.isA(source, py.dynamic.memoryview_type)) {
        const type_name = try py.typeNameOf(source);
        defer py.decref(type_name);
        return py.formatError(py.dynamic.exc_type_error, "a bytes-like object is required, not '%s'", try py.utf8(type_name));
    }
    const bytes = try py.bytesOfAny(source);
    defer py.decref(bytes);
    return decode.unpackComplete(state, &options, try py.bytesOf(bytes), 0) catch |err| switch (err) {
        error.NoMoreData => return py.valueError("Unpack failed: incomplete input"),
        else => |other| return other,
    };
}

var module_methods = [_]c.PyMethodDef{
    .{ .ml_name = "unpackb", .ml_meth = py.cFunction(fUnpackb), .ml_flags = c.METH_VARARGS | c.METH_KEYWORDS, .ml_doc = "unpackb(packed, **options)\n\nDeserialize one object from bytes." },
    .{ .ml_name = "unpack", .ml_meth = py.cFunction(fUnpack), .ml_flags = c.METH_VARARGS | c.METH_KEYWORDS, .ml_doc = "unpack(file_like, **options)\n\nDeserialize one object from a file." },
    .{ .ml_name = null, .ml_meth = null, .ml_flags = 0, .ml_doc = null },
};

/// Creates the type and the functions, and adds them to the module.
pub fn define(module: *py.Object, state: *State) py.Error!void {
    const type_: *py.Type = @ptrCast(@alignCast(try py.object(c.PyType_FromModuleAndSpec(module, &spec, null))));
    state.unpacker.take(py.asObject(type_));
    try lib.attach(type_, module);
    try py.status(c.PyModule_AddObjectRef(module, "Unpacker", py.asObject(type_)));

    try py.status(c.PyModule_AddFunctions(module, &module_methods));
    // msgpack has a second name for each.
    inline for (.{ .{ "loads", "unpackb" }, .{ "load", "unpack" } }) |pair| {
        const function = try py.attr(module, pair[1]);
        defer py.decref(function);
        try py.status(c.PyModule_AddObjectRef(module, pair[0], function));
    }
}
