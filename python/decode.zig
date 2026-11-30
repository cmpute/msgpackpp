//! The decoding of tokens into Python values.
//!
//! A value is built without recursion, frame by frame, so that the depth is
//! limited by an option and not by the stack, and so that a value can stay
//! half built until more input arrives.

const std = @import("std");
const py = @import("py.zig");
const c = py.c;
const lib = @import("lib.zig");
const State = lib.State;
const impl = @import("msgpackpp").unpack;
const ext = @import("msgpackpp").ext;
const ExtMarker = lib.ExtMarker;
const ext_type = @import("ext_type.zig");
const timestamp = @import("timestamp.zig");

/// How deeply containers may nest, which is the limit of msgpack. Beyond
/// it is `StackError`.
pub const max_depth: usize = 1024;

/// How many packed messages may sit inside one another.
const max_nesting: usize = 64;

/// `error.NoMoreData`: the input has ended and nothing says that a value
/// is still missing. `unpack` reports it as `OutOfData`, and iteration
/// stops on it.
pub const Error = py.Error || error{NoMoreData};

// Options

/// The options of `Unpacker`, of `unpackb`, and of `unpack`.
pub const Options = struct {
    use_list: bool = true,
    raw: bool = false,
    /// 0: a `Timestamp`. 1: float seconds. 2: int nanoseconds.
    /// 3: a `datetime`.
    timestamp: u8 = 0,
    strict_map_key: bool = true,
    unicode_errors: py.Owned = .{},
    object_hook: py.Owned = .{},
    object_pairs_hook: py.Owned = .{},
    list_hook: py.Owned = .{},
    ext_hook: py.Owned = .{},
    /// The most input that may wait to be unpacked. 0 is no limit.
    max_buffer_size: usize = 100 * 1024 * 1024,
    max_str_len: usize = std.math.maxInt(usize),
    max_bin_len: usize = std.math.maxInt(usize),
    max_array_len: usize = std.math.maxInt(usize),
    max_map_len: usize = std.math.maxInt(usize),
    max_ext_len: usize = std.math.maxInt(usize),
    /// How much is read from a file at a time. 0 is the default, 64 KiB.
    read_size: usize = 0,
    // What msgpack++ adds.
    /// The innermost dimension of a typed array comes as an `array.array`
    /// when the element has a type code, instead of a list.
    use_array: bool = false,
    compatible_mode: bool = false,

    /// Drops the references and makes every option the default again.
    pub fn reset(self: *Options) void {
        self.unicode_errors.clear();
        self.object_hook.clear();
        self.object_pairs_hook.clear();
        self.list_hook.clear();
        self.ext_hook.clear();
        self.* = .{};
    }
};

/// The truth of an object, as `PyObject_IsTrue` sees it.
fn truth(value: *py.Object) py.Error!bool {
    const result = c.PyObject_IsTrue(value);
    if (result < 0) return error.Python;
    return result != 0;
}

fn takeHook(hook: *py.Owned, value: *py.Object, name: []const u8) py.Error!void {
    if (py.isNone(value)) {
        hook.clear();
        return;
    }
    if (c.PyCallable_Check(value) == 0) return py.formatError(py.dynamic.exc_type_error, "%s must be a callable.", name);
    hook.set(value);
}

/// msgpack forbids both hooks at once.
pub fn checkHooks(options: *const Options) py.Error!void {
    if (options.object_hook.get() != null and options.object_pairs_hook.get() != null) {
        return py.typeError("object_pairs_hook and object_hook are mutually exclusive.");
    }
}

fn takeLength(target: *usize, value: *py.Object, function: [*:0]const u8, name: []const u8) py.Error!void {
    if (!py.isA(value, py.dynamic.long_type)) return py.typeError("an integer is required");
    const size = c.PyLong_AsSsize_t(value);
    if (size < 0) {
        if (c.PyErr_Occurred() != null) return error.Python;
        return py.formatErrorPair(py.dynamic.exc_value_error, "%s() argument '%s' must be non-negative", function, name);
    }
    target.* = @intCast(size);
}

/// A file-like object, or nothing for `None`.
fn takeFile(file_like: *py.Owned, value: *py.Object) py.Error!void {
    if (py.isNone(value)) {
        file_like.clear();
        return;
    }
    const read = try py.attr(value, "read");
    defer py.decref(read);
    if (c.PyCallable_Check(read) == 0) return py.typeError("`file_like.read` must be a callable.");
    file_like.set(value);
}

/// Fills `options` and `file_like` from the arguments of a call. The
/// positional arguments are those of `Unpacker()`: the file, and nothing
/// else. The rest are keywords.
pub fn takeOptions(args: *py.Object, kwargs: ?*py.Object, function: [*:0]const u8, options: *Options, file_like: *py.Owned) py.Error!void {
    options.reset();
    file_like.clear();
    const positional = try py.sizeOf(args);
    if (positional > 1) return py.formatErrorCount(py.dynamic.exc_type_error, "%s() takes at most 1 positional argument (%d given)", function, @intCast(positional));
    if (positional == 1) try takeFile(file_like, try py.tupleItem(args, 0));
    const keywords = kwargs orelse return;

    var position: c.Py_ssize_t = 0;
    var key: [*c]py.Object = null;
    var value: [*c]py.Object = null;
    while (c.PyDict_Next(keywords, &position, &key, &value) != 0) {
        const name = try py.utf8(key);
        if (std.mem.eql(u8, name, "file_like")) {
            if (positional == 1) return py.formatErrorPair(py.dynamic.exc_type_error, "%s() got multiple values for argument '%s'", function, name);
            try takeFile(file_like, value);
        } else if (std.mem.eql(u8, name, "read_size")) {
            // The conversion of an int that is not exact is what CPython
            // says about it.
            const size = c.PyLong_AsSsize_t(value);
            if (size < 0) {
                if (c.PyErr_Occurred() != null) return error.Python;
                return py.formatErrorPair(py.dynamic.exc_value_error, "%s() argument '%s' must be non-negative", function, name);
            }
            options.read_size = @intCast(size);
        } else if (std.mem.eql(u8, name, "use_list")) {
            options.use_list = try truth(value);
        } else if (std.mem.eql(u8, name, "raw")) {
            options.raw = try truth(value);
        } else if (std.mem.eql(u8, name, "strict_map_key")) {
            options.strict_map_key = try truth(value);
        } else if (std.mem.eql(u8, name, "use_array")) {
            options.use_array = try truth(value);
        } else if (std.mem.eql(u8, name, "compatible_mode")) {
            options.compatible_mode = try truth(value);
        } else if (std.mem.eql(u8, name, "timestamp")) {
            if (!py.isA(value, py.dynamic.long_type)) return py.typeError("an integer is required");
            const kind = c.PyLong_AsLong(value);
            if (kind < 0 or kind > 3) {
                if (c.PyErr_Occurred() != null) return error.Python;
                return py.valueError("timestamp must be 0..3");
            }
            options.timestamp = @intCast(kind);
        } else if (std.mem.eql(u8, name, "unicode_errors")) {
            if (py.isNone(value)) {
                options.unicode_errors.clear();
            } else if (py.isA(value, py.dynamic.unicode_type)) {
                options.unicode_errors.set(value);
            } else {
                return py.typeError("unicode_errors must be a str or None");
            }
        } else if (std.mem.eql(u8, name, "object_hook")) {
            try takeHook(&options.object_hook, value, name);
        } else if (std.mem.eql(u8, name, "object_pairs_hook")) {
            try takeHook(&options.object_pairs_hook, value, name);
        } else if (std.mem.eql(u8, name, "list_hook")) {
            try takeHook(&options.list_hook, value, name);
        } else if (std.mem.eql(u8, name, "ext_hook")) {
            try takeHook(&options.ext_hook, value, name);
        } else if (std.mem.eql(u8, name, "max_buffer_size")) {
            try takeLength(&options.max_buffer_size, value, function, name);
        } else if (std.mem.eql(u8, name, "max_str_len")) {
            try takeLength(&options.max_str_len, value, function, name);
        } else if (std.mem.eql(u8, name, "max_bin_len")) {
            try takeLength(&options.max_bin_len, value, function, name);
        } else if (std.mem.eql(u8, name, "max_array_len")) {
            try takeLength(&options.max_array_len, value, function, name);
        } else if (std.mem.eql(u8, name, "max_map_len")) {
            try takeLength(&options.max_map_len, value, function, name);
        } else if (std.mem.eql(u8, name, "max_ext_len")) {
            try takeLength(&options.max_ext_len, value, function, name);
        } else {
            return py.formatErrorPair(py.dynamic.exc_type_error, "%s() got an unexpected keyword argument '%s'", function, name);
        }
    }
}

fn scannerOptions(options: *const Options) impl.Scanner.Options {
    return .{
        .max_depth = max_depth,
        .max_string_len = options.max_str_len,
        .max_binary_len = options.max_bin_len,
        .max_ext_len = options.max_ext_len,
        .max_array_len = options.max_array_len,
        .max_map_len = options.max_map_len,
        .compatible_mode = options.compatible_mode,
    };
}

// Input that arrives in pieces

/// Input that is fed in, or read from a file.
pub const Stream = struct {
    /// Chunks that were fed before the scanner needed them. The scanner
    /// takes one at a time.
    pending: std.ArrayList(*py.Object) = .empty,
    pending_bytes: usize = 0,
    /// The chunk the scanner is reading, which it references.
    input: py.Owned = .{},
    /// The bytes of the chunks before `input`, which are all consumed.
    consumed: u64 = 0,
    file_like: py.Owned = .{},
    read_size: usize,
    /// The most bytes that may wait to be unpacked. 0 is no limit.
    limit: usize = 0,
    /// The file said that it has nothing more.
    eof: bool = false,

    pub fn deinit(self: *Stream) void {
        for (self.pending.items) |chunk| py.decref(chunk);
        self.pending.deinit(py.allocator);
        self.input.clear();
        self.file_like.clear();
    }

    /// The bytes that were fed or read and are not unpacked yet.
    pub fn waiting(self: *const Stream, d: *const Decoder) usize {
        return self.pending_bytes + (d.scanner.input.len - d.scanner.cursor);
    }

    /// Hands the next chunk to the scanner. False when there is none.
    fn refill(self: *Stream, d: *Decoder) py.Error!bool {
        var chunk: *py.Object = undefined;
        if (self.pending.items.len > 0) {
            chunk = self.pending.orderedRemove(0);
            self.pending_bytes -= try py.sizeOf(chunk);
        } else {
            const file = self.file_like.get() orelse return false;
            if (self.eof) return false;
            // The file is not asked for more than the limit leaves room.
            var size = self.read_size;
            if (self.limit != 0) size = @min(size, self.limit - self.waiting(d));
            const amount = try py.intFromSize(size);
            defer py.decref(amount);
            const data = try py.callMethod(file, "read", .{amount});
            defer py.decref(data);
            // An empty read is the end of the file, for good.
            if (!try truth(data)) {
                self.eof = true;
                d.scanner.endInput();
                return false;
            }
            if (!py.isA(data, py.dynamic.bytes_type)) {
                const name = try py.typeNameOf(data);
                defer py.decref(name);
                return py.formatError(py.dynamic.exc_type_error, "expected bytes, %s found", try py.utf8(name));
            }
            chunk = data;
            py.incref(chunk);
        }
        if (self.input.get()) |old| self.consumed += try py.sizeOf(old);
        self.input.set(chunk);
        d.scanner.feedInput(try py.bytesOf(chunk));
        return true;
    }
};

/// A container that is being filled.
pub const Frame = struct {
    /// The list, the dict, or the list of pairs. Null when a header reader
    /// opened the container, and its values go to the caller.
    container: ?*py.Object = null,
    is_map: bool = false,
    /// The key of the entry whose value is to come.
    key: py.Owned = .{},
    /// How many values the list has. It is made with room for them all.
    filled: usize = 0,
};

/// A method of the unpacker that reads values. One cannot take over from
/// the other while a value is incomplete.
const Method = enum { construct, skip };

/// What a payload that is being joined from pieces holds.
const Payload = union(enum) { text, binary, ext: i8 };

// The decoder

/// Reads tokens and builds values.
pub const Decoder = struct {
    state: *State,
    options: *const Options,
    scanner: impl.Scanner,
    frames: std.ArrayList(Frame) = .empty,
    /// The pieces of a payload that spans chunks of input.
    part: std.ArrayList(u8) = .empty,
    part_kind: Payload = .binary,
    /// Null while the input is complete.
    stream: ?*Stream = null,
    /// How many packed messages are open around this one.
    nesting: usize = 0,
    /// The method whose value is still incomplete, if any.
    pending: ?Method = null,
    /// The input had a byte that is no format. Reading on does not help,
    /// so every call says so again.
    failed: bool = false,

    /// Reads the complete document in `input`.
    pub fn over(state: *State, options: *const Options, input: []const u8, nesting: usize) Decoder {
        var d = Decoder{
            .state = state,
            .options = options,
            .scanner = impl.Scanner.initCompleteInput(py.allocator, input),
            .nesting = nesting,
        };
        d.scanner.setOptions(scannerOptions(options));
        return d;
    }

    /// Reads what `stream` supplies.
    pub fn streaming(state: *State, options: *const Options, stream: *Stream) Decoder {
        var d = Decoder{
            .state = state,
            .options = options,
            .scanner = impl.Scanner.initStreaming(py.allocator),
            .stream = stream,
        };
        d.scanner.setOptions(scannerOptions(options));
        return d;
    }

    pub fn deinit(self: *Decoder) void {
        self.clearFrames();
        self.frames.deinit(py.allocator);
        self.part.deinit(py.allocator);
        self.scanner.deinit();
    }

    /// Forgets the value that was being built.
    pub fn clearFrames(self: *Decoder) void {
        for (self.frames.items) |*frame| {
            py.decrefOpt(frame.container);
            frame.key.clear();
        }
        self.frames.clearRetainingCapacity();
        self.part.clearRetainingCapacity();
    }

    /// The position of the next value in the input.
    pub fn tell(self: *const Decoder) u64 {
        const before = if (self.stream) |stream| stream.consumed else 0;
        return before + self.scanner.cursor;
    }

    /// Reports a failure with an exception of the module.
    fn fail(self: *Decoder, class: *py.Object, message: [*:0]const u8) Error {
        _ = self;
        c.PyErr_SetString(class, message);
        return error.Python;
    }

    /// The input ended inside a value. A stream that ends just stops; a
    /// call that asked for a value reports what is missing.
    fn incomplete(self: *Decoder) Error {
        if (self.stream != null) return error.NoMoreData;
        return self.fail(py.dynamic.exc_value_error, "Unpack failed: incomplete input");
    }

    fn raise(self: *Decoder, err: anyerror) Error {
        return switch (err) {
            error.SyntaxError => {
                self.failed = true;
                return self.fail(self.state.format_error.get().?, "");
            },
            error.ExceededDepthLimit => self.fail(self.state.stack_error.get().?, ""),
            error.UnexpectedEndOfInput => self.incomplete(),
            error.ValueTooLong => {
                // The scanner says what was too long, and for which limit.
                const long = self.scanner.too_long.?;
                const name: [*:0]const u8 = switch (long.kind) {
                    .string => "str",
                    .binary => "bin",
                    .ext => "ext",
                    .array => "array",
                    .map => "map",
                };
                _ = c.PyErr_Format(py.dynamic.exc_value_error, "%llu exceeds max_%s_len(%llu)", @as(c_ulonglong, @intCast(long.length)), name, @as(c_ulonglong, @intCast(long.limit)));
                return error.Python;
            },
            error.OutOfMemory => py.fail(error.OutOfMemory),
            else => py.typeError("unpacking failed"),
        };
    }

    /// Gets more input. False when there is none.
    fn refill(self: *Decoder) Error!bool {
        const stream = self.stream orelse return false;
        // What a file adds is bounded, as what is fed is.
        if (stream.file_like.get() != null and stream.limit != 0 and stream.waiting(self) >= stream.limit) {
            return self.fail(self.state.buffer_full.get().?, "");
        }
        return stream.refill(self);
    }

    /// What a method says when another one is still inside a value.
    fn switched(self: *Decoder) Error {
        _ = self;
        return py.valueError("Cannot switch unpacking methods while an object is incomplete");
    }

    /// The next token, with more input when the scanner runs dry.
    pub inline fn nextToken(self: *Decoder) Error!impl.Token {
        if (self.failed) return self.fail(self.state.format_error.get().?, "");
        while (true) {
            return self.scanner.next() catch |err| switch (err) {
                error.BufferUnderrun => {
                    if (try self.refill()) continue;
                    return error.NoMoreData;
                },
                else => return self.raise(err),
            };
        }
    }

    /// The kind of the next token, with more input when the scanner runs
    /// dry. Null when there is no next token.
    fn peekToken(self: *Decoder) Error!?impl.TokenType {
        if (self.failed) return self.fail(self.state.format_error.get().?, "");
        while (true) {
            const kind = self.scanner.peekNextTokenType() catch |err| switch (err) {
                error.BufferUnderrun => {
                    if (try self.refill()) continue;
                    return null;
                },
                else => return self.raise(err),
            };
            return if (kind == .end_of_document) null else kind;
        }
    }

    /// The next token when it is of the kind `want`. Null when the next
    /// one is of another kind.
    fn nextTokenIf(self: *Decoder, want: impl.TokenType) Error!?impl.Token {
        const kind = (try self.peekToken()) orelse return error.NoMoreData;
        if (kind != want) return null;
        return try self.nextToken();
    }

    /// Whether a value is incomplete: a container is being built, or a
    /// header or a payload is only partly read.
    fn valueIncomplete(self: *const Decoder) bool {
        for (self.frames.items) |*frame| {
            if (frame.container != null) return true;
        }
        return self.scanner.valueInProgress();
    }

    /// The next value of the input.
    pub fn next(self: *Decoder) Error!*py.Object {
        if (self.pending) |method| {
            if (method != .construct) return self.switched();
        }
        self.pending = null;
        const value = self.readValue() catch |err| {
            if (err == error.NoMoreData and self.valueIncomplete()) self.pending = .construct;
            return err;
        };
        return value;
    }

    fn readValue(self: *Decoder) Error!*py.Object {
        while (true) {
            const token = try self.nextToken();
            switch (token) {
                .array_begin => |n| try self.open(false, @intCast(n)),
                .map_begin => |n| try self.open(true, @intCast(n)),
                .array_end => {
                    if (try self.close(false)) |result| return result;
                },
                .map_end => {
                    if (try self.close(true)) |result| return result;
                },
                .end_of_document => return error.NoMoreData,
                // What is one object already, which is nearly every value,
                // goes to its place without a detour.
                .int => |n| if (try self.attach(try py.intFrom(n))) |result| return result,
                .uint => |n| if (try self.attach(try py.intFromUnsigned(n))) |result| return result,
                .float => |f| if (try self.attach(try py.floatOf(f))) |result| return result,
                .nil => if (try self.attach(py.kept(py.none()))) |result| return result,
                .boolean => |b| if (try self.attach(py.kept(py.boolOf(b)))) |result| return result,
                .string, .binary => |s| {
                    const direct = if (token == .string) try self.completeText(s) else try self.completeBinary(s);
                    // What is not whole joins the pieces that came before.
                    const made = direct orelse (try self.tokenValue(token)) orelse continue;
                    if (try self.attach(made)) |result| return result;
                },
                else => {
                    if (try self.tokenValue(token)) |made| {
                        if (try self.attach(made)) |result| return result;
                    }
                },
            }
        }
    }

    /// The object of a str that is the whole payload, or null when pieces
    /// of it came before and wait in `part`.
    inline fn completeText(self: *Decoder, s: []const u8) Error!?*py.Object {
        if (self.part.items.len != 0) return null;
        if (self.options.raw) return py.bytes(s);
        return py.strUtf8(s, try self.errorHandler());
    }

    /// The bytes of a bin that is the whole payload, or null when pieces
    /// of it came before and wait in `part`.
    inline fn completeBinary(self: *Decoder, s: []const u8) Error!?*py.Object {
        if (self.part.items.len != 0) return null;
        return py.bytes(s);
    }

    /// The handler for encoding errors, as CPython spells it.
    fn errorHandler(self: *Decoder) Error!?[*:0]const u8 {
        const handler = self.options.unicode_errors.get() orelse return null;
        return c.PyUnicode_AsUTF8AndSize(handler, null);
    }

    /// Skips the next value, with everything in it.
    pub fn skip(self: *Decoder) Error!void {
        if (self.pending) |method| {
            if (method != .skip) return self.switched();
        }
        self.pending = null;
        self.endReaders() catch |err| {
            if (err != error.NoMoreData) return err;
        };
        self.skipRest() catch |err| {
            if (err == error.NoMoreData and self.scanner.skipInProgress()) self.pending = .skip;
            return err;
        };
    }

    fn skipRest(self: *Decoder) Error!void {
        while (true) {
            self.scanner.skipValue() catch |err| switch (err) {
                error.BufferUnderrun => {
                    if (try self.refill()) continue;
                    return error.NoMoreData;
                },
                error.UnexpectedEndOfInput => return self.incomplete(),
                else => return self.raise(err),
            };
            return;
        }
    }

    /// Opens the array or the map that comes next, so that its values go
    /// to the caller. The number of elements, or of pairs, is the result.
    pub fn readHeader(self: *Decoder, is_map: bool) Error!usize {
        if (self.pending != null) return self.switched();
        try self.endReaders();
        const want: impl.TokenType = if (is_map) .map_begin else .array_begin;
        const token = (try self.nextTokenIf(want)) orelse return self.fail(py.dynamic.exc_value_error, "Unexpected type header on stream");
        const count: usize = if (is_map) token.map_begin else token.array_begin;
        self.frames.append(py.allocator, .{ .is_map = is_map }) catch return error.OutOfMemory;
        return count;
    }

    /// The next `n` bytes of the input, whatever they are, and fewer when
    /// the input holds less. What a file has beyond that is read from it
    /// directly.
    pub fn readBytes(self: *Decoder, n: usize) Error!*py.Object {
        if (self.pending != null) return self.switched();
        self.endReaders() catch |err| {
            if (err != error.NoMoreData) return err;
        };
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(py.allocator);
        while (out.items.len < n) {
            // The scanner hands out what is left of the input it reads.
            const available = self.scanner.input.len - self.scanner.cursor;
            if (available == 0) {
                // The next chunk that was fed.
                if (try self.refill()) continue;
                break;
            }
            const bytes = self.scanner.takeRaw(n - out.items.len) catch break;
            out.appendSlice(py.allocator, bytes) catch return error.OutOfMemory;
        }
        if (out.items.len < n) {
            if (self.stream) |stream| {
                if (stream.file_like.get()) |file| try self.readRest(&out, file, n - out.items.len);
            }
        }
        return py.bytes(out.items);
    }

    /// Reads what is missing for `readBytes` from the file, past what the
    /// scanner holds.
    fn readRest(self: *Decoder, out: *std.ArrayList(u8), file: *py.Object, missing: usize) Error!void {
        const stream = self.stream.?;
        const amount = try py.intFromSize(missing);
        defer py.decref(amount);
        const data = try py.callMethod(file, "read", .{amount});
        defer py.decref(data);
        if (!py.isA(data, py.dynamic.bytes_type)) {
            const name = try py.typeNameOf(data);
            defer py.decref(name);
            return py.formatError(py.dynamic.exc_type_error, "expected bytes, %s found", try py.utf8(name));
        }
        const bytes = try py.bytesOf(data);
        out.appendSlice(py.allocator, bytes) catch return error.OutOfMemory;
        stream.consumed += bytes.len;
    }

    /// Closes the containers that a header reader opened once all their
    /// values went out: the stream has no end marker to do it.
    fn endReaders(self: *Decoder) Error!void {
        while (self.frames.items.len > 0) {
            if (self.frames.items[self.frames.items.len - 1].container != null) return;
            const kind = (try self.peekToken()) orelse return error.NoMoreData;
            if (kind != .array_end and kind != .map_end) return;
            _ = try self.nextToken();
            _ = self.frames.pop();
        }
    }

    /// The object of a token that carries one. Null for a piece of a
    /// payload, which waits for the rest.
    inline fn tokenValue(self: *Decoder, token: impl.Token) Error!?*py.Object {
        switch (token) {
            .nil => return py.kept(py.none()),
            .boolean => |b| return py.kept(py.boolOf(b)),
            .int => |n| return py.intFrom(n),
            .uint => |n| return py.intFromUnsigned(n),
            .float => |f| return py.floatOf(f),
            .complex => |z| return py.complexOf(z.re, z.im),
            .string, .allocated_string => |s| return try self.joined(s, false, .text),
            .partial_string => |s| return try self.joined(s, true, .text),
            .binary, .allocated_binary => |s| return try self.joined(s, false, .binary),
            .partial_binary => |s| return try self.joined(s, true, .binary),
            .ext, .allocated_ext => |e| return try self.joined(e.data, false, .{ .ext = e.code }),
            .partial_ext => |e| return try self.joined(e.data, true, .{ .ext = e.code }),
            else => return self.fail(py.dynamic.exc_runtime_error, "a container token where a value was due"),
        }
    }

    /// The object of a payload, or null until its last piece has come.
    fn joined(self: *Decoder, bytes: []const u8, partial: bool, payload: Payload) Error!?*py.Object {
        if (!partial and self.part.items.len == 0) return try self.makePayload(payload, bytes);
        if (self.part.items.len == 0) self.part_kind = payload;
        self.part.appendSlice(py.allocator, bytes) catch return error.OutOfMemory;
        if (partial) return null;
        // The object is made before the pieces are dropped.
        const kind = self.part_kind;
        defer self.part.clearRetainingCapacity();
        return self.makePayload(kind, self.part.items);
    }

    fn makePayload(self: *Decoder, payload: Payload, bytes: []const u8) Error!*py.Object {
        switch (payload) {
            .ext => |code| return self.extValue(code, bytes),
            .text => if (!self.options.raw) return self.text(bytes),
            .binary => {},
        }
        return py.bytes(bytes);
    }

    /// A str, decoded as UTF-8.
    fn text(self: *Decoder, bytes: []const u8) Error!*py.Object {
        const errors: [*c]const u8 = if (self.options.unicode_errors.get()) |handler| c.PyUnicode_AsUTF8AndSize(handler, null) else null;
        return py.strUtf8(bytes, errors);
    }

    /// Starts a container, which its end token closes.
    fn open(self: *Decoder, is_map: bool, count: usize) Error!void {
        // A container that is the key of an entry is not refused here: a
        // hook may still turn it into a str, and what it is in the end is
        // checked when the key is put in place.
        const pairs = is_map and self.options.object_pairs_hook.get() != null;
        // With use_list off the list becomes a tuple at the end, so that
        // list_hook still sees a list. A list has room for all its values
        // from the start, and each takes its place without a count of its
        // references.
        const container = if (is_map and !pairs) try py.dictNew() else try py.listNew(count);
        errdefer py.decref(container);
        self.frames.append(py.allocator, .{
            .container = container,
            .is_map = is_map,
        }) catch return error.OutOfMemory;
    }

    /// Ends the container on top of the frames, which its end token says.
    /// The result is its value once it is attached to what holds it.
    fn close(self: *Decoder, is_map: bool) Error!?*py.Object {
        var frame = self.frames.pop() orelse return self.fail(py.dynamic.exc_runtime_error, "a container ends that never began");
        frame.key.clear();
        // A container that a header reader opened hands its values to the
        // caller, so there is nothing to make of it.
        const container = frame.container orelse return null;
        const result = if (is_map) try self.closeMap(container) else try self.closeArray(container);
        return self.attach(result);
    }

    /// Whether a key of a map is allowed.
    fn checkKey(self: *Decoder, key: *py.Object) Error!void {
        if (!self.options.strict_map_key) return;
        if (py.isA(key, py.dynamic.unicode_type) or py.isA(key, py.dynamic.bytes_type)) return;
        const name = try py.typeNameOf(key);
        defer py.decref(name);
        return py.formatError(py.dynamic.exc_value_error, "%s is not allowed for map key when strict_map_key=True", try py.utf8(name));
    }

    /// The value of a finished array, after `list_hook`.
    fn closeArray(self: *Decoder, list: *py.Object) Error!*py.Object {
        defer py.decref(list);
        if (self.options.list_hook.get()) |hook| {
            // The hook result is owned, and is the value whatever use_list
            // says, as in msgpack.
            return py.call(hook, .{list});
        }
        // Without a hook the list is what was decoded: we own it.
        if (self.options.use_list) return py.kept(list);
        // A tuple is what was asked for; it holds its own references to
        // the items, and the list goes with the defer above.
        return py.object(c.PyList_AsTuple(list));
    }

    /// The value of a finished map, after the hooks.
    fn closeMap(self: *Decoder, container: *py.Object) Error!*py.Object {
        defer py.decref(container);
        if (self.options.object_pairs_hook.get()) |hook| return py.call(hook, .{container});
        if (self.options.object_hook.get()) |hook| return py.call(hook, .{container});
        py.incref(container);
        return container;
    }

    /// Puts a finished value where it belongs, and owns it from here on.
    /// The result is the value once nothing holds it: for a container that
    /// a header reader opened, or at the top level.
    fn attach(self: *Decoder, value: *py.Object) Error!?*py.Object {
        if (self.frames.items.len == 0) return value;
        const frame = &self.frames.items[self.frames.items.len - 1];
        // A container that a header reader opened hands its values to the
        // caller.
        const container = frame.container orelse return value;
        if (!frame.is_map) {
            // The list takes over the reference.
            try py.listSet(container, frame.filled, value);
            frame.filled += 1;
            return null;
        }
        if (frame.key.get() == null) {
            // A key, which stays until its value comes.
            self.checkKey(value) catch |err| {
                py.decref(value);
                return err;
            };
            frame.key.take(value);
            return null;
        }
        // The value of an entry.
        const key = frame.key.get().?;
        if (py.isA(container, py.dynamic.dict_type)) {
            try py.dictSet(container, key, value);
            py.decref(value);
        } else {
            const pair = try py.tupleNew(2);
            py.incref(key);
            _ = c.PyTuple_SetItem(pair, 0, key);
            _ = c.PyTuple_SetItem(pair, 1, value);
            // The list of pairs takes over the pair.
            try py.listSet(container, frame.filled, pair);
            frame.filled += 1;
        }
        frame.key.clear();
        return null;
    }

    // Extensions

    /// The value of an extension.
    fn extValue(self: *Decoder, code: i8, data: []const u8) Error!*py.Object {
        // An int is an int, whatever width it took, and a timestamp is
        // what the timestamp option says.
        if (code == @backingInt(ExtMarker.timestamp)) return self.timestampValue(data);
        // The hook sees every other extension, the official types of
        // msgpack++ included, as in msgpack.
        if (self.options.ext_hook.get()) |hook| {
            const code_object = try py.intFrom(code);
            defer py.decref(code_object);
            const bytes = try py.bytes(data);
            defer py.decref(bytes);
            return py.call(hook, .{ code_object, bytes });
        }
        if (code == @backingInt(ExtMarker.ap_pos_int)) return self.intValue(data, false);
        if (code == @backingInt(ExtMarker.ap_neg_int)) return self.intValue(data, true);
        if (code == @backingInt(ExtMarker.ap_float)) return self.fractionValue(data);
        if (code == @backingInt(ExtMarker.ap_decimal)) return self.decimalValue(data);
        if (code == @backingInt(ExtMarker.packed_msg)) return self.messageValue(data, false);
        if (code == @backingInt(ExtMarker.deflated_msg)) return self.messageValue(data, true);
        const array = @backingInt(ExtMarker.num_nd_array);
        if (code >= array and code <= array + 3) return self.typedArrayValue(code, data);
        const bytes = try py.bytes(data);
        defer py.decref(bytes);
        const class: *py.Type = @ptrCast(@alignCast(self.state.ext_type.get().?));
        return ext_type.create(class, code, bytes);
    }

    /// The decimal digits of a big-endian magnitude, without leading
    /// zeros and ending in a zero byte, for the digits of a `Decimal`. The
    /// conversion runs here, since Python limits the digits that `int`
    /// and `str` convert. The caller frees them.
    fn decimalString(bytes: []const u8) py.Error![]u8 {
        var start: usize = 0;
        while (start < bytes.len and bytes[start] == 0) start += 1;
        var work: std.ArrayList(u8) = .empty;
        defer work.deinit(py.allocator);
        work.appendSlice(py.allocator, bytes[start..]) catch return error.OutOfMemory;

        // Divide by 10^9 as long as anything is left. Each remainder is
        // nine digits.
        var groups: std.ArrayList(u32) = .empty;
        defer groups.deinit(py.allocator);
        while (work.items.len > 0) {
            var remainder: u64 = 0;
            var first_nonzero: usize = work.items.len;
            for (work.items, 0..) |*byte, i| {
                const dividend = remainder << 8 | byte.*;
                byte.* = @intCast(dividend / 1_000_000_000);
                remainder = dividend % 1_000_000_000;
                if (byte.* != 0 and i < first_nonzero) first_nonzero = i;
            }
            groups.append(py.allocator, @intCast(remainder)) catch return error.OutOfMemory;
            // What is left of the number, without its leading zeros.
            std.mem.copyForwards(u8, work.items, work.items[first_nonzero..]);
            work.shrinkRetainingCapacity(work.items.len - first_nonzero);
        }
        if (groups.items.len == 0) groups.append(py.allocator, 0) catch return error.OutOfMemory;

        var digits: std.ArrayList(u8) = .empty;
        errdefer digits.deinit(py.allocator);
        var buffer: [16]u8 = undefined;
        // The most significant group is not padded; the others are.
        const top = groups.items[groups.items.len - 1];
        digits.appendSlice(py.allocator, std.fmt.bufPrint(&buffer, "{d}", .{top}) catch unreachable) catch return error.OutOfMemory;
        var i = groups.items.len - 1;
        while (i > 0) {
            i -= 1;
            const padded = std.fmt.bufPrint(&buffer, "{d:0>9}", .{groups.items[i]}) catch unreachable;
            digits.appendSlice(py.allocator, padded) catch return error.OutOfMemory;
        }
        digits.append(py.allocator, 0) catch return error.OutOfMemory;
        return digits.toOwnedSlice(py.allocator) catch return error.OutOfMemory;
    }

    /// An int from the magnitude of an apint.
    fn intValue(self: *Decoder, data: []const u8, negative: bool) Error!*py.Object {
        _ = self;
        const magnitude = try py.intFromBytes(data);
        if (!negative) return magnitude;
        defer py.decref(magnitude);
        return py.negate(magnitude);
    }

    /// The `Decimal` class, which is imported on first use.
    fn decimalClass(self: *Decoder) py.Error!*py.Object {
        return lib.imported(self.state, "decimal_type", "decimal", "Decimal");
    }

    /// The `Fraction` class, which is imported on first use.
    fn fractionClass(self: *Decoder) py.Error!*py.Object {
        return lib.imported(self.state, "fraction_type", "fractions", "Fraction");
    }

    /// The `array` class, which is imported on first use.
    fn arrayClass(self: *Decoder) py.Error!*py.Object {
        return lib.imported(self.state, "array_type", "array", "array");
    }

    /// The `Decimal` of an ap_decimal. Its digits are the ones on the
    /// wire, trailing zeros included.
    fn decimalValue(self: *Decoder, data: []const u8) Error!*py.Object {
        const decoded = ext.ApDecimal.decode(data) orelse return self.fail(py.dynamic.exc_value_error, "Invalid ap_decimal");
        // The text form, like "-12345E-2", is exact in `Decimal`, keeps the
        // digits as they are, and takes one call instead of one per digit.
        const digits = try decimalString(decoded.mantissa);
        defer py.allocator.free(digits);
        var form: std.ArrayList(u8) = .empty;
        defer form.deinit(py.allocator);
        if (decoded.negative) form.append(py.allocator, '-') catch return error.OutOfMemory;
        form.appendSlice(py.allocator, digits[0 .. digits.len - 1]) catch return error.OutOfMemory;
        var exponent: [32]u8 = undefined;
        const power = std.fmt.bufPrint(&exponent, "E{d}", .{decoded.exponent}) catch unreachable;
        form.appendSlice(py.allocator, power) catch return error.OutOfMemory;
        return py.call(try self.decimalClass(), .{try py.str(form.items)});
    }

    /// The `Fraction` of an ap_float: the mantissa times 2 to the exponent.
    fn fractionValue(self: *Decoder, data: []const u8) Error!*py.Object {
        const decoded = ext.ApFloat.decode(data) orelse return self.fail(py.dynamic.exc_value_error, "Invalid ap_float");
        var mantissa = try py.intFromBytes(decoded.mantissa);
        defer py.decref(mantissa);
        if (decoded.negative) {
            const negated = try py.negate(mantissa);
            py.decref(mantissa);
            mantissa = negated;
        }
        const one = try py.intFrom(1);
        defer py.decref(one);
        // A negative exponent goes into the denominator.
        const negative = decoded.exponent < 0;
        const magnitude: u64 = if (negative) @intCast(-@as(i128, decoded.exponent)) else @intCast(decoded.exponent);
        const shift = try py.intFromUnsigned(magnitude);
        defer py.decref(shift);
        const shifted = try py.shiftLeft(if (negative) one else mantissa, shift);
        defer py.decref(shifted);
        return py.call(try self.fractionClass(), .{ if (negative) mantissa else shifted, if (negative) shifted else one });
    }

    /// The message that a packed_msg or deflated_msg extension holds.
    fn messageValue(self: *Decoder, data: []const u8, deflated: bool) Error!*py.Object {
        if (self.nesting >= max_nesting) return self.fail(py.dynamic.exc_value_error, "packed messages are nested too deeply");
        var plain: []const u8 = data;
        if (deflated) {
            plain = ext.inflate(py.allocator, data) catch |err| {
                if (err == error.OutOfMemory) return py.fail(error.OutOfMemory);
                return self.fail(py.dynamic.exc_value_error, "Invalid deflated_msg");
            };
        }
        defer if (deflated) py.allocator.free(plain);
        return unpackComplete(self.state, self.options, plain, self.nesting + 1);
    }

    /// A timestamp, in the form that the timestamp option asks for.
    fn timestampValue(self: *Decoder, data: []const u8) Error!*py.Object {
        const decoded = ext.Timestamp.decode(data) orelse return self.fail(py.dynamic.exc_value_error, "Invalid Timestamp");
        const seconds = try py.intFrom(decoded.seconds);
        defer py.decref(seconds);
        switch (self.options.timestamp) {
            0 => return timestamp.ofClass(self.state.timestamp.get().?, seconds, decoded.nanoseconds),
            1, 2 => {
                const billion = try py.intFrom(1_000_000_000);
                defer py.decref(billion);
                const scaled = try py.multiply(seconds, billion);
                defer py.decref(scaled);
                const nanoseconds = try py.intFromUnsigned(decoded.nanoseconds);
                defer py.decref(nanoseconds);
                const total = try py.add(scaled, nanoseconds);
                if (self.options.timestamp == 2) return total;
                defer py.decref(total);
                return py.trueDivide(total, billion);
            },
            else => {
                // A timestamp of whole days is a date, whose instant is the
                // midnight UTC of that day.
                if (data.len == 2) return self.dateValue(data);
                return timestamp.toDatetimeValue(seconds, decoded.nanoseconds);
            },
        }
    }

    /// The date that a 16-bit timestamp holds.
    fn dateValue(self: *Decoder, data: []const u8) Error!*py.Object {
        const days = std.mem.readInt(u16, data[0..2], .big);
        const date = try lib.imported(self.state, "date_type", "datetime", "date");
        const ordinal = try py.intFrom(719_163 + @as(i64, days));
        defer py.decref(ordinal);
        return py.callMethod(date, "fromordinal", .{ordinal});
    }

    /// A typed array as lists by its dimensions, or with `array.array` at
    /// the innermost dimension.
    fn typedArrayValue(self: *Decoder, code: i8, data: []const u8) Error!*py.Object {
        const header = ext.TypedArrayHeader.decode(code, data) orelse return self.fail(py.dynamic.exc_value_error, "Invalid typed array");
        const flat_list = try self.elements(header);
        defer py.decref(flat_list);

        const dims = py.allocator.alloc(u64, header.ndim) catch return error.OutOfMemory;
        defer py.allocator.free(dims);
        for (dims, 0..) |*dim, i| dim.* = header.dim(i);

        // Borrowed element pointers, which the flat list keeps alive.
        const total = try py.sizeOf(flat_list);
        const items = py.allocator.alloc(*py.Object, total) catch return error.OutOfMemory;
        defer py.allocator.free(items);
        for (items, 0..) |*item, i| item.* = try py.listItem(flat_list, i);

        // In a column-major array the first dimension is the contiguous
        // one, so the lists of the result stride through the elements.
        if (header.column_major) return self.columns(header, items, dims, 0, 1);
        var index: usize = 0;
        return self.shape(header, items, dims, &index);
    }

    /// The values of a column-major typed array. The elements of one list
    /// are `stride` apart and start at `offset`.
    fn columns(self: *Decoder, header: ext.TypedArrayHeader, items: []const *py.Object, dims: []const u64, offset: usize, stride: usize) Error!*py.Object {
        const count: usize = @intCast(dims[0]);
        if (dims.len == 1) {
            const list = try py.listNew(0);
            errdefer py.decref(list);
            for (0..count) |i| try py.listAppend(list, items[offset + i * stride]);
            if (try self.asArrayIfNeeded(header, list)) |array| {
                py.decref(list);
                return array;
            }
            return list;
        }
        const list = try py.listNew(0);
        errdefer py.decref(list);
        for (0..count) |i| {
            const inner = try self.columns(header, items, dims[1..], offset + i * stride, stride * count);
            py.listAppend(list, inner) catch |err| {
                py.decref(inner);
                return err;
            };
            // The list takes its own reference.
            py.decref(inner);
        }
        return list;
    }

    /// An `array.array` in place of the innermost list of numbers when the
    /// option asks for one and the element has a type code.
    fn asArrayIfNeeded(self: *Decoder, header: ext.TypedArrayHeader, list: *py.Object) Error!?*py.Object {
        if (!self.options.use_array or header.bools) return null;
        return self.asArray(header.elem, list);
    }

    /// The values of one dimension of a typed array, in nested lists.
    fn shape(self: *Decoder, header: ext.TypedArrayHeader, items: []const *py.Object, dims: []const u64, index: *usize) Error!*py.Object {
        const count: usize = @intCast(dims[0]);
        const list = try py.listNew(0);
        errdefer py.decref(list);
        if (dims.len == 1) {
            for (0..count) |i| try py.listAppend(list, items[index.* + i]);
            index.* += count;
            if (try self.asArrayIfNeeded(header, list)) |array| {
                py.decref(list);
                return array;
            }
            return list;
        }
        for (0..count) |_| {
            const inner = try self.shape(header, items, dims[1..], index);
            py.listAppend(list, inner) catch |err| {
                py.decref(inner);
                return err;
            };
            // The list takes its own reference.
            py.decref(inner);
        }
        return list;
    }

    /// A list of numbers as an `array.array`, or null when the element has
    /// no type code.
    fn asArray(self: *Decoder, elem: ext.Elem, list: *py.Object) Error!?*py.Object {
        const code: [*:0]const u8 = switch (elem.kind) {
            .uint => switch (elem.bits) {
                8 => "B",
                16 => "H",
                32 => "I",
                64 => "Q",
                else => return null,
            },
            .sint => switch (elem.bits) {
                8 => "b",
                16 => "h",
                32 => "i",
                64 => "q",
                else => return null,
            },
            .float => switch (elem.bits) {
                32 => "f",
                64 => "d",
                else => return null,
            },
            .complex => return null,
        };
        const type_code = try py.strZ(code);
        defer py.decref(type_code);
        return py.call(try self.arrayClass(), .{ type_code, list });
    }

    /// The elements of a typed array as a flat list of Python numbers.
    fn elements(self: *Decoder, header: ext.TypedArrayHeader) Error!*py.Object {
        if (header.bools) return self.flat(bool, header);
        return switch (header.elem.kind) {
            .uint => switch (header.elem.bits) {
                8 => self.flat(u8, header),
                16 => self.flat(u16, header),
                32 => self.flat(u32, header),
                else => self.flat(u64, header),
            },
            .sint => switch (header.elem.bits) {
                8 => self.flat(i8, header),
                16 => self.flat(i16, header),
                32 => self.flat(i32, header),
                else => self.flat(i64, header),
            },
            .float => switch (header.elem.bits) {
                16 => self.flat(f16, header),
                32 => self.flat(f32, header),
                64 => self.flat(f64, header),
                else => self.flat(f128, header),
            },
            .complex => switch (header.elem.bits) {
                32 => self.flat(std.math.Complex(f32), header),
                else => self.flat(std.math.Complex(f64), header),
            },
        };
    }

    fn flat(self: *Decoder, comptime T: type, header: ext.TypedArrayHeader) Error!*py.Object {
        const items = impl.decodeElements(T, header, py.allocator) catch |err| {
            if (err == error.OutOfMemory) return py.fail(error.OutOfMemory);
            return self.fail(py.dynamic.exc_value_error, "Invalid typed array");
        };
        defer py.allocator.free(items);
        const list = try py.listNew(items.len);
        errdefer py.decref(list);
        for (items, 0..) |item, i| try py.listSet(list, i, try number(item));
        return list;
    }
};

/// A number as a Python object. Floats come as doubles, complex numbers
/// too.
fn number(item: anytype) py.Error!*py.Object {
    const T = @TypeOf(item);
    return switch (@typeInfo(T)) {
        // The list that takes this steals the reference.
        .bool => py.kept(py.boolOf(item)),
        .int => if (@typeInfo(T).int.signedness == .signed) py.intFrom(@intCast(item)) else py.intFromUnsigned(@intCast(item)),
        .float => py.floatOf(@floatCast(item)),
        .@"struct" => py.complexOf(@floatCast(item.re), @floatCast(item.im)),
        else => @compileError("not a number: " ++ @typeName(T)),
    };
}

/// Decodes the one document in `input`, and nothing after it.
pub fn unpackComplete(state: *State, options: *const Options, input: []const u8, nesting: usize) Error!*py.Object {
    var d = Decoder.over(state, options, input, nesting);
    defer d.deinit();
    const value = try d.next();
    // Nothing may follow the document.
    const rest = d.scanner.next() catch |err| return d.raise(err);
    if (rest != .end_of_document) return d.fail(state.extra_data.get().?, "unpack(b) received extra data.");
    return value;
}
