//! Serialization of Python objects: `Packer`, `packb`, and `pack`.
//!
//! A value is written without recursion. What is left to write sits on a
//! work stack, and the elements of a container come from a snapshot of it,
//! which keeps them alive. So the depth is bounded by the recursion limit
//! of the interpreter, as it is in msgpack, and not by the stack of the
//! thread.

const std = @import("std");
const py = @import("py.zig");
const c = py.c;
const lib = @import("lib.zig");
const State = lib.State;
const impl = @import("msgpackpp").pack;
const ext = @import("msgpackpp").ext;
const ext_type = @import("ext_type.zig");
const timestamp = @import("timestamp.zig");

/// The stream of the Zig package, with its record of open containers in a
/// slice that grows with the nesting.
pub const Stream = impl.WriteStreamOver([]impl.Container);

// Options

/// The options of `Packer`, of `packb`, and of `pack`.
pub const Options = struct {
    default: py.Owned = .{},
    use_single_float: bool = false,
    autoreset: bool = true,
    use_bin_type: bool = true,
    strict_types: bool = false,
    datetime: bool = false,
    /// The handler for encoding errors, as a str, or null for strict.
    unicode_errors: py.Owned = .{},
    buf_size: usize = 256 * 1024,
    // What msgpack++ adds.
    compatible_mode: bool = false,
    compact: bool = false,

    /// Drops the references and makes every option the default again.
    pub fn reset(self: *Options) void {
        self.default.clear();
        self.unicode_errors.clear();
        self.* = .{};
    }
};

fn takeDefault(options: *Options, value: *py.Object) py.Error!void {
    if (py.isNone(value)) {
        options.default.clear();
        return;
    }
    if (c.PyCallable_Check(value) == 0) return py.typeError("default must be a callable.");
    options.default.set(value);
}

/// The truth of an object, as `PyObject_IsTrue` sees it.
fn truth(value: *py.Object) py.Error!bool {
    const result = c.PyObject_IsTrue(value);
    if (result < 0) return error.Python;
    return result != 0;
}

/// Fills `options` from the arguments of `function`: `default` is the only
/// positional one, and the rest are keywords.
pub fn takeOptions(args: *py.Object, kwargs: ?*py.Object, function: [*:0]const u8, options: *Options) py.Error!void {
    options.reset();
    const positional = try py.sizeOf(args);
    if (positional > 1) return py.formatErrorCount(py.dynamic.exc_type_error, "%s() takes at most 1 positional argument (%d given)", function, @intCast(positional));
    if (positional == 1) try takeDefault(options, try py.tupleItem(args, 0));
    const keywords = kwargs orelse return;

    var position: c.Py_ssize_t = 0;
    var key: [*c]py.Object = null;
    var value: [*c]py.Object = null;
    while (c.PyDict_Next(keywords, &position, &key, &value) != 0) {
        const name = try py.utf8(key);
        if (std.mem.eql(u8, name, "default")) {
            try takeDefault(options, value);
        } else if (std.mem.eql(u8, name, "use_single_float")) {
            options.use_single_float = try truth(value);
        } else if (std.mem.eql(u8, name, "autoreset")) {
            options.autoreset = try truth(value);
        } else if (std.mem.eql(u8, name, "use_bin_type")) {
            options.use_bin_type = try truth(value);
        } else if (std.mem.eql(u8, name, "strict_types")) {
            options.strict_types = try truth(value);
        } else if (std.mem.eql(u8, name, "datetime")) {
            options.datetime = try truth(value);
        } else if (std.mem.eql(u8, name, "compatible_mode")) {
            options.compatible_mode = try truth(value);
        } else if (std.mem.eql(u8, name, "compact")) {
            options.compact = try truth(value);
        } else if (std.mem.eql(u8, name, "unicode_errors")) {
            if (py.isNone(value)) {
                options.unicode_errors.clear();
            } else if (py.isA(value, py.dynamic.unicode_type)) {
                options.unicode_errors.set(value);
            } else {
                return py.typeError("unicode_errors must be a str or None");
            }
        } else if (std.mem.eql(u8, name, "buf_size")) {
            if (!py.isA(value, py.dynamic.long_type)) return py.typeError("an integer is required");
            const size = c.PyLong_AsSsize_t(value);
            if (size < 0) {
                if (c.PyErr_Occurred() != null) return error.Python;
                return py.valueError("buf_size must be non-negative");
            }
            options.buf_size = @intCast(size);
        } else {
            return py.formatErrorPair(py.dynamic.exc_type_error, "%s() got an unexpected keyword argument '%s'", function, name);
        }
    }
}

// The state of a packer

/// A value that is left to write, or the end of a container.
const Work = union(enum) {
    /// Borrowed from the snapshot of the container it is in.
    value: *py.Object,
    /// A key or a value of a dict, which has no snapshot: the work stack
    /// owns it.
    owned: *py.Object,
    close: struct { kind: impl.Kind, scope: usize },
};

pub const PackerState = struct {
    /// The module, which knows the classes of the other modules.
    module: *State,
    options: Options,
    output: std.Io.Writer.Allocating,
    stream: Stream,
    /// The record of open containers, which grows with the nesting.
    record: std.ArrayList(impl.Container) = .empty,
    work: std.ArrayList(Work) = .empty,
    /// Snapshots of the containers being written, outermost first. They
    /// keep the values on the work stack alive.
    scopes: std.ArrayList(*py.Object) = .empty,
    /// The number of views of the buffer that are alive.
    exports: usize = 0,
    // For the views of the buffer.
    shape: [1]c.Py_ssize_t = .{0},
    strides: [1]c.Py_ssize_t = .{1},

    /// Takes the references that `options` holds.
    fn init(module: *State, options: Options) py.Error!*PackerState {
        const state = py.allocator.create(PackerState) catch return error.OutOfMemory;
        errdefer py.allocator.destroy(state);
        const output = if (options.buf_size == 0)
            std.Io.Writer.Allocating.init(py.allocator)
        else
            std.Io.Writer.Allocating.initCapacity(py.allocator, options.buf_size) catch return error.OutOfMemory;
        state.* = .{
            .module = module,
            .options = options,
            .output = output,
            .stream = Stream.init(&state.output.writer, packOptions(options)),
        };
        return state;
    }

    fn deinit(self: *PackerState) void {
        self.clearWork();
        self.record.deinit(py.allocator);
        self.work.deinit(py.allocator);
        self.scopes.deinit(py.allocator);
        self.output.deinit();
        self.options.reset();
        py.allocator.destroy(self);
    }

    /// Forgets the value that was being written.
    fn clearWork(self: *PackerState) void {
        for (self.scopes.items) |scope| py.decref(scope);
        self.scopes.clearRetainingCapacity();
        self.work.clearRetainingCapacity();
        self.stream.depth = 0;
    }

    /// Empties the buffer, and the record of open containers with it.
    fn reset(self: *PackerState) void {
        self.clearWork();
        self.output.clearRetainingCapacity();
    }
};

fn packOptions(options: Options) impl.PackOptions {
    return .{
        // The first MessagePack specification has neither bin nor str 8.
        .str8 = options.use_bin_type,
        .compatible_mode = options.compatible_mode,
        .compact = options.compact,
    };
}

/// Reports a failure of the Zig stream as an exception.
fn raise(err: impl.Error) py.Error {
    return switch (err) {
        // The writer is an allocating one, which fails only for memory.
        error.WriteFailed => py.fail(error.OutOfMemory),
        error.ValueTooLong => py.valueError("the value is too large for the msgpack format"),
        error.ExtraValues => py.valueError("Packer: the open container is already complete"),
        error.MissingValues => py.valueError("Packer: the open container is not complete"),
        error.UnbalancedContainer => py.valueError("Packer: the containers are not balanced"),
        error.InvalidValue => py.valueError("invalid value"),
        error.NotMsgpackCompatible => py.typeError("the value has no encoding that vanilla MessagePack understands"),
        // The record of the stream grows with the nesting, so this is the
        // limit of the interpreter.
        error.NestingTooDeep => py.valueError("recursion limit exceeded."),
    };
}

// Writing values

/// How deeply containers may nest. msgpack 1.2.4 draws the line here,
/// whatever the recursion limit of the interpreter is, and reports it the
/// same way. Nothing in this packer needs the limit: a deeper structure
/// would only meet it on the way back.
pub const max_depth: usize = 1024;

/// Makes room for one more container in the record of the stream.
fn reserveRecord(state: *PackerState) py.Error!void {
    if (state.stream.depth >= state.record.items.len) {
        state.record.append(py.allocator, undefined) catch return error.OutOfMemory;
    }
    state.stream.nesting = state.record.items;
}

/// Whether one more level of nesting is beyond `max_depth`. The stream
/// counts the containers that are open, of every kind.
fn tooDeep(state: *PackerState) bool {
    return state.stream.depth >= max_depth;
}

/// Writes `root` and everything in it.
pub fn packValue(state: *PackerState, root: *py.Object) py.Error!void {
    state.clearWork();
    state.work.append(py.allocator, .{ .value = root }) catch return error.OutOfMemory;
    while (state.work.pop()) |work| {
        switch (work) {
            .close => |close| {
                switch (close.kind) {
                    .array => state.stream.endArray() catch |err| return raise(err),
                    .map => state.stream.endMap() catch |err| return raise(err),
                    .ext => unreachable,
                }
                // Everything in the container is written, so its snapshot
                // goes, and nothing else is left above it.
                for (state.scopes.items[close.scope..]) |scope| py.decref(scope);
                state.scopes.shrinkRetainingCapacity(close.scope);
            },
            .value => |object| try write(state, object),
            .owned => |object| {
                defer py.decref(object);
                try write(state, object);
            },
        }
    }
}

/// A borrowed element of a list or a tuple.
fn element(sequence: *py.Object, index: usize) py.Error!*py.Object {
    if (py.isA(sequence, py.dynamic.list_type)) return py.listItem(sequence, index);
    return py.tupleItem(sequence, index);
}

/// Opens a container, and puts its end and then its values on the work
/// stack. False when the object is not a container that is written.
///
/// A list or a tuple is the snapshot of its values. A dict is read where it
/// is, which costs no copies, so its keys and values are owned by the work
/// stack instead: whatever happens to the dict later, they stay.
fn open(state: *PackerState, object: *py.Object) py.Error!bool {
    const strict = state.options.strict_types;
    const is_list = py.isA(object, py.dynamic.list_type) and (!strict or py.isExact(object, py.dynamic.list_type));
    const is_tuple = !is_list and !strict and py.isA(object, py.dynamic.tuple_type);
    const is_dict = !is_list and !is_tuple and py.isA(object, py.dynamic.dict_type) and (!strict or py.isExact(object, py.dynamic.dict_type));
    if (!is_list and !is_tuple and !is_dict) return false;
    // The size of the dict itself, not what a subclass says.
    const count: usize = if (is_dict) @intCast(c.PyDict_Size(object)) else try py.lengthOf(object);

    if (tooDeep(state)) return py.valueError("recursion limit exceeded.");
    try reserveRecord(state);
    if (is_dict) {
        state.stream.beginMap(count) catch |err| return raise(err);
    } else {
        state.stream.beginArray(count) catch |err| return raise(err);
    }

    const scope = state.scopes.items.len;
    state.work.append(py.allocator, .{ .close = .{ .kind = if (is_dict) .map else .array, .scope = scope } }) catch return error.OutOfMemory;
    if (!is_dict) {
        // What comes first is written first, so it goes on the stack last.
        py.incref(object);
        state.scopes.append(py.allocator, object) catch return error.OutOfMemory;
        var i = count;
        while (i > 0) {
            i -= 1;
            state.work.append(py.allocator, .{ .value = try element(object, i) }) catch return error.OutOfMemory;
        }
        return true;
    }

    // The dict is read in order, and the stack wants its first entry on
    // top: the pairs are written forward and then swapped end to end.
    const items = state.work.addManyAsSlice(py.allocator, 2 * count) catch return error.OutOfMemory;
    var position: c.Py_ssize_t = 0;
    var key: [*c]py.Object = null;
    var value: [*c]py.Object = null;
    var i: usize = 0;
    while (c.PyDict_Next(object, &position, &key, &value) != 0) : (i += 1) {
        py.incref(key);
        py.incref(value);
        // Within a pair the key goes on top, so that it is written first.
        items[2 * i] = .{ .owned = @ptrCast(value) };
        items[2 * i + 1] = .{ .owned = @ptrCast(key) };
    }
    if (i != count) return py.valueError("dict changed size during packing");
    var j: usize = 0;
    const half = count / 2;
    while (j < half) : (j += 1) {
        const other = count - 1 - j;
        std.mem.swap(Work, &items[2 * j], &items[2 * other]);
        std.mem.swap(Work, &items[2 * j + 1], &items[2 * other + 1]);
    }
    return true;
}

/// An int, in the smallest int format, or as an apint beyond 64 bits.
fn writeInt(state: *PackerState, object: *py.Object) py.Error!void {
    var overflow: c_int = 0;
    const value = c.PyLong_AsLongLongAndOverflow(object, &overflow);
    if (value == -1 and c.PyErr_Occurred() != null) return error.Python;
    const stream = &state.stream;
    if (overflow == 0) {
        stream.write(value) catch |err| return raise(err);
        return;
    }
    if (overflow > 0) {
        const unsigned = c.PyLong_AsUnsignedLongLong(object);
        if (unsigned == std.math.maxInt(c_ulonglong) and c.PyErr_Occurred() != null) {
            c.PyErr_Clear();
        } else {
            stream.write(@as(u64, @bitCast(unsigned))) catch |err| return raise(err);
            return;
        }
    }
    // Beyond the 64-bit formats the value is an apint.
    if (state.options.compatible_mode) return py.overflowError("Integer value out of range");

    const negative = overflow < 0;
    const magnitude = if (negative) try py.object(c.PyNumber_Absolute(object)) else object;
    defer if (negative) py.decref(magnitude);
    const bytes = try py.magnitudeBytes(magnitude);
    defer py.decref(bytes);
    const code: i8 = if (negative) @backingInt(lib.ExtMarker.ap_neg_int) else @backingInt(lib.ExtMarker.ap_pos_int);
    stream.writeExt(code, try py.bytesOf(bytes)) catch |err| return raise(err);
}

/// Bytes, as a bin, or as a raw str for the first MessagePack specification.
fn writeBytes(state: *PackerState, data: []const u8) py.Error!void {
    if (state.options.use_bin_type) {
        state.stream.writeBinary(data) catch |err| return raise(err);
    } else {
        state.stream.writeString(data) catch |err| return raise(err);
    }
}

/// Whether `o` is a `bytes`, a `bytearray`, or a `memoryview` of bytes. A
/// memoryview of anything else is a typed array, which comes later.
fn isBytes(o: *py.Object, strict: bool) py.Error!bool {
    if (py.isA(o, py.dynamic.memoryview_type)) return isByteView(o);
    const exact = py.isExact(o, py.dynamic.bytes_type) or py.isExact(o, py.dynamic.bytearray_type);
    if (strict) return exact;
    return exact or py.isA(o, py.dynamic.bytes_type) or py.isA(o, py.dynamic.bytearray_type);
}

/// Writes a value of one of the exact types of CPython, which is nearly
/// every value, from one look at its type.
fn writeExact(state: *PackerState, comptime kind: enum { int, float, str, bytes, bool }, object: *py.Object) py.Error!void {
    const stream = &state.stream;
    switch (kind) {
        .int => try writeInt(state, object),
        .float => {
            const value = try py.floatAs(object);
            if (state.options.use_single_float) {
                stream.write(@as(f32, @floatCast(value))) catch |err| return raise(err);
            } else {
                stream.write(value) catch |err| return raise(err);
            }
        },
        .str => {
            // Without a handler the UTF-8 of the str is read where CPython
            // keeps it, which costs no copy of the text.
            if (state.options.unicode_errors.get()) |handler| {
                const errors = try py.utf8(handler);
                const encoded = try py.object(c.PyUnicode_AsEncodedString(object, "utf-8", errors.ptr));
                defer py.decref(encoded);
                stream.writeString(try py.bytesOf(encoded)) catch |err| return raise(err);
            } else {
                var length: c.Py_ssize_t = 0;
                const utf8 = c.PyUnicode_AsUTF8AndSize(object, &length);
                if (utf8 == null) return error.Python;
                stream.writeString(utf8[0..@intCast(length)]) catch |err| return raise(err);
            }
        },
        .bytes => try writeBytes(state, try py.bytesOf(object)),
        .bool => stream.write(object == py.yes()) catch |err| return raise(err),
    }
}

/// Writes a value that has an encoding of its own. Fails with
/// `error.Unsupported` when it has none, which is what `default` is for.
fn writeKnown(state: *PackerState, object: *py.Object) (py.Error || error{Unsupported})!void {
    if (py.isNone(object)) {
        state.stream.write(null) catch |err| return raise(err);
        return;
    }
    // The type says what most values are, and each of these calls costs
    // one comparison instead of a few.
    const type_: *const py.Type = py.typeOf(object);
    if (type_ == py.dynamic.long_type) {
        try writeExact(state, .int, object);
    } else if (type_ == py.dynamic.unicode_type) {
        try writeExact(state, .str, object);
    } else if (type_ == py.dynamic.float_type) {
        try writeExact(state, .float, object);
    } else if (type_ == py.dynamic.bytes_type) {
        try writeExact(state, .bytes, object);
    } else if (type_ == py.dynamic.list_type or type_ == py.dynamic.tuple_type or type_ == py.dynamic.dict_type) {
        _ = try open(state, object);
    } else if (type_ == py.dynamic.bool_type) {
        try writeExact(state, .bool, object);
    } else {
        try writeOther(state, object);
    }
}

/// Writes a value of a type that the dispatch on the exact type did not
/// know: a subclass of one of them, a `bytearray`, an extension, or
/// something that has no encoding.
fn writeOther(state: *PackerState, object: *py.Object) (py.Error || error{Unsupported})!void {
    const stream = &state.stream;
    const strict = state.options.strict_types;

    if (py.isA(object, py.dynamic.bool_type)) {
        stream.write(object == py.yes()) catch |err| return raise(err);
    } else if (py.isA(object, py.dynamic.long_type) and (!strict or py.isExact(object, py.dynamic.long_type))) {
        try writeExact(state, .int, object);
    } else if (py.isA(object, py.dynamic.float_type) and (!strict or py.isExact(object, py.dynamic.float_type))) {
        try writeExact(state, .float, object);
    } else if (py.isA(object, py.dynamic.unicode_type) and (!strict or py.isExact(object, py.dynamic.unicode_type))) {
        try writeExact(state, .str, object);
    } else if (try isBytes(object, strict)) {
        const bytes = try py.bytesOfAny(object);
        defer py.decref(bytes);
        try writeBytes(state, try py.bytesOf(bytes));
    } else if (ext_type.isInstance(object)) {
        const parts = ext_type.parts(object);
        stream.writeExt(parts.code, try py.bytesOf(parts.data)) catch |err| return raise(err);
    } else if (timestamp.isInstance(object)) {
        const parts = timestamp.parts(object);
        const value = ext.Timestamp.init(try timestamp.secondsAsI64(object), parts.nanoseconds).?;
        stream.write(value) catch |err| return raise(err);
    } else if (try writeExtension(state, object)) {
        // A complex number, a `Decimal`, a `Fraction`, a `datetime`, or a typed array.
    } else if (try open(state, object)) {
        // The values of the container are on the work stack now.
    } else {
        return error.Unsupported;
    }
}

/// Whether the value was written, as far as its own encoding goes.
fn writeKnownOrUnsupported(state: *PackerState, object: *py.Object) py.Error!bool {
    writeKnown(state, object) catch |err| switch (err) {
        error.Unsupported => return false,
        else => |other| return other,
    };
    return true;
}

/// Writes `object`. An object without an encoding of its own goes through
/// `default` once: what that returns has to have one, or is an error.
fn write(state: *PackerState, object: *py.Object) py.Error!void {
    // An int beyond 64 bits, an `ExtType`, and a `Timestamp` open an
    // extension, which takes a place in the record like a container does.
    try reserveRecord(state);
    if (try writeKnownOrUnsupported(state, object)) return;
    const hook = state.options.default.get() orelse return py.notSerializable(object);
    const replacement = try py.call(hook, .{object});
    defer py.decref(replacement);
    if (try writeKnownOrUnsupported(state, replacement)) return;
    return py.notSerializable(replacement);
}

// The types that msgpack++ has formats for

/// An int from decimal digits: the groups of `digits`, a tuple of ints
/// below ten, are put together nine at a time. Python limits the digits
/// that `int` takes from a string, so the work is done with its arithmetic.
fn intFromDigits(digits: *py.Object, count: usize) py.Error!*py.Object {
    const billion = try py.intFrom(1_000_000_000);
    defer py.decref(billion);
    // The first group is the one that is not nine digits.
    var first = count % 9;
    if (first == 0) first = 9;
    var value: *py.Object = undefined;
    var i: usize = 0;
    var started = false;
    errdefer if (started) py.decref(value);
    while (i < count) {
        const width = if (i == 0) first else 9;
        var group: u32 = 0;
        for (0..width) |_| {
            group = group * 10 + try py.intAs(u32, try py.tupleItem(digits, i));
            i += 1;
        }
        const part = try py.intFrom(group);
        defer py.decref(part);
        if (!started) {
            value = part;
            py.incref(value);
            started = true;
            continue;
        }
        const scaled = try py.multiply(value, billion);
        py.decref(value);
        value = try py.add(scaled, part);
        py.decref(scaled);
    }
    if (!started) return py.intFrom(0);
    return value;
}

/// Writes an ap_decimal or an ap_float: a sign, an exponent, and a
/// mantissa without leading zeros.
fn writeApNumber(state: *PackerState, comptime T: type, negative: bool, exponent: i64, mantissa: []const u8) py.Error!void {
    const stream = &state.stream;
    var start: usize = 0;
    while (start < mantissa.len and mantissa[start] == 0) : (start += 1) {}
    const digits = mantissa[start..];
    const number = T{ .negative = negative, .mantissa = digits, .exponent = exponent };
    const exponent_size = ext.exponentSize(exponent);
    stream.beginExt(1 + exponent_size + digits.len, T.ext_code) catch |err| return raise(err);
    var flag = [_]u8{number.flag()};
    stream.writeRaw(&flag) catch |err| return raise(err);
    if (exponent_size > 0) {
        var buf: [8]u8 = undefined;
        stream.writeRaw(number.exponentBytes(&buf)) catch |err| return raise(err);
    }
    stream.writeRaw(digits) catch |err| return raise(err);
    stream.endExt() catch |err| return raise(err);
}

/// A `Decimal`: its sign, digits, and exponent as they are, trailing zeros
/// included, unless `compact` normalizes them. A NaN or an infinity is a
/// float64. False when compatible mode leaves the digits no encoding.
fn writeDecimal(state: *PackerState, object: *py.Object) py.Error!bool {
    const stream = &state.stream;
    const parts = try py.callMethod(object, "as_tuple", .{});
    defer py.decref(parts);
    const sign = try py.attr(parts, "sign");
    defer py.decref(sign);
    const digits = try py.attr(parts, "digits");
    defer py.decref(digits);
    const exponent = try py.attr(parts, "exponent");
    defer py.decref(exponent);
    const negative = (try py.intAs(i64, sign)) != 0;

    // What is not finite has a string where the exponent would be.
    if (!py.isA(exponent, py.dynamic.long_type)) {
        const kind = try py.utf8(exponent);
        const infinity = kind.len > 0 and (kind[0] == 'F' or kind[0] == 'f');
        const value: f64 = if (infinity)
            (if (negative) -std.math.inf(f64) else std.math.inf(f64))
        else
            (if (negative) -std.math.nan(f64) else std.math.nan(f64));
        stream.write(value) catch |err| return raise(err);
        return true;
    }
    if (state.options.compatible_mode) return false;
    var power = try py.intAs(i64, exponent);
    var count = try py.sizeOf(digits);
    if (state.options.compact) {
        // A zero digit at the end is a factor of ten.
        while (count > 1 and (try py.intAs(u8, try py.tupleItem(digits, count - 1))) == 0) : (count -= 1) {
            power += 1;
        }
    }
    const magnitude = try intFromDigits(digits, count);
    defer py.decref(magnitude);
    const bytes = try py.magnitudeBytes(magnitude);
    defer py.decref(bytes);
    try writeApNumber(state, ext.ApDecimal, negative, power, try py.bytesOf(bytes));
    return true;
}

/// A `Fraction`: the mantissa times two to the exponent, which needs a
/// denominator that is a power of two. The mantissa comes out odd, as the
/// one of a float does.
fn writeFraction(state: *PackerState, object: *py.Object) py.Error!void {
    const numerator = try py.attr(object, "numerator");
    defer py.decref(numerator);
    const denominator = try py.attr(object, "denominator");
    defer py.decref(denominator);
    const zero = try py.intFrom(0);
    defer py.decref(zero);
    const negative = try py.less(numerator, zero);
    // The magnitude is owned from here on, whatever it is.
    var magnitude: *py.Object = if (negative) try py.absolute(numerator) else numerator;
    if (!negative) py.incref(magnitude);
    defer py.decref(magnitude);

    // The exponent is the logarithm of the denominator, if the denominator
    // is a power of two: no other one equals one shifted by that much.
    const denominator_bits = try py.bitLength(denominator);
    const shift = try py.intFromSize(denominator_bits - 1);
    defer py.decref(shift);
    const one = try py.intFrom(1);
    defer py.decref(one);
    const power = try py.shiftLeft(one, shift);
    defer py.decref(power);
    if (!try py.equal(power, denominator)) {
        return py.notSerializableBecause(object, "the denominator must be a power of two");
    }
    var exponent: i64 = -@as(i64, @intCast(denominator_bits - 1));

    var bytes = try py.magnitudeBytes(magnitude);
    defer py.decref(bytes);
    var data = try py.bytesOf(bytes);
    // Zero bytes at the end of the mantissa are factors of 256, and the
    // zero bits of the last byte are factors of two.
    while (data.len > 0 and data[data.len - 1] == 0) : (data = data[0 .. data.len - 1]) {
        exponent += 8;
    }
    if (data.len > 0) {
        const trailing: u4 = @ctz(data[data.len - 1]);
        if (trailing != 0) {
            const bits = try py.intFrom(@as(i64, trailing));
            defer py.decref(bits);
            const odd = try py.shiftRight(magnitude, bits);
            py.decref(magnitude);
            magnitude = odd;
            py.decref(bytes);
            bytes = try py.magnitudeBytes(magnitude);
            data = try py.bytesOf(bytes);
            exponent += trailing;
        }
    }
    try writeApNumber(state, ext.ApFloat, negative, exponent, data);
}

/// A complex number: complex 128, or complex 64 when that is exact and
/// `compact` is on.
fn writeComplex(state: *PackerState, object: *py.Object) py.Error!void {
    const stream = &state.stream;
    const re = c.PyComplex_RealAsDouble(object);
    if (re == -1 and c.PyErr_Occurred() != null) return error.Python;
    const im = c.PyComplex_ImagAsDouble(object);
    if (im == -1 and c.PyErr_Occurred() != null) return error.Python;
    if (state.options.compact) {
        const narrow_re: f32 = @floatCast(re);
        const narrow_im: f32 = @floatCast(im);
        // A NaN is never equal to itself, so it keeps its 64 bits.
        if (narrow_re == re and narrow_im == im) {
            stream.write(std.math.Complex(f32){ .re = narrow_re, .im = narrow_im }) catch |err| return raise(err);
            return;
        }
    }
    stream.write(std.math.Complex(f64){ .re = re, .im = im }) catch |err| return raise(err);
}

/// An aware `datetime`, as a `Timestamp` when the option asks for it. A
/// naive one is refused, as msgpack does.
fn writeDatetime(state: *PackerState, object: *py.Object) py.Error!void {
    const tzinfo = try py.attr(object, "tzinfo");
    defer py.decref(tzinfo);
    if (py.isNone(tzinfo)) return py.valueError("can not serialize 'datetime.datetime' object where tzinfo=None");
    const since = try py.subtract(object, try lib.epoch(state.module));
    defer py.decref(since);
    const days = try py.attr(since, "days");
    defer py.decref(days);
    const seconds_of_day = try py.attr(since, "seconds");
    defer py.decref(seconds_of_day);
    const fraction = try py.attr(since, "microseconds");
    defer py.decref(fraction);
    const microseconds: i128 = (try py.intAs(i64, days)) * 86_400_000_000 +
        (try py.intAs(i64, seconds_of_day)) * 1_000_000 + try py.intAs(i64, fraction);
    const seconds: i64 = @intCast(@divFloor(microseconds, 1_000_000));
    const nanoseconds: u32 = @intCast(@mod(microseconds, 1_000_000) * 1000);
    const value = ext.Timestamp.init(seconds, nanoseconds) orelse return py.valueError("the datetime is out of the range of Timestamp");
    state.stream.write(value) catch |err| return raise(err);
}

/// A `date`, as a timestamp of whole days: the 16-bit format when the day
/// is one it holds, and the 96-bit one for a date of the years outside it,
/// which the day timestamps decode back to.
fn writeDate(state: *PackerState, object: *py.Object) py.Error!void {
    const ordinal = try py.callMethod(object, "toordinal", .{});
    defer py.decref(ordinal);
    const days = (try py.intAs(i64, ordinal)) - 719_163;
    const value = ext.Timestamp.fromDays(days) orelse return py.valueError("the date is out of the range of Timestamp");
    const format: ext.Timestamp.Format = if (days >= 0 and days <= 65_535) .bits16 else .bits96;
    state.stream.writeTimestampAs(value, format) catch |err| return raise(err);
}

// Typed arrays

/// What a buffer holds, for the element type of a typed array.
const BufferElem = struct {
    elem: ext.Elem,
    /// The elements are single bytes that are bit-packed into booleans.
    bools: bool,
    /// The elements are little-endian in the buffer.
    little: bool,
};

/// The elements of a buffer from its struct format, like `d` or `<i`, and
/// its item size. Null for what no typed array holds.
fn bufferElement(format: [*:0]const u8, itemsize: usize) ?BufferElem {
    var f = format;
    var little = @import("builtin").cpu.arch.endian() == .little;
    switch (f[0]) {
        '<' => {
            little = true;
            f += 1;
        },
        '>', '!' => {
            little = false;
            f += 1;
        },
        '=', '@' => f += 1,
        else => {},
    }
    const bools = f[0] == '?';
    const kind: ext.ElemKind = if (bools)
        .uint
    else switch (f[0]) {
        'b', 'h', 'i', 'l', 'q', 'n' => .sint,
        'B', 'H', 'I', 'L', 'Q', 'N' => .uint,
        'e', 'f', 'd', 'g' => .float,
        else => return null,
    };
    if (f[1] != 0) return null;
    if (bools and itemsize != 1) return null;
    const elem = ext.Elem{ .kind = kind, .bits = @intCast(itemsize * 8) };
    _ = elem.sizeCode() orelse return null;
    return .{ .elem = elem, .bools = bools, .little = little };
}

/// Whether the buffer of `o` is bytes, which go out as a bin.
fn isByteView(o: *py.Object) py.Error!bool {
    var view: py.Buffer = undefined;
    py.getBuffer(o, &view, c.PyBUF_FORMAT | c.PyBUF_STRIDES) catch |err| {
        if (err == error.Python) {
            c.PyErr_Clear();
            return false;
        }
        return err;
    };
    defer py.releaseBuffer(&view);
    const format: [*:0]const u8 = if (view.format) |f| f else "";
    return view.itemsize == 1 and (format[0] == 0 or format[0] == 'B' or format[0] == 'b' or format[0] == 'c');
}

/// An array on the buffer protocol, as a typed array. False when the
/// buffer holds what no typed array holds, so that the object is not
/// written here.
fn writeBuffer(state: *PackerState, object: *py.Object) py.Error!bool {
    if (!py.checkBuffer(object)) return false;
    if (state.options.strict_types or state.options.compatible_mode) return false;
    var view: py.Buffer = undefined;
    py.getBuffer(object, &view, c.PyBUF_FORMAT | c.PyBUF_STRIDES | c.PyBUF_ND) catch |err| {
        // An exporter that refuses the flags is no array of one type.
        if (err == error.Python) {
            c.PyErr_Clear();
            return false;
        }
        return err;
    };
    defer py.releaseBuffer(&view);
    const format: [*:0]const u8 = if (view.format) |f| f else "";
    const buffer_element = bufferElement(format, @intCast(view.itemsize)) orelse return false;
    const ndim: usize = @intCast(view.ndim);
    const shape = view.shape orelse return false;
    if (ndim < 1 or ndim > 255) return false;

    // The elements come in the order of the memory, row by row or column
    // by column. What is in no order at all has to be copied, and is left.
    var column_major = false;
    if (!py.isContiguous(&view, 'C')) {
        if (ndim < 2 or !py.isContiguous(&view, 'F')) return false;
        column_major = true;
    }

    var largest: usize = 0;
    for (shape[0..ndim]) |d| largest = @max(largest, d);
    const dim_code: u2 = if (largest <= 0xff)
        0
    else if (largest <= 0xffff)
        1
    else if (largest <= 0xffffffff)
        2
    else
        3;
    const dim_size = @as(usize, 1) << dim_code;
    const is_nd = ndim > 3;
    const data_len: usize = if (buffer_element.bools) (@as(usize, @intCast(view.len)) + 7) / 8 else @intCast(view.len);
    const payload_len = 1 + @as(usize, @intFromBool(is_nd)) + ndim * dim_size + data_len;
    const code: i8 = switch (ndim) {
        1 => @backingInt(lib.ExtMarker.num_1d_array),
        2 => @backingInt(lib.ExtMarker.num_2d_array),
        3 => @backingInt(lib.ExtMarker.num_3d_array),
        else => @backingInt(lib.ExtMarker.num_nd_array),
    };

    const elem = buffer_element.elem;
    var flag: u8 = (@as(u8, @backingInt(elem.kind)) << 6) | (@as(u8, elem.sizeCode().?) << 4);
    // uint8 and sint8 carry no byte order. uint8 with the little-endian
    // flag marks an array of booleans.
    if (buffer_element.bools) {
        flag |= 0x08;
    } else if (buffer_element.little and elem.size() > 1) {
        flag |= 0x08;
    }
    if (column_major) flag |= 0x04;
    flag |= dim_code;

    var header: [34]u8 = undefined;
    var n: usize = 0;
    header[n] = flag;
    n += 1;
    if (is_nd) {
        header[n] = @intCast(ndim);
        n += 1;
    }
    for (shape[0..ndim]) |d| {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, @intCast(d), .big);
        const width = dim_size;
        @memcpy(header[n..][0..width], buf[8 - width ..]);
        n += width;
    }

    const stream = &state.stream;
    stream.beginExt(payload_len, code) catch |err| return raise(err);
    stream.writeRaw(header[0..n]) catch |err| return raise(err);
    const data: [*]const u8 = @ptrCast(view.buf.?);
    if (buffer_element.bools) {
        // Booleans are packed from the least significant bit of each byte.
        var bits: u8 = 0;
        var bit: usize = 0;
        var chunk: [4096]u8 = undefined;
        var count: usize = 0;
        for (data[0..@intCast(view.len)]) |b| {
            if (b != 0) bits |= @as(u8, 1) << @intCast(bit);
            bit += 1;
            if (bit == 8) {
                chunk[count] = bits;
                count += 1;
                bits = 0;
                bit = 0;
                if (count == chunk.len) {
                    stream.writeRaw(&chunk) catch |err| return raise(err);
                    count = 0;
                }
            }
        }
        if (bit > 0) {
            chunk[count] = bits;
            count += 1;
        }
        if (count > 0) stream.writeRaw(chunk[0..count]) catch |err| return raise(err);
    } else {
        stream.writeRaw(data[0..@intCast(view.len)]) catch |err| return raise(err);
    }
    stream.endExt() catch |err| return raise(err);
    return true;
}

/// Writes a value of a type that msgpack++ has a format for besides
/// `ExtType` and `Timestamp`. False when the object is of none of them,
/// or when compatible mode leaves it no encoding.
fn writeExtension(state: *PackerState, object: *py.Object) py.Error!bool {
    // What holds a buffer comes first: an array is not a sequence.
    if (try writeBuffer(state, object)) return true;
    if (py.isA(object, py.dynamic.complex_type)) {
        if (state.options.compatible_mode) return false;
        try writeComplex(state, object);
        return true;
    }
    const module = state.module;
    if (py.isA(object, @ptrCast(@alignCast(try lib.imported(module, "decimal_type", "decimal", "Decimal"))))) {
        return writeDecimal(state, object);
    }
    if (py.isA(object, @ptrCast(@alignCast(try lib.imported(module, "fraction_type", "fractions", "Fraction"))))) {
        if (state.options.compatible_mode) return false;
        try writeFraction(state, object);
        return true;
    }
    if (state.options.datetime and py.isA(object, @ptrCast(@alignCast(try lib.imported(module, "datetime_type", "datetime", "datetime"))))) {
        try writeDatetime(state, object);
        return true;
    }
    if (state.options.datetime and py.isA(object, @ptrCast(@alignCast(try lib.imported(module, "date_type", "datetime", "date"))))) {
        try writeDate(state, object);
        return true;
    }
    return false;
}

// The Packer type

/// An instance: the object header and the state, which is Zig's own.
pub const PackerObject = extern struct {
    ob_base: py.Object,
    state: ?*PackerState = null,
};

fn cast(self: [*c]py.Object) *PackerObject {
    return @ptrCast(@alignCast(self));
}

fn stateOf(self: [*c]py.Object) py.Error!*PackerState {
    return cast(self).state orelse py.raise(py.dynamic.exc_runtime_error, "Packer is not initialized");
}

/// The packer may not change while its buffer is being viewed.
fn writable(state: *PackerState) py.Error!void {
    if (state.exports > 0) return py.raise(py.dynamic.exc_buffer_error, "Existing exports of data: Packer cannot be changed");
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

fn initialize(self: [*c]py.Object, args: [*c]py.Object, kwargs: [*c]py.Object) py.Error!void {
    const object = cast(self);
    if (object.state) |old| old.deinit();
    object.state = null;

    var options = Options{};
    errdefer options.reset();
    try takeOptions(args, kwargs, "Packer", &options);
    const module = try lib.stateOfClass(py.asObject(py.typeOf(@ptrCast(self))));
    object.state = try PackerState.init(module, options);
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
    if (visit(&state.options.default, visit_fn, arg)) |result| return result;
    return visit(&state.options.unicode_errors, visit_fn, arg) orelse 0;
}

fn clear(self: [*c]py.Object) callconv(.c) c_int {
    if (cast(self).state) |state| {
        state.options.default.clear();
        state.options.unicode_errors.clear();
        state.clearWork();
    }
    return 0;
}

// The buffer protocol: a read-only view of what is packed so far.

fn getbuffer(self: [*c]py.Object, view: *py.Buffer, flags: c_int) callconv(.c) c_int {
    fillBuffer(self, view, flags) catch |err| {
        _ = py.fail(err) catch {};
        return -1;
    };
    return 0;
}

fn fillBuffer(self: [*c]py.Object, view: *py.Buffer, flags: c_int) py.Error!void {
    const state = stateOf(self) catch return py.raise(py.dynamic.exc_buffer_error, "Packer is not initialized");
    if (flags & c.PyBUF_WRITE != 0) return py.raise(py.dynamic.exc_buffer_error, "Packer buffer is read-only");
    const written = state.output.written();
    view.* = std.mem.zeroes(py.Buffer);
    view.buf = @constCast(written.ptr);
    view.obj = self;
    py.incref(self);
    view.len = @intCast(written.len);
    view.itemsize = 1;
    view.readonly = 1;
    view.ndim = 1;
    view.format = if (flags & c.PyBUF_FORMAT != 0) @constCast("B") else null;
    if (flags & c.PyBUF_ND != 0) {
        state.shape[0] = view.len;
        view.shape = &state.shape;
    }
    if (flags & c.PyBUF_STRIDES != 0) view.strides = &state.strides;
    state.exports += 1;
}

fn releasebuffer(self: [*c]py.Object, _: *py.Buffer) callconv(.c) void {
    if (cast(self).state) |state| {
        if (state.exports > 0) state.exports -= 1;
    }
}

// Methods

/// What a method returns: the bytes packed when the buffer resets itself.
fn finish(state: *PackerState) py.Error!*py.Object {
    if (!state.options.autoreset) return py.kept(py.none());
    const result = try py.bytes(state.output.written());
    state.reset();
    return result;
}

fn mPack(self: [*c]py.Object, object: [*c]py.Object) callconv(.c) [*c]py.Object {
    return packMethod(self, object) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn packMethod(self: [*c]py.Object, object: [*c]py.Object) py.Error!*py.Object {
    const state = try stateOf(self);
    try writable(state);
    try packValue(state, @ptrCast(object));
    return finish(state);
}

/// The length of an array or a map that a header declares.
fn headerCount(size: [*c]py.Object, what: [*:0]const u8) py.Error!usize {
    if (!py.isA(size, py.dynamic.long_type)) return py.typeError("an integer is required");
    const value = c.PyLong_AsLongLong(size);
    if (value == -1 and c.PyErr_Occurred() != null) {
        c.PyErr_Clear();
        return py.formatError(py.dynamic.exc_value_error, "%s too large", what);
    }
    if (value < 0) return py.formatError(py.dynamic.exc_value_error, "%s size must be non-negative", what);
    if (value > std.math.maxInt(u32)) return py.formatError(py.dynamic.exc_value_error, "%s too large", what);
    return @intCast(value);
}

fn mPackArrayHeader(self: [*c]py.Object, size: [*c]py.Object) callconv(.c) [*c]py.Object {
    return packHeader(self, size, "array") catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn mPackMapHeader(self: [*c]py.Object, size: [*c]py.Object) callconv(.c) [*c]py.Object {
    return packHeader(self, size, "map") catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn packHeader(self: [*c]py.Object, size: [*c]py.Object, comptime what: []const u8) py.Error!*py.Object {
    const state = try stateOf(self);
    try writable(state);
    const count = try headerCount(size, what ++ "");
    try reserveRecord(state);
    if (comptime std.mem.eql(u8, what, "array")) {
        state.stream.beginArray(count) catch |err| return raise(err);
    } else {
        state.stream.beginMap(count) catch |err| return raise(err);
    }
    return finish(state);
}

fn mPackMapPairs(self: [*c]py.Object, pairs: [*c]py.Object) callconv(.c) [*c]py.Object {
    return packMapPairs(self, pairs) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

/// Writes a map header for `pairs`, then every key and value.
fn packMapPairs(self: [*c]py.Object, pairs: [*c]py.Object) py.Error!*py.Object {
    const state = try stateOf(self);
    try writable(state);
    if (c.PySequence_Check(pairs) == 0) {
        const name = try py.typeNameOf(pairs);
        defer py.decref(name);
        return py.formatError(py.dynamic.exc_type_error, "object of type '%s' has no len()", try py.utf8(name));
    }
    const items = try py.object(c.PySequence_Fast(pairs, "pairs must be a sequence"));
    defer py.decref(items);
    const count = try py.sizeOf(items);
    try reserveRecord(state);
    state.stream.beginMap(count) catch |err| return raise(err);
    for (0..count) |i| {
        const pair = try element(items, i);
        const parts = try py.object(c.PySequence_Fast(pair, "each pair must be a sequence of two"));
        defer py.decref(parts);
        const n = try py.sizeOf(parts);
        if (n != 2) {
            return py.valueError(if (n > 2) "too many values to unpack (expected 2)" else "not enough values to unpack (expected 2)");
        }
        try packValue(state, try element(parts, 0));
        try packValue(state, try element(parts, 1));
    }
    return finish(state);
}

fn mPackExtType(self: [*c]py.Object, args: [*c]py.Object) callconv(.c) [*c]py.Object {
    return packExtType(self, args) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn packExtType(self: [*c]py.Object, args: [*c]py.Object) py.Error!*py.Object {
    const state = try stateOf(self);
    try writable(state);
    if ((try py.sizeOf(args)) != 2) return py.typeError("pack_ext_type() takes exactly 2 arguments");
    const code_object = try py.tupleItem(args, 0);
    if (!py.isA(code_object, py.dynamic.long_type)) return py.typeError("an integer is required");
    const code = c.PyLong_AsLong(code_object);
    if (code == -1 and c.PyErr_Occurred() != null) {
        c.PyErr_Clear();
        return py.overflowError("ext type code out of range");
    }
    if (code < -128 or code > 127) return py.overflowError("ext type code out of range");
    const data = try py.bytesOfAny(try py.tupleItem(args, 1));
    defer py.decref(data);
    try reserveRecord(state);
    state.stream.writeExt(@intCast(code), try py.bytesOf(data)) catch |err| return raise(err);
    return finish(state);
}

fn mReset(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return reset(self) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn reset(self: [*c]py.Object) py.Error!*py.Object {
    const state = try stateOf(self);
    try writable(state);
    state.reset();
    return py.none();
}

fn mGetBuffer(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    // The type has the buffer protocol, so this is a view, not a copy.
    return c.PyMemoryView_FromObject(self);
}

fn mBytes(self: [*c]py.Object, _: [*c]py.Object) callconv(.c) [*c]py.Object {
    return bytesMethod(self) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn bytesMethod(self: [*c]py.Object) py.Error!*py.Object {
    const state = try stateOf(self);
    return py.bytes(state.output.written());
}

var methods = [_]c.PyMethodDef{
    .{ .ml_name = "pack", .ml_meth = py.cFunction(mPack), .ml_flags = c.METH_O, .ml_doc = "pack(obj)" },
    .{ .ml_name = "pack_array_header", .ml_meth = py.cFunction(mPackArrayHeader), .ml_flags = c.METH_O, .ml_doc = "pack_array_header(size)" },
    .{ .ml_name = "pack_map_header", .ml_meth = py.cFunction(mPackMapHeader), .ml_flags = c.METH_O, .ml_doc = "pack_map_header(size)" },
    .{ .ml_name = "pack_map_pairs", .ml_meth = py.cFunction(mPackMapPairs), .ml_flags = c.METH_O, .ml_doc = "pack_map_pairs(pairs)" },
    .{ .ml_name = "pack_ext_type", .ml_meth = py.cFunction(mPackExtType), .ml_flags = c.METH_VARARGS, .ml_doc = "pack_ext_type(code, data)" },
    .{ .ml_name = "reset", .ml_meth = py.cFunction(mReset), .ml_flags = c.METH_NOARGS, .ml_doc = "reset()" },
    .{ .ml_name = "getbuffer", .ml_meth = py.cFunction(mGetBuffer), .ml_flags = c.METH_NOARGS, .ml_doc = "getbuffer()" },
    .{ .ml_name = "bytes", .ml_meth = py.cFunction(mBytes), .ml_flags = c.METH_NOARGS, .ml_doc = "bytes()" },
    .{ .ml_name = "__bytes__", .ml_meth = py.cFunction(mBytes), .ml_flags = c.METH_NOARGS, .ml_doc = null },
    .{ .ml_name = null, .ml_meth = null, .ml_flags = 0, .ml_doc = null },
};

const doc: [*:0]const u8 = "MessagePack Packer";

var slots = [_]c.PyType_Slot{
    .{ .slot = c.Py_tp_new, .pfunc = py.slot(&new) },
    .{ .slot = c.Py_tp_init, .pfunc = py.slot(&init) },
    .{ .slot = c.Py_tp_dealloc, .pfunc = py.slot(&dealloc) },
    .{ .slot = c.Py_tp_traverse, .pfunc = py.slot(&traverse) },
    .{ .slot = c.Py_tp_clear, .pfunc = py.slot(&clear) },
    .{ .slot = c.Py_tp_methods, .pfunc = py.slot(&methods) },
    .{ .slot = c.Py_bf_getbuffer, .pfunc = py.slot(&getbuffer) },
    .{ .slot = c.Py_bf_releasebuffer, .pfunc = py.slot(&releasebuffer) },
    .{ .slot = c.Py_tp_doc, .pfunc = @ptrCast(@constCast(doc)) },
    .{ .slot = 0, .pfunc = null },
};

var spec = c.PyType_Spec{
    .name = "msgpackpp.Packer",
    .basicsize = @sizeOf(PackerObject),
    .itemsize = 0,
    .flags = c.Py_TPFLAGS_DEFAULT | c.Py_TPFLAGS_BASETYPE | c.Py_TPFLAGS_HAVE_GC,
    .slots = @ptrCast(&slots),
};

// Module functions

fn fPackb(module: [*c]py.Object, args: [*c]py.Object, kwargs: [*c]py.Object) callconv(.c) [*c]py.Object {
    return packFunction(module, args, kwargs, false) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

fn fPack(module: [*c]py.Object, args: [*c]py.Object, kwargs: [*c]py.Object) callconv(.c) [*c]py.Object {
    return packFunction(module, args, kwargs, true) catch |err| {
        _ = py.fail(err) catch {};
        return null;
    };
}

/// `packb(o, **options)`, or `pack(o, stream, **options)`.
fn packFunction(module: [*c]py.Object, args: [*c]py.Object, kwargs: [*c]py.Object, to_stream: bool) py.Error!*py.Object {
    const state = lib.stateOf(@ptrCast(module));
    const name: [*:0]const u8 = if (to_stream) "pack" else "packb";
    const wanted: usize = if (to_stream) 2 else 1;
    const given = try py.sizeOf(args);
    if (given != wanted) {
        _ = c.PyErr_Format(py.dynamic.exc_type_error, "%s() takes exactly %d argument%s (%d given)", name, @as(c_int, @intCast(wanted)), @as([*c]const u8, if (wanted == 1) "" else "s"), @as(c_int, @intCast(given)));
        return error.Python;
    }
    const object = try py.tupleItem(args, 0);

    const empty = try py.tupleNew(0);
    defer py.decref(empty);
    const packer = try py.object(c.PyObject_Call(state.packer.get().?, empty, kwargs));
    defer py.decref(packer);
    const bytes = try packMethod(packer, object);
    if (!to_stream) return bytes;
    defer py.decref(bytes);
    const stream = try py.tupleItem(args, 1);
    const written = try py.callMethod(stream, "write", .{bytes});
    py.decref(written);
    return py.kept(py.none());
}

var module_methods = [_]c.PyMethodDef{
    .{ .ml_name = "packb", .ml_meth = py.cFunction(fPackb), .ml_flags = c.METH_VARARGS | c.METH_KEYWORDS, .ml_doc = "packb(obj, **options)\n\nSerialize an object to bytes." },
    .{ .ml_name = "pack", .ml_meth = py.cFunction(fPack), .ml_flags = c.METH_VARARGS | c.METH_KEYWORDS, .ml_doc = "pack(obj, stream, **options)\n\nSerialize an object into a stream." },
    .{ .ml_name = null, .ml_meth = null, .ml_flags = 0, .ml_doc = null },
};

/// Creates the type and the functions, and adds them to the module.
pub fn define(module: *py.Object, state: *State) py.Error!void {
    const type_: *py.Type = @ptrCast(@alignCast(try py.object(c.PyType_FromModuleAndSpec(module, &spec, null))));
    state.packer.take(py.asObject(type_));
    try lib.attach(type_, module);
    try py.status(c.PyModule_AddObjectRef(module, "Packer", py.asObject(type_)));

    try py.status(c.PyModule_AddFunctions(module, &module_methods));
    // msgpack has a second name for each.
    inline for (.{ .{ "dumps", "packb" }, .{ "dump", "pack" } }) |pair| {
        const function = try py.attr(module, pair[1]);
        defer py.decref(function);
        try py.status(c.PyModule_AddObjectRef(module, pair[0], function));
    }
}
