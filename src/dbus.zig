//! A small D-Bus client for the session bus.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const Socket = @import("socket.zig").Socket;
const Text = @import("text.zig").Text;
pub const wire = @import("dbus/wire.zig");
pub const Bytes = wire.Bytes;
pub const Entry = wire.Entry;
pub const ObjectPath = wire.ObjectPath;
pub const Variant = wire.Variant;

/// Time for another program to answer a method call.
pub const default_timeout_ms = 25_000;
/// Far more than any message to this program needs.
const max_message_size = 16 << 20;

pub const Kind = enum(u8) {
    invalid,
    method_call,
    method_return,
    failure,
    signal,
    _,
};

pub const Message = struct {
    arena: std.heap.ArenaAllocator,
    kind: Kind,
    no_reply_expected: bool,
    serial: u32,
    reply_serial: u32 = 0,
    path: []const u8 = "",
    interface: []const u8 = "",
    member: []const u8 = "",
    error_name: []const u8 = "",
    sender: []const u8 = "",
    signature: []const u8 = "",
    endian: std.builtin.Endian,
    body: []const u8,

    pub fn deinit(message: *Message) void {
        message.arena.deinit();
    }

    /// Reads the arguments into a tuple type. More arguments may follow.
    pub fn read(message: *Message, comptime Args: type) wire.Decoder.Error!Args {
        if (!std.mem.startsWith(u8, message.signature, comptime wire.signatureOfFields(Args))) {
            return error.InvalidMessage;
        }
        var decoder: wire.Decoder = .{
            .arena = message.arena.allocator(),
            .bytes = message.body,
            .endian = message.endian,
        };
        return decoder.readFields(Args);
    }

    pub fn isSignal(message: *const Message, interface: []const u8, member: []const u8) bool {
        return message.kind == .signal and
            std.mem.eql(u8, message.interface, interface) and
            std.mem.eql(u8, message.member, member);
    }
};

pub const Target = struct {
    destination: []const u8,
    path: []const u8,
    interface: []const u8,
};

const bus: Target = .{
    .destination = "org.freedesktop.DBus",
    .path = "/org/freedesktop/DBus",
    .interface = "org.freedesktop.DBus",
};

/// Not safe to use from several threads at once.
pub const Connection = struct {
    gpa: Allocator,
    io: Io,
    socket: Socket,
    /// Name given by the bus, such as `:1.42`.
    name: []const u8 = "",
    last_serial: u32 = 0,
    /// Messages that came while waiting for a reply.
    inbox: std.Deque(Message) = .empty,
    /// Describes the last `error.Remote`.
    failure: Text = .empty,
    failure_name: Text = .empty,

    pub const ReceiveError = error{ ConnectionLost, InvalidMessage, Timeout, OutOfMemory };
    pub const CallError = ReceiveError || error{Remote};

    pub fn open(gpa: Allocator, io: Io, environ: *const Environ.Map) !Connection {
        const socket = try connect(environ);
        errdefer socket.close();
        try authenticate(socket);

        var connection: Connection = .{ .gpa = gpa, .io = io, .socket = socket };
        errdefer connection.inbox.deinit(gpa);
        var reply = try connection.call(bus, "Hello", .{}, default_timeout_ms);
        defer reply.deinit();
        const name = (try reply.read(struct { []const u8 }))[0];
        connection.name = try gpa.dupe(u8, name);
        return connection;
    }

    pub fn close(connection: *Connection) void {
        while (connection.inbox.popFront()) |message| {
            var owned = message;
            owned.deinit();
        }
        connection.inbox.deinit(connection.gpa);
        connection.gpa.free(connection.name);
        connection.socket.close();
    }

    /// Calls a method and waits for its result, without a limit if
    /// `timeout_ms` is `null`. The caller frees the reply.
    pub fn call(
        connection: *Connection,
        target: Target,
        member: []const u8,
        args: anytype,
        timeout_ms: ?u64,
    ) CallError!Message {
        const serial = try connection.send(.{
            .kind = .method_call,
            .target = target,
            .member = member,
        }, args);
        const deadline = connection.deadlineAfter(timeout_ms);
        while (true) {
            var message = try connection.readMessage(deadline);
            const is_reply = message.kind == .method_return or message.kind == .failure;
            if (!is_reply or message.reply_serial != serial) {
                errdefer message.deinit();
                try connection.inbox.pushBack(connection.gpa, message);
                continue;
            }
            if (message.kind == .method_return) return message;
            defer message.deinit();
            connection.failure_name = .init(message.error_name);
            const details: struct { []const u8 } = message.read(struct { []const u8 }) catch .{message.error_name};
            connection.failure = .init(details[0]);
            return error.Remote;
        }
    }

    /// Like `call`, for methods without an interesting result.
    pub fn callVoid(connection: *Connection, target: Target, member: []const u8, args: anytype) CallError!void {
        var reply = try connection.call(target, member, args, default_timeout_ms);
        reply.deinit();
    }

    /// Asks the bus for signals that match a rule.
    pub fn addMatch(connection: *Connection, rule: []const u8) CallError!void {
        return connection.callVoid(bus, "AddMatch", .{rule});
    }

    /// Whether any program owns a name.
    pub fn hasOwner(connection: *Connection, name: []const u8) CallError!bool {
        var reply = try connection.call(bus, "NameHasOwner", .{name}, default_timeout_ms);
        defer reply.deinit();
        return (try reply.read(struct { bool }))[0];
    }

    pub fn requestName(connection: *Connection, name: []const u8) CallError!void {
        const do_not_queue: u32 = 4;
        return connection.callVoid(bus, "RequestName", .{ name, do_not_queue });
    }

    /// Returns the next message that is not a reply. The caller frees it.
    pub fn receive(connection: *Connection, timeout_ms: ?u64) ReceiveError!Message {
        if (connection.inbox.popFront()) |message| return message;
        return connection.readMessage(connection.deadlineAfter(timeout_ms));
    }

    pub fn respond(connection: *Connection, request: *const Message, args: anytype) ReceiveError!void {
        if (request.no_reply_expected) return;
        _ = try connection.send(.{
            .kind = .method_return,
            .target = .{ .destination = request.sender, .path = "", .interface = "" },
            .reply_serial = request.serial,
        }, args);
    }

    pub fn respondError(connection: *Connection, request: *const Message, name: []const u8, text: []const u8) ReceiveError!void {
        if (request.no_reply_expected) return;
        _ = try connection.send(.{
            .kind = .failure,
            .target = .{ .destination = request.sender, .path = "", .interface = "" },
            .error_name = name,
            .reply_serial = request.serial,
        }, .{text});
    }

    pub fn emit(connection: *Connection, path: []const u8, interface: []const u8, member: []const u8, args: anytype) ReceiveError!void {
        _ = try connection.send(.{
            .kind = .signal,
            .target = .{ .destination = "", .path = path, .interface = interface },
            .member = member,
        }, args);
    }

    const Header = struct {
        kind: Kind,
        target: Target,
        member: []const u8 = "",
        error_name: []const u8 = "",
        reply_serial: u32 = 0,
    };

    fn send(connection: *Connection, header: Header, args: anytype) error{ ConnectionLost, OutOfMemory }!u32 {
        const Args = Strings(@TypeOf(args));
        var body: wire.Encoder = .{ .gpa = connection.gpa };
        defer body.deinit();
        try body.writeFields(@as(Args, args));

        const Field = struct { u8, Variant };
        var fields: [8]Field = undefined;
        var count: usize = 0;
        for ([_]Field{
            .{ 1, .{ .path = .{ .text = header.target.path } } },
            .{ 2, .{ .string = header.target.interface } },
            .{ 3, .{ .string = header.member } },
            .{ 4, .{ .string = header.error_name } },
            .{ 5, .{ .uint32 = header.reply_serial } },
            .{ 6, .{ .string = header.target.destination } },
            .{ 8, .{ .signature = .{ .text = comptime wire.signatureOfFields(Args) } } },
        }) |field| {
            const used = switch (field[1]) {
                .path => |path| path.text.len > 0,
                .string => |string| string.len > 0,
                .signature => |signature| signature.text.len > 0,
                .uint32 => |number| number != 0,
                else => unreachable,
            };
            if (!used) continue;
            fields[count] = field;
            count += 1;
        }

        connection.last_serial += 1;
        const protocol_version = 1;
        var message: wire.Encoder = .{ .gpa = connection.gpa };
        defer message.deinit();
        try message.writeFields(.{
            @as(u8, 'l'), // Little endian.
            @as(u8, @backingInt(header.kind)),
            @as(u8, 0),
            @as(u8, protocol_version),
            @as(u32, @intCast(body.bytes.items.len)),
            connection.last_serial,
            @as([]const Field, fields[0..count]),
        });
        try message.pad(8);
        try message.bytes.appendSlice(connection.gpa, body.bytes.items);
        connection.socket.write(message.bytes.items) catch return error.ConnectionLost;
        return connection.last_serial;
    }

    fn deadlineAfter(connection: *const Connection, timeout_ms: ?u64) ?i64 {
        const timeout = timeout_ms orelse return null;
        return connection.now() + @as(i64, @intCast(timeout));
    }

    fn now(connection: *const Connection) i64 {
        return Io.Timestamp.now(connection.io, .awake).toMilliseconds();
    }

    fn readMessage(connection: *Connection, deadline: ?i64) ReceiveError!Message {
        const socket = connection.socket;
        const wait: ?u64 = if (deadline) |time| @intCast(@max(time - connection.now(), 0)) else null;
        socket.waitReadable(wait) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            else => return error.ConnectionLost,
        };

        var start: [16]u8 = undefined;
        socket.readAll(&start) catch return error.ConnectionLost;
        const endian: std.builtin.Endian = switch (start[0]) {
            'l' => .little,
            'B' => .big,
            else => return error.InvalidMessage,
        };
        const body_len = std.mem.readInt(u32, start[4..8], endian);
        const fields_len = std.mem.readInt(u32, start[12..16], endian);
        if (body_len > max_message_size or fields_len > max_message_size) return error.InvalidMessage;
        const body_start = std.mem.alignForward(usize, start.len + fields_len, 8);

        var arena: std.heap.ArenaAllocator = .init(connection.gpa);
        errdefer arena.deinit();
        const bytes = try arena.allocator().alloc(u8, body_start + body_len);
        @memcpy(bytes[0..start.len], &start);
        socket.readAll(bytes[start.len..]) catch return error.ConnectionLost;

        var decoder: wire.Decoder = .{
            .arena = arena.allocator(),
            .bytes = bytes[0 .. start.len + fields_len],
            .position = 12,
            .endian = endian,
        };
        const fields = try decoder.read([]const struct { u8, Variant });
        const no_reply_expected = start[2] & 1 != 0;
        var message: Message = .{
            .arena = undefined,
            .kind = @fromBackingInt(start[1]),
            .no_reply_expected = no_reply_expected,
            .serial = std.mem.readInt(u32, start[8..12], endian),
            .endian = endian,
            .body = bytes[body_start..],
        };
        for (fields) |field| switch (field[1]) {
            .path => |path| if (field[0] == 1) {
                message.path = path.text;
            },
            .string => |string| switch (field[0]) {
                2 => message.interface = string,
                3 => message.member = string,
                4 => message.error_name = string,
                7 => message.sender = string,
                else => {},
            },
            .uint32 => |number| if (field[0] == 5) {
                message.reply_serial = number;
            },
            .signature => |signature| if (field[0] == 8) {
                message.signature = signature.text;
            },
            else => {},
        };
        message.arena = arena;
        return message;
    }
};

/// The type of a tuple after turning string literals into slices.
fn Strings(comptime Args: type) type {
    const fields = @typeInfo(Args).@"struct".field_types;
    var types: [fields.len]type = undefined;
    for (fields, &types) |Field, *Type| {
        Type.* = switch (@typeInfo(Field)) {
            .pointer => |pointer| if (pointer.size == .one) []const u8 else Field,
            else => Field,
        };
    }
    return @Tuple(&types);
}

fn connect(environ: *const Environ.Map) !Socket {
    if (environ.get("DBUS_SESSION_BUS_ADDRESS")) |addresses| {
        var list = std.mem.splitScalar(u8, addresses, ';');
        while (list.next()) |address| {
            var buffer: [108]u8 = undefined;
            const path = socketPath(address, &buffer) orelse continue;
            return Socket.connect(path) catch continue;
        }
        return error.NoSessionBus;
    }
    var buffer: [256]u8 = undefined;
    const runtime = environ.get("XDG_RUNTIME_DIR") orelse return error.NoSessionBus;
    const path = std.fmt.bufPrint(&buffer, "{s}/bus", .{runtime}) catch return error.NoSessionBus;
    return Socket.connect(path) catch error.NoSessionBus;
}

/// Reads the path from an address such as `unix:path=/run/user/1000/bus`.
fn socketPath(address: []const u8, buffer: []u8) ?[]const u8 {
    const prefix = "unix:";
    if (!std.mem.startsWith(u8, address, prefix)) return null;
    var options = std.mem.splitScalar(u8, address[prefix.len..], ',');
    while (options.next()) |option| {
        const key, const value = std.mem.cutScalar(u8, option, '=') orelse continue;
        var writer: Io.Writer = .fixed(buffer);
        if (std.mem.eql(u8, key, "abstract")) {
            writer.writeByte(0) catch return null;
        } else if (!std.mem.eql(u8, key, "path")) continue;
        var rest = value;
        while (rest.len > 0) {
            if (rest[0] == '%' and rest.len >= 3) {
                writer.writeByte(std.fmt.parseInt(u8, rest[1..3], 16) catch return null) catch return null;
                rest = rest[3..];
            } else {
                writer.writeByte(rest[0]) catch return null;
                rest = rest[1..];
            }
        }
        return writer.buffered();
    }
    return null;
}

/// Proves the identity of the user, which the bus reads from the socket.
fn authenticate(socket: Socket) !void {
    var uid_buffer: [16]u8 = undefined;
    const uid = std.fmt.bufPrint(&uid_buffer, "{d}", .{linux.getuid()}) catch unreachable;
    var buffer: [64]u8 = undefined;
    const request = std.fmt.bufPrint(&buffer, "\x00AUTH EXTERNAL {x}\r\n", .{uid}) catch unreachable;
    try socket.write(request);

    var line: [256]u8 = undefined;
    var len: usize = 0;
    while (len == 0 or line[len - 1] != '\n') : (len += 1) {
        if (len == line.len) return error.AuthenticationFailed;
        try socket.readAll(line[len..][0..1]);
    }
    if (!std.mem.startsWith(u8, line[0..len], "OK ")) return error.AuthenticationFailed;
    try socket.write("BEGIN\r\n");
}

const testing = std.testing;

test "socket paths of bus addresses" {
    var buffer: [108]u8 = undefined;
    try testing.expectEqualStrings("/run/bus", socketPath("unix:path=/run/bus,guid=12", &buffer).?);
    try testing.expectEqualStrings("\x00/tmp/a b", socketPath("unix:abstract=/tmp/a%20b", &buffer).?);
    try testing.expect(socketPath("tcp:host=localhost", &buffer) == null);
    try testing.expect(socketPath("unix:guid=1", &buffer) == null);
}

/// Opens a connection, or skips the test on a computer without a bus.
pub fn openForTest() !Connection {
    var environ = try testing.environ.createMap(testing.allocator);
    defer environ.deinit();
    return Connection.open(testing.allocator, testing.io, &environ) catch |err| switch (err) {
        error.NoSessionBus => return error.SkipZigTest,
        else => return err,
    };
}

test "calls, replies, errors and signals over a real bus" {
    var server = try openForTest();
    defer server.close();
    var client = try openForTest();
    defer client.close();
    try testing.expect(try client.hasOwner(server.name));
    try testing.expect(!try client.hasOwner("io.example.nobody"));

    const Server = struct {
        fn run(connection: *Connection) !void {
            for (0..2) |_| {
                var request = try connection.receive(default_timeout_ms);
                while (request.kind != .method_call) {
                    request.deinit();
                    request = try connection.receive(default_timeout_ms);
                }
                defer request.deinit();
                if (std.mem.eql(u8, request.member, "Double")) {
                    const number = (try request.read(struct { i32 }))[0];
                    try connection.respond(&request, .{number * 2});
                } else {
                    try connection.respondError(&request, "io.example.Error", "it broke");
                }
            }
            try connection.emit("/a", "io.example.Test", "Done", .{"bye"});
        }
    };
    try client.addMatch("type='signal',interface='io.example.Test'");
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    defer thread.join();

    const target: Target = .{ .destination = server.name, .path = "/a", .interface = "io.example.Test" };
    var reply = try client.call(target, "Double", .{@as(i32, 21)}, default_timeout_ms);
    defer reply.deinit();
    try testing.expectEqual(42, (try reply.read(struct { i32 }))[0]);
    try testing.expectError(error.InvalidMessage, reply.read(struct { []const u8 }));

    try testing.expectError(error.Remote, client.call(target, "Break", .{}, default_timeout_ms));
    try testing.expectEqualStrings("it broke", client.failure.slice());
    try testing.expectEqualStrings("io.example.Error", client.failure_name.slice());

    while (true) {
        var signal = try client.receive(default_timeout_ms);
        defer signal.deinit();
        if (!signal.isSignal("io.example.Test", "Done")) continue;
        try testing.expectEqualStrings("bye", (try signal.read(struct { []const u8 }))[0]);
        break;
    }
    try testing.expectError(error.Timeout, client.receive(1));
}
