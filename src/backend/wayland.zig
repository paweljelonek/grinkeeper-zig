//! Wayland. Idle time comes from the compositor. Input goes through the
//! wlroots virtual devices if present, or else through the desktop portal.
//!
//! Speaks the Wayland protocol directly, so it needs no Wayland libraries.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const Environ = std.process.Environ;

const dbus = @import("../dbus.zig");
const BackendError = @import("../engine.zig").BackendError;
const Portal = @import("portal.zig").Portal;
const key_left_shift = @import("portal.zig").key_left_shift;
const Socket = @import("../socket.zig").Socket;
const Text = @import("../text.zig").Text;

/// Inactivity after which the compositor reports the user as idle.
const idle_threshold_ms = 1000;
/// Scroll distance that compositors use for one wheel notch.
const notch = 15;
/// Keymap with only a Shift key. XKB keycodes are input codes plus 8.
const keymap =
    \\xkb_keymap {
    \\xkb_keycodes "grinkeeper" { minimum = 8; maximum = 255; <LFSH> = 50; };
    \\xkb_types "grinkeeper" { include "complete" };
    \\xkb_compatibility "grinkeeper" { include "complete" };
    \\xkb_symbols "grinkeeper" { key <LFSH> { [ Shift_L ] }; modifier_map Shift { <LFSH> }; };
    \\};
    \\
;

pub const WaylandBackend = struct {
    gpa: std.mem.Allocator,
    idle: IdleSource,
    input: InputSink,
    problem: Text = .empty,

    const IdleSource = union(enum) {
        compositor: *IdleWatcher,
        mutter: dbus.Connection,
    };

    const InputSink = union(enum) {
        virtual: VirtualInput,
        portal: Portal,
    };

    /// May block while the desktop asks the user for permission. On an error,
    /// `problem` describes it.
    pub fn connect(
        gpa: std.mem.Allocator,
        io: Io,
        environ: *const Environ.Map,
        portal_token: []const u8,
        problem: *Text,
    ) BackendError!WaylandBackend {
        const watcher = IdleWatcher.spawn(gpa, io, environ) catch |err| return failed(problem, err);
        var idle: IdleSource = if (watcher) |found|
            .{ .compositor = found }
        else
            .{ .mutter = try connectToMutter(gpa, io, environ, problem) };
        errdefer deinitIdle(gpa, &idle);

        const virtual = VirtualInput.connect(gpa, io, environ) catch |err| return failed(problem, err);
        return .{
            .gpa = gpa,
            .idle = idle,
            .input = if (virtual) |input|
                .{ .virtual = input }
            else
                .{ .portal = try .connect(gpa, io, environ, portal_token, problem) },
        };
    }

    pub fn deinit(backend: *WaylandBackend) void {
        deinitIdle(backend.gpa, &backend.idle);
        switch (backend.input) {
            inline else => |*input| input.deinit(),
        }
    }

    fn deinitIdle(gpa: std.mem.Allocator, idle: *IdleSource) void {
        switch (idle.*) {
            .compositor => |watcher| watcher.stop(gpa),
            .mutter => |*connection| connection.close(),
        }
    }

    fn failed(problem: *Text, err: anyerror) BackendError {
        problem.* = .print("Wayland error: {t}", .{err});
        return error.Temporary;
    }

    pub fn prepare(_: *WaylandBackend) BackendError!void {}

    pub fn idleTime(backend: *WaylandBackend) BackendError!u64 {
        return switch (backend.idle) {
            .compositor => |watcher| watcher.idleTime(),
            .mutter => |*connection| mutterIdleTime(connection),
        } catch |err| failed(&backend.problem, err);
    }

    pub fn moveMouse(backend: *WaylandBackend, dx: i32, dy: i32) BackendError!void {
        // The position is unknown here; the compositor stops at the edges.
        switch (backend.input) {
            .virtual => |*input| input.moveMouse(dx, dy) catch |err| return failed(&backend.problem, err),
            .portal => |*portal| {
                errdefer backend.problem = portal.problem;
                try portal.moveMouse(dx, dy);
            },
        }
    }

    pub fn scroll(backend: *WaylandBackend) BackendError!void {
        switch (backend.input) {
            .virtual => |*input| input.scroll() catch |err| return failed(&backend.problem, err),
            .portal => |*portal| {
                errdefer backend.problem = portal.problem;
                try portal.scroll();
            },
        }
    }

    pub fn tapShift(backend: *WaylandBackend) BackendError!void {
        switch (backend.input) {
            .virtual => |*input| input.tapShift() catch |err| {
                if (err != error.NoVirtualKeyboard) return failed(&backend.problem, err);
                backend.problem = .init("This Wayland desktop does not allow simulated keys, use the mouse mode");
                return error.Permanent;
            },
            .portal => |*portal| {
                errdefer backend.problem = portal.problem;
                try portal.tapShift();
            },
        }
    }
};

fn connectToMutter(
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const Environ.Map,
    problem: *Text,
) BackendError!dbus.Connection {
    var connection = dbus.Connection.open(gpa, io, environ) catch |err|
        return WaylandBackend.failed(problem, err);
    errdefer connection.close();
    _ = mutterIdleTime(&connection) catch {
        problem.* = .init("This Wayland desktop does not report idle time");
        return error.Permanent;
    };
    return connection;
}

fn mutterIdleTime(connection: *dbus.Connection) !u64 {
    var reply = try connection.call(.{
        .destination = "org.gnome.Mutter.IdleMonitor",
        .path = "/org/gnome/Mutter/IdleMonitor/Core",
        .interface = "org.gnome.Mutter.IdleMonitor",
    }, "GetIdletime", .{}, dbus.default_timeout_ms);
    defer reply.deinit();
    return (try reply.read(struct { u64 }))[0];
}

/// Follows idle events on its own thread, so each one is timed on arrival.
const IdleWatcher = struct {
    io: Io,
    client: Client,
    thread: std.Thread,
    mutex: Io.Mutex = .init,
    activity: Activity = .active,

    const Activity = union(enum) {
        active,
        /// Monotonic time of the event in milliseconds.
        idle_since: i64,
        disconnected,
    };

    /// Returns `null` if the compositor does not support idle events.
    fn spawn(gpa: std.mem.Allocator, io: Io, environ: *const Environ.Map) !?*IdleWatcher {
        var client: Client = try .connect(gpa, environ);
        var owned = true;
        defer if (owned) client.deinit();

        const notifier = try client.bind("ext_idle_notifier_v1", 2) orelse return null;
        const seat = try client.bind("wl_seat", 1) orelse return error.NoSeat;
        const notification = client.newId();
        // Version 2 can ignore idle inhibitors, such as a playing video.
        const get_idle_notification: u16 = if (notifier.version >= 2) 2 else 1;
        try client.request(notifier.id, get_idle_notification, .{ notification, @as(u32, idle_threshold_ms), seat.id });
        try client.roundtrip();

        const watcher = try gpa.create(IdleWatcher);
        errdefer gpa.destroy(watcher);
        watcher.* = .{ .io = io, .client = client, .thread = undefined };
        watcher.thread = try std.Thread.spawn(.{}, follow, .{ watcher, notification });
        watcher.thread.setName(io, "wayland-idle") catch {};
        owned = false;
        return watcher;
    }

    fn stop(watcher: *IdleWatcher, gpa: std.mem.Allocator) void {
        watcher.client.socket.shutdown();
        watcher.thread.join();
        watcher.client.deinit();
        gpa.destroy(watcher);
    }

    fn follow(watcher: *IdleWatcher, notification: u32) void {
        const idled = 0;
        const resumed = 1;
        while (watcher.client.readEvent()) |event| {
            if (event.object != notification) continue;
            switch (event.opcode) {
                idled => watcher.set(.{ .idle_since = watcher.now() }),
                resumed => watcher.set(.active),
                else => {},
            }
        } else |_| watcher.set(.disconnected);
    }

    fn set(watcher: *IdleWatcher, activity: Activity) void {
        watcher.mutex.lockUncancelable(watcher.io);
        defer watcher.mutex.unlock(watcher.io);
        watcher.activity = activity;
    }

    fn now(watcher: *const IdleWatcher) i64 {
        return Io.Timestamp.now(watcher.io, .awake).toMilliseconds();
    }

    fn idleTime(watcher: *IdleWatcher) error{ConnectionLost}!u64 {
        watcher.mutex.lockUncancelable(watcher.io);
        defer watcher.mutex.unlock(watcher.io);
        return switch (watcher.activity) {
            .active => 0,
            .idle_since => |start| @intCast(watcher.now() - start + idle_threshold_ms),
            .disconnected => error.ConnectionLost,
        };
    }
};

/// Virtual mouse and keyboard of wlroots based compositors.
const VirtualInput = struct {
    client: Client,
    io: Io,
    pointer: u32,
    seat: u32,
    keyboard_manager: ?u32,

    /// Returns `null` if the compositor has no virtual pointer.
    fn connect(gpa: std.mem.Allocator, io: Io, environ: *const Environ.Map) !?VirtualInput {
        var client: Client = try .connect(gpa, environ);
        var owned = true;
        defer if (owned) client.deinit();

        const manager = try client.bind("zwlr_virtual_pointer_manager_v1", 1) orelse return null;
        const seat = try client.bind("wl_seat", 1) orelse return error.NoSeat;
        const keyboard_manager = try client.bind("zwp_virtual_keyboard_manager_v1", 1);
        const pointer = client.newId();
        const create_virtual_pointer = 0;
        try client.request(manager.id, create_virtual_pointer, .{ seat.id, pointer });
        try client.roundtrip();
        owned = false;
        return .{
            .client = client,
            .io = io,
            .pointer = pointer,
            .seat = seat.id,
            .keyboard_manager = if (keyboard_manager) |global| global.id else null,
        };
    }

    fn deinit(input: *VirtualInput) void {
        input.client.deinit();
    }

    /// Event time in milliseconds. Wraps around, as the protocol allows.
    fn time(input: *const VirtualInput) u32 {
        return @truncate(@as(u64, @intCast(Io.Timestamp.now(input.io, .awake).toMilliseconds())));
    }

    const PointerRequest = struct {
        const motion = 0;
        const frame = 4;
        const axis_source = 5;
        const axis_discrete = 7;
    };

    fn moveMouse(input: *VirtualInput, dx: i32, dy: i32) !void {
        const client = &input.client;
        try client.request(input.pointer, PointerRequest.motion, .{ input.time(), fixed(dx), fixed(dy) });
        try client.request(input.pointer, PointerRequest.frame, .{});
        try client.roundtrip();
    }

    fn scroll(input: *VirtualInput) !void {
        const client = &input.client;
        const wheel: u32 = 0;
        const vertical: u32 = 0;
        const steps = 2;
        try client.request(input.pointer, PointerRequest.axis_source, .{wheel});
        try client.request(input.pointer, PointerRequest.axis_discrete, .{
            input.time(), vertical, fixed(steps * notch), @as(i32, steps),
        });
        try client.request(input.pointer, PointerRequest.frame, .{});
        try client.roundtrip();
    }

    fn tapShift(input: *VirtualInput) !void {
        const manager = input.keyboard_manager orelse return error.NoVirtualKeyboard;
        const client = &input.client;
        const file = try keymapFile();
        defer _ = linux.close(file);

        // Exists only for the key press, so it does not affect the layout.
        const keyboard = client.newId();
        const create_virtual_keyboard = 0;
        try client.request(manager, create_virtual_keyboard, .{ input.seat, keyboard });
        const xkb_v1: u32 = 1;
        const set_keymap = 0;
        const key = 1;
        const destroy = 3;
        try client.requestWithFile(keyboard, set_keymap, .{ xkb_v1, @as(u32, keymap.len + 1) }, file);
        for ([_]u32{ 1, 0 }) |state| {
            try client.request(keyboard, key, .{ input.time(), @as(u32, key_left_shift), state });
        }
        try client.request(keyboard, destroy, .{});
        try client.roundtrip();
    }

    fn keymapFile() !linux.fd_t {
        const result = linux.memfd_create("grinkeeper-keymap", linux.MFD.CLOEXEC);
        if (linux.errno(result) != .SUCCESS) return error.NoKeymapFile;
        const file: linux.fd_t = @intCast(result);
        errdefer _ = linux.close(file);
        // The protocol expects a terminating zero.
        const content = keymap ++ "\x00";
        if (linux.write(file, content, content.len) != content.len) return error.NoKeymapFile;
        return file;
    }
};

/// Converts a number to the 24.8 format of the protocol.
fn fixed(value: i32) i32 {
    return value * 256;
}

const Event = struct {
    object: u32,
    opcode: u16,
    /// Valid until the next event is read.
    body: []const u8,
};

/// A connection to the compositor.
const Client = struct {
    gpa: std.mem.Allocator,
    socket: Socket,
    last_id: u32 = display,
    registry: u32 = 0,
    globals: std.ArrayList(Global) = .empty,
    body: std.ArrayList(u8) = .empty,

    const display = 1;

    const Global = struct {
        name: u32,
        version: u32,
        interface: Text,
    };

    const Bound = struct { id: u32, version: u32 };

    fn connect(gpa: std.mem.Allocator, environ: *const Environ.Map) !Client {
        const name = environ.get("WAYLAND_DISPLAY") orelse "wayland-0";
        var buffer: [256]u8 = undefined;
        const path = if (std.fs.path.isAbsolute(name))
            name
        else
            try std.fmt.bufPrint(&buffer, "{s}/{s}", .{
                environ.get("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDirectory, name,
            });
        var client: Client = .{ .gpa = gpa, .socket = try .connect(path) };
        errdefer client.deinit();
        client.registry = client.newId();
        const get_registry = 1;
        try client.request(display, get_registry, .{client.registry});
        try client.roundtrip();
        return client;
    }

    fn deinit(client: *Client) void {
        client.globals.deinit(client.gpa);
        client.body.deinit(client.gpa);
        client.socket.close();
    }

    /// IDs are not reused. The program needs only a few per action.
    fn newId(client: *Client) u32 {
        client.last_id += 1;
        return client.last_id;
    }

    /// Returns `null` if the compositor does not have the interface.
    fn bind(client: *Client, interface: []const u8, max_version: u32) !?Bound {
        for (client.globals.items) |global| {
            if (!std.mem.eql(u8, global.interface.slice(), interface)) continue;
            const bound: Bound = .{ .id = client.newId(), .version = @min(global.version, max_version) };
            const bind_opcode = 0;
            try client.request(client.registry, bind_opcode, .{ global.name, interface, bound.version, bound.id });
            return bound;
        }
        return null;
    }

    fn request(client: *Client, object: u32, opcode: u16, args: anytype) !void {
        return client.requestWithFile(object, opcode, args, null);
    }

    fn requestWithFile(client: *Client, object: u32, opcode: u16, args: anytype, file: ?linux.fd_t) !void {
        var buffer: [256]u8 = undefined;
        try client.socket.writeWithFile(try encode(&buffer, object, opcode, args), file);
    }

    /// Waits until the compositor has handled all requests.
    fn roundtrip(client: *Client) !void {
        const callback = client.newId();
        const sync = 0;
        try client.request(display, sync, .{callback});
        while (true) {
            const event = try client.readEvent();
            if (event.object == callback) return;
            if (event.object == client.registry) try client.addGlobal(event);
        }
    }

    fn addGlobal(client: *Client, event: Event) !void {
        const global = 0;
        if (event.opcode != global) return;
        var reader: Io.Reader = .fixed(event.body);
        const name = try reader.takeInt(u32, .native);
        const interface = try takeString(&reader);
        const version = try reader.takeInt(u32, .native);
        try client.globals.append(client.gpa, .{
            .name = name,
            .version = version,
            .interface = .init(interface),
        });
    }

    fn readEvent(client: *Client) !Event {
        var header: [8]u8 = undefined;
        try client.socket.readAll(&header);
        const object = std.mem.readInt(u32, header[0..4], .native);
        const size_and_opcode = std.mem.readInt(u32, header[4..8], .native);
        const size = size_and_opcode >> 16;
        if (size < header.len) return error.InvalidMessage;
        try client.body.resize(client.gpa, size - header.len);
        try client.socket.readAll(client.body.items);

        const event: Event = .{
            .object = object,
            .opcode = @truncate(size_and_opcode),
            .body = client.body.items,
        };
        const failure = 0;
        if (object == display and event.opcode == failure) {
            var reader: Io.Reader = .fixed(event.body);
            reader.discardAll(8) catch return error.ProtocolError;
            std.log.err("Wayland: {s}", .{takeString(&reader) catch ""});
            return error.ProtocolError;
        }
        return event;
    }
};

fn takeString(reader: *Io.Reader) ![]const u8 {
    const len = try reader.takeInt(u32, .native);
    if (len == 0) return "";
    const padded = try reader.take(std.mem.alignForward(usize, len, 4));
    return padded[0 .. len - 1];
}

fn encode(buffer: []u8, object: u32, opcode: u16, args: anytype) ![]const u8 {
    var writer: Io.Writer = .fixed(buffer);
    try writer.writeInt(u32, object, .native);
    try writer.writeInt(u32, 0, .native);
    inline for (args) |arg| switch (@TypeOf(arg)) {
        u32, i32 => try writer.writeInt(@TypeOf(arg), arg, .native),
        []const u8 => {
            // The length counts the final zero.
            try writer.writeInt(u32, @intCast(arg.len + 1), .native);
            try writer.writeAll(arg);
            const padded = std.mem.alignForward(usize, arg.len + 1, 4);
            try writer.splatByteAll(0, padded - arg.len);
        },
        else => |T| @compileError("cannot send " ++ @typeName(T)),
    };
    const message = writer.buffered();
    const size: u32 = @intCast(message.len);
    std.mem.writeInt(u32, buffer[4..8], size << 16 | opcode, .native);
    return message;
}

const testing = std.testing;

test "requests have a size and padded strings" {
    if (@import("builtin").cpu.arch.endian() != .little) return error.SkipZigTest;
    var buffer: [64]u8 = undefined;
    const interface: []const u8 = "seat";
    const message = try encode(&buffer, 2, 5, .{ @as(u32, 9), interface, fixed(-1) });
    try testing.expectEqualSlices(u8, "\x02\x00\x00\x00" ++ "\x05\x00\x1c\x00" ++ "\x09\x00\x00\x00" ++
        "\x05\x00\x00\x00seat\x00\x00\x00\x00" ++ "\x00\xff\xff\xff", message);

    var reader: Io.Reader = .fixed(message[12..]);
    try testing.expectEqualStrings(interface, try takeString(&reader));
}
