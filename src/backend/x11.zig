//! X11: XTEST for input, MIT-SCREEN-SAVER for idle time.
//!
//! Speaks the X11 protocol directly, so it needs no X libraries.

const std = @import("std");
const Io = std.Io;
const Environ = std.process.Environ;

const engine = @import("../engine.zig");
const BackendError = engine.BackendError;
const Socket = @import("../socket.zig").Socket;
const Text = @import("../text.zig").Text;

const keysym_shift_left = 0xffe1;
const button_scroll_down = 5;

const Opcode = enum(u8) {
    get_geometry = 14,
    query_pointer = 38,
    get_input_focus = 43,
    query_extension = 98,
    get_keyboard_mapping = 101,
};

const EventType = enum(u8) {
    key_press = 2,
    key_release = 3,
    button_press = 4,
    button_release = 5,
    motion = 6,
};

pub const X11Backend = struct {
    gpa: std.mem.Allocator,
    socket: Socket,
    /// Number of the last sent request.
    sequence: u16 = 0,
    root: u32,
    xtest: u8 = 0,
    screensaver: u8 = 0,
    shift: u8 = 0,
    /// The last reply.
    reply: std.ArrayList(u8) = .empty,
    problem: Text = .empty,

    /// On an error, `problem` describes it.
    pub fn connect(
        gpa: std.mem.Allocator,
        io: Io,
        environ: *const Environ.Map,
        problem: *Text,
    ) BackendError!X11Backend {
        var backend = open(gpa, io, environ) catch |err| {
            problem.* = .print("X11 error: {t}", .{err});
            return error.Temporary;
        };
        errdefer {
            problem.* = backend.problem;
            backend.deinit();
        }
        backend.xtest = try backend.findExtension("XTEST");
        backend.screensaver = try backend.findExtension("MIT-SCREEN-SAVER");
        backend.shift = try backend.findKeycode(keysym_shift_left);
        return backend;
    }

    pub fn deinit(backend: *X11Backend) void {
        backend.reply.deinit(backend.gpa);
        backend.socket.close();
    }

    fn open(gpa: std.mem.Allocator, io: Io, environ: *const Environ.Map) !X11Backend {
        const display = try Display.parse(environ.get("DISPLAY") orelse "");
        var buffer: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "\x00/tmp/.X11-unix/X{d}", .{display.number}) catch unreachable;
        const socket = Socket.connect(path) catch try Socket.connect(path[1..]);
        errdefer socket.close();

        const cookie = loadCookie(gpa, io, environ, display.number);
        const setup = try exchangeSetup(gpa, socket, cookie);
        defer gpa.free(setup);
        return .{
            .gpa = gpa,
            .socket = socket,
            .root = try findRoot(setup, display.screen),
        };
    }

    fn failed(backend: *X11Backend, reason: []const u8) BackendError {
        backend.problem = .print("X11 error: {s}", .{reason});
        return error.Temporary;
    }

    fn findExtension(backend: *X11Backend, name: []const u8) BackendError!u8 {
        var request: Request = .init(.query_extension, 0);
        request.int(u16, @intCast(name.len));
        request.int(u16, 0);
        request.bytes(name);
        const reply = try backend.call(&request);
        const present = reply[8] != 0;
        if (!present) {
            backend.problem = .print("The X server has no {s} extension", .{name});
            return error.Permanent;
        }
        return reply[9];
    }

    fn findKeycode(backend: *X11Backend, keysym: u32) BackendError!u8 {
        // The protocol guarantees that keycodes are in this range.
        const first = 8;
        const count = 248;
        var request: Request = .init(.get_keyboard_mapping, 0);
        request.int(u8, first);
        request.int(u8, count);
        request.int(u16, 0);
        const reply = backend.call(&request) catch return backend.failed("cannot read the keyboard mapping");
        const per_keycode: usize = @max(reply[1], 1);
        var keysyms = std.mem.window(u8, reply[32..], 4, 4);
        var index: usize = 0;
        while (keysyms.next()) |bytes| : (index += 1) {
            if (bytes.len == 4 and std.mem.readInt(u32, bytes[0..4], .little) == keysym) {
                return std.math.cast(u8, first + index / per_keycode) orelse break;
            }
        }
        return backend.failed("the keyboard has no Shift key");
    }

    pub fn cursor(backend: *X11Backend) BackendError![2]i32 {
        var request: Request = .init(.query_pointer, 0);
        request.int(u32, backend.root);
        const reply = try backend.call(&request);
        return .{
            std.mem.readInt(i16, reply[16..18], .little),
            std.mem.readInt(i16, reply[18..20], .little),
        };
    }

    pub fn prepare(_: *X11Backend) BackendError!void {}

    pub fn idleTime(backend: *X11Backend) BackendError!u64 {
        var request: Request = .initExtension(backend.screensaver, 1);
        request.int(u32, backend.root);
        const reply = try backend.call(&request);
        return std.mem.readInt(u32, reply[16..20], .little);
    }

    pub fn moveMouse(backend: *X11Backend, dx: i32, dy: i32) BackendError!void {
        // Asked each time, because the resolution can change.
        var request: Request = .init(.get_geometry, 0);
        request.int(u32, backend.root);
        const reply = try backend.call(&request);
        const screen: engine.Screen = .{
            .width = std.mem.readInt(u16, reply[16..18], .little),
            .height = std.mem.readInt(u16, reply[18..20], .little),
        };
        const x, const y = screen.target(try backend.cursor(), .{ dx, dy });
        try backend.fake(.motion, 0, .{
            std.math.cast(i16, x) orelse return backend.failed("the screen is too large"),
            std.math.cast(i16, y) orelse return backend.failed("the screen is too large"),
        });
    }

    pub fn scroll(backend: *X11Backend) BackendError!void {
        for (0..2) |_| {
            try backend.fake(.button_press, button_scroll_down, .{ 0, 0 });
            try backend.fake(.button_release, button_scroll_down, .{ 0, 0 });
        }
    }

    pub fn tapShift(backend: *X11Backend) BackendError!void {
        try backend.fake(.key_press, backend.shift, .{ 0, 0 });
        try backend.fake(.key_release, backend.shift, .{ 0, 0 });
    }

    fn fake(backend: *X11Backend, event: EventType, detail: u8, position: [2]i16) BackendError!void {
        var request: Request = .initExtension(backend.xtest, 2);
        request.int(u8, @backingInt(event));
        request.int(u8, detail);
        request.int(u16, 0);
        request.int(u32, 0); // Now.
        request.int(u32, backend.root);
        request.zeros(8);
        request.int(i16, position[0]);
        request.int(i16, position[1]);
        request.zeros(8);
        const checked = try backend.send(&request);

        // The request has no reply. The one to the next request shows that the
        // server has handled both.
        var sync: Request = .init(.get_input_focus, 0);
        const last = try backend.send(&sync);
        while (true) {
            const answer = try backend.receive();
            if (answer.sequence == checked and answer.kind == .failure) {
                return backend.failed("the server rejected simulated input");
            }
            if (answer.sequence == last) return;
        }
    }

    /// Sends a request and returns its reply of at least 32 bytes.
    fn call(backend: *X11Backend, request: *Request) BackendError![]const u8 {
        const sequence = try backend.send(request);
        while (true) {
            const answer = try backend.receive();
            if (answer.sequence != sequence) continue;
            switch (answer.kind) {
                .reply => return backend.reply.items,
                .failure => return backend.failed("the server rejected a request"),
                .event => {},
            }
        }
    }

    fn send(backend: *X11Backend, request: *Request) BackendError!u16 {
        backend.socket.write(request.finish()) catch return backend.failed("connection lost");
        backend.sequence +%= 1;
        return backend.sequence;
    }

    const Answer = struct {
        kind: enum { failure, reply, event },
        sequence: u16,
    };

    /// Reads one message into `reply`.
    fn receive(backend: *X11Backend) BackendError!Answer {
        return backend.receiveInner() catch |err| switch (err) {
            error.OutOfMemory => backend.failed("out of memory"),
            else => backend.failed("connection lost"),
        };
    }

    fn receiveInner(backend: *X11Backend) !Answer {
        const reply = &backend.reply;
        try reply.resize(backend.gpa, 32);
        try backend.socket.readAll(reply.items);
        const generic_event = 35;
        const code = reply.items[0] & 0x7f;
        if (code == 1 or code == generic_event) {
            const extra = @as(usize, std.mem.readInt(u32, reply.items[4..8], .little)) * 4;
            try reply.resize(backend.gpa, 32 + extra);
            try backend.socket.readAll(reply.items[32..]);
        }
        return .{
            .kind = switch (code) {
                0 => .failure,
                1 => .reply,
                else => .event,
            },
            .sequence = std.mem.readInt(u16, reply.items[2..4], .little),
        };
    }
};

/// Builds a request. All of them are short, so the size is fixed.
const Request = struct {
    buffer: [64]u8 = @splat(0),
    len: usize = 4,

    fn init(opcode: Opcode, detail: u8) Request {
        return .initExtension(@backingInt(opcode), detail);
    }

    fn initExtension(opcode: u8, detail: u8) Request {
        var request: Request = .{};
        request.buffer[0] = opcode;
        request.buffer[1] = detail;
        return request;
    }

    fn int(request: *Request, comptime T: type, value: T) void {
        std.mem.writeInt(T, request.buffer[request.len..][0..@sizeOf(T)], value, .little);
        request.len += @sizeOf(T);
    }

    fn bytes(request: *Request, content: []const u8) void {
        @memcpy(request.buffer[request.len..][0..content.len], content);
        request.len += content.len;
    }

    fn zeros(request: *Request, count: usize) void {
        request.len += count;
    }

    fn finish(request: *Request) []const u8 {
        request.len = std.mem.alignForward(usize, request.len, 4);
        std.mem.writeInt(u16, request.buffer[2..4], @intCast(request.len / 4), .little);
        return request.buffer[0..request.len];
    }
};

const Display = struct {
    number: u32,
    screen: u32,

    /// Accepts only displays of this computer, such as `:0` or `unix:1.0`.
    fn parse(name: []const u8) !Display {
        const colon = std.mem.findScalarLast(u8, name, ':') orelse return error.InvalidDisplay;
        const host = name[0..colon];
        if (host.len > 0 and !std.mem.eql(u8, host, "unix")) return error.RemoteDisplayNotSupported;
        var parts = std.mem.splitScalar(u8, name[colon + 1 ..], '.');
        const number = std.fmt.parseInt(u32, parts.first(), 10) catch return error.InvalidDisplay;
        const screen = if (parts.next()) |part|
            std.fmt.parseInt(u32, part, 10) catch return error.InvalidDisplay
        else
            0;
        return .{ .number = number, .screen = screen };
    }
};

const cookie_name = "MIT-MAGIC-COOKIE-1";
const Cookie = [16]u8;

fn loadCookie(gpa: std.mem.Allocator, io: Io, environ: *const Environ.Map, display: u32) ?Cookie {
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = environ.get("XAUTHORITY") orelse
        std.fmt.bufPrint(&buffer, "{s}/.Xauthority", .{environ.get("HOME") orelse return null}) catch return null;
    const content = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch return null;
    defer gpa.free(content);
    var names: std.os.linux.utsname = undefined;
    _ = std.os.linux.uname(&names);
    return findCookie(content, std.mem.sliceTo(&names.nodename, 0), display);
}

/// Searches the content of an Xauthority file.
fn findCookie(content: []const u8, host: []const u8, display: u32) ?Cookie {
    const family_local = 256;
    const family_wild = 65535;
    var number_buffer: [16]u8 = undefined;
    const wanted = std.fmt.bufPrint(&number_buffer, "{d}", .{display}) catch unreachable;

    var reader: Io.Reader = .fixed(content);
    while (true) {
        const family = reader.takeInt(u16, .big) catch return null;
        var fields: [4][]const u8 = undefined;
        for (&fields) |*field| {
            const len = reader.takeInt(u16, .big) catch return null;
            field.* = reader.take(len) catch return null;
        }
        const address, const number, const name, const data = fields;
        const same_host = family == family_wild or
            (family == family_local and std.mem.eql(u8, address, host));
        const same_display = number.len == 0 or std.mem.eql(u8, number, wanted);
        if (same_host and same_display and std.mem.eql(u8, name, cookie_name) and data.len == 16) {
            return data[0..16].*;
        }
    }
}

/// Opens the connection and returns the description of the server.
fn exchangeSetup(gpa: std.mem.Allocator, socket: Socket, cookie: ?Cookie) ![]u8 {
    var buffer: [64]u8 = @splat(0);
    var writer: Io.Writer = .fixed(&buffer);
    writer.writeAll("l\x00") catch unreachable; // Little endian.
    writer.writeInt(u16, 11, .little) catch unreachable;
    writer.writeInt(u16, 0, .little) catch unreachable;
    writer.writeInt(u16, if (cookie != null) cookie_name.len else 0, .little) catch unreachable;
    writer.writeInt(u16, if (cookie != null) @sizeOf(Cookie) else 0, .little) catch unreachable;
    writer.writeInt(u16, 0, .little) catch unreachable;
    if (cookie) |data| {
        writer.writeAll(cookie_name ++ "\x00\x00") catch unreachable;
        writer.writeAll(&data) catch unreachable;
    }
    try socket.write(writer.buffered());

    var header: [8]u8 = undefined;
    try socket.readAll(&header);
    const length = @as(usize, std.mem.readInt(u16, header[6..8], .little)) * 4;
    const setup = try gpa.alloc(u8, length);
    errdefer gpa.free(setup);
    try socket.readAll(setup);
    if (header[0] != 1) return error.AccessDenied;
    return setup;
}

/// Finds the root window of a screen in the description of the server.
fn findRoot(setup: []const u8, screen: u32) !u32 {
    var reader: Io.Reader = .fixed(setup);
    return findRootInner(&reader, screen) catch |err| switch (err) {
        error.NoSuchScreen => error.NoSuchScreen,
        else => error.InvalidSetup,
    };
}

fn findRootInner(reader: *Io.Reader, screen: u32) !u32 {
    try reader.discardAll(16);
    const vendor_len = try reader.takeInt(u16, .little);
    try reader.discardAll(2);
    const screen_count = try reader.takeByte();
    const format_count = try reader.takeByte();
    try reader.discardAll(10);
    try reader.discardAll(std.mem.alignForward(usize, vendor_len, 4) + @as(usize, format_count) * 8);
    if (screen >= screen_count) return error.NoSuchScreen;
    for (0..screen) |_| {
        const fields = try reader.take(40);
        for (0..fields[39]) |_| {
            const depth = try reader.take(8);
            const visual_count = std.mem.readInt(u16, depth[2..4], .little);
            try reader.discardAll(@as(usize, visual_count) * 24);
        }
    }
    return reader.takeInt(u32, .little);
}

const testing = std.testing;

test "display names" {
    try testing.expectEqual(Display{ .number = 0, .screen = 0 }, try Display.parse(":0"));
    try testing.expectEqual(Display{ .number = 12, .screen = 1 }, try Display.parse("unix:12.1"));
    try testing.expectError(error.RemoteDisplayNotSupported, Display.parse("localhost:10.0"));
    for ([_][]const u8{ "", "0", ":", ":x", ":0.x" }) |name| {
        try testing.expectError(error.InvalidDisplay, Display.parse(name));
    }
}

test "cookie of the right host and display is found" {
    const entry = struct {
        fn entry(comptime family: u16, comptime host: []const u8, comptime number: []const u8, comptime data: []const u8) []const u8 {
            comptime var result: []const u8 = std.mem.asBytes(&std.mem.nativeToBig(u16, family));
            inline for (.{ host, number, cookie_name, data }) |field| {
                result = result ++ std.mem.asBytes(&std.mem.nativeToBig(u16, field.len)) ++ field;
            }
            return result;
        }
    }.entry;
    const content = comptime entry(256, "other", "0", "0000000000000000") ++
        entry(256, "me", "1", "1111111111111111") ++
        entry(256, "me", "0", "2222222222222222") ++
        entry(65535, "", "", "3333333333333333");
    try testing.expectEqualStrings("2222222222222222", &findCookie(content, "me", 0).?);
    try testing.expectEqualStrings("1111111111111111", &findCookie(content, "me", 1).?);
    try testing.expectEqualStrings("3333333333333333", &findCookie(content, "me", 2).?);
    try testing.expectEqual(null, findCookie(content[0..20], "me", 0));
    try testing.expectEqual(null, findCookie("", "me", 0));
}

test "requests are padded and carry their length" {
    var request: Request = .init(.query_extension, 0);
    request.int(u16, 5);
    request.int(u16, 0);
    request.bytes("XTEST");
    try testing.expectEqualSlices(u8, "\x62\x00\x04\x00\x05\x00\x00\x00XTEST\x00\x00\x00", request.finish());
}
