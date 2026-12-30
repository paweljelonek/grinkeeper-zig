//! Input through the RemoteDesktop portal, used on GNOME and KDE.

const std = @import("std");
const Io = std.Io;
const Environ = std.process.Environ;

const about = @import("../about.zig");
const dbus = @import("../dbus.zig");
const Entry = dbus.Entry;
const ObjectPath = dbus.ObjectPath;
const Variant = dbus.Variant;
const BackendError = @import("../engine.zig").BackendError;
const Text = @import("../text.zig").Text;
const writeAtomic = @import("../paths.zig").writeAtomic;

/// Linux input event code of the left Shift key.
pub const key_left_shift = 42;

const portal_name = "org.freedesktop.portal.Desktop";
const portal_path = "/org/freedesktop/portal/desktop";
const remote_desktop: dbus.Target = .{
    .destination = portal_name,
    .path = portal_path,
    .interface = "org.freedesktop.portal.RemoteDesktop",
};
const registry: dbus.Target = .{
    .destination = portal_name,
    .path = portal_path,
    .interface = "org.freedesktop.host.portal.Registry",
};

const OpenError = dbus.Connection.CallError || error{ Cancelled, Rejected };

pub const Portal = struct {
    gpa: std.mem.Allocator,
    connection: dbus.Connection,
    /// Object path of the session.
    session: []const u8 = "",
    problem: Text = .empty,

    /// Asks the user for permission unless a saved token is still valid. On an
    /// error, `problem` describes it.
    pub fn connect(
        gpa: std.mem.Allocator,
        io: Io,
        environ: *const Environ.Map,
        token_path: []const u8,
        problem: *Text,
    ) BackendError!Portal {
        var portal: Portal = .{
            .gpa = gpa,
            .connection = dbus.Connection.open(gpa, io, environ) catch |err| {
                problem.* = .print("Desktop portal error: {t}", .{err});
                return error.Permanent;
            },
        };
        errdefer portal.deinit();
        portal.open(io, token_path) catch |err| {
            problem.* = switch (err) {
                error.Cancelled => .init("Permission to control the mouse and keyboard was denied"),
                error.Remote => if (portal.isMissing())
                    .init("This Wayland desktop does not allow simulated input")
                else
                    .print("Desktop portal error: {s}", .{portal.connection.failure.slice()}),
                else => .print("Desktop portal error: {t}", .{err}),
            };
            return error.Permanent;
        };
        return portal;
    }

    pub fn deinit(portal: *Portal) void {
        portal.gpa.free(portal.session);
        portal.connection.close();
    }

    /// Whether the last call failed because there is no such portal.
    fn isMissing(portal: *const Portal) bool {
        const name = portal.connection.failure_name.slice();
        for ([_][]const u8{ "ServiceUnknown", "NameHasNoOwner", "UnknownMethod", "UnknownInterface", "UnknownObject" }) |suffix| {
            if (std.mem.endsWith(u8, name, suffix)) return true;
        }
        return false;
    }

    fn open(portal: *Portal, io: Io, token_path: []const u8) OpenError!void {
        const connection = &portal.connection;
        // Lets the desktop show the app name. Older portals do not have it, and
        // it also fails when the program has no desktop file.
        connection.callVoid(registry, "Register", .{ about.app_id, no_options }) catch |err| switch (err) {
            error.Remote => {},
            else => return err,
        };
        try connection.addMatch("type='signal',interface='org.freedesktop.portal.Request',member='Response'");

        var created = try portal.request("CreateSession", .{@as([]const Entry, &.{
            .{ .key = "handle_token", .value = .{ .string = "grinkeeper_create" } },
            .{ .key = "session_handle_token", .value = .{ .string = "grinkeeper" } },
        })});
        defer created.deinit();
        portal.session = switch (try created.find("session_handle") orelse return error.InvalidMessage) {
            .string => |path| try portal.gpa.dupe(u8, path),
            .path => |path| try portal.gpa.dupe(u8, path.text),
            else => return error.InvalidMessage,
        };

        const keyboard = 1;
        const pointer = 2;
        const until_revoked = 2;
        const token = Io.Dir.cwd().readFileAlloc(io, token_path, portal.gpa, .limited(4096)) catch null;
        defer if (token) |text| portal.gpa.free(text);
        const options = [_]Entry{
            .{ .key = "handle_token", .value = .{ .string = "grinkeeper_select" } },
            .{ .key = "types", .value = .{ .uint32 = keyboard | pointer } },
            .{ .key = "persist_mode", .value = .{ .uint32 = until_revoked } },
            .{ .key = "restore_token", .value = .{ .string = token orelse "" } },
        };
        const valid_token = if (token) |text| text.len > 0 and isPlainText(text) else false;
        const count = if (valid_token) options.len else options.len - 1;
        var selected = try portal.request("SelectDevices", .{
            portal.sessionPath(),
            @as([]const Entry, options[0..count]),
        });
        selected.deinit();

        var started = try portal.request("Start", .{
            portal.sessionPath(),
            "",
            @as([]const Entry, &.{.{ .key = "handle_token", .value = .{ .string = "grinkeeper_start" } }}),
        });
        defer started.deinit();
        // Each token works once, so the new one replaces it.
        if (try started.find("restore_token")) |new_token| switch (new_token) {
            .string => |text| writeAtomic(io, token_path, text) catch |err| {
                std.log.err("cannot save the portal token: {t}", .{err});
            },
            else => {},
        };
    }

    /// The bus ends the connection after a string with other bytes.
    fn isPlainText(text: []const u8) bool {
        for (text) |byte| if (!std.ascii.isPrint(byte)) return false;
        return true;
    }

    fn sessionPath(portal: *const Portal) ObjectPath {
        return .{ .text = portal.session };
    }

    const Response = struct {
        message: dbus.Message,

        fn deinit(response: *Response) void {
            response.message.deinit();
        }

        fn find(response: *Response, key: []const u8) !?Variant {
            const results = try response.message.read(struct { u32, []const Entry });
            return Variant.find(results[1], key);
        }
    };

    /// Calls a method that answers with a signal, possibly after the user has
    /// answered a dialog.
    fn request(portal: *Portal, method: []const u8, args: anytype) OpenError!Response {
        const connection = &portal.connection;
        var reply = try connection.call(remote_desktop, method, args, dbus.default_timeout_ms);
        defer reply.deinit();
        const handle = (try reply.read(struct { ObjectPath }))[0].text;
        while (true) {
            var message = try connection.receive(null);
            errdefer message.deinit();
            if (!message.isSignal("org.freedesktop.portal.Request", "Response") or
                !std.mem.eql(u8, message.path, handle))
            {
                message.deinit();
                continue;
            }
            const code = (try message.read(struct { u32 }))[0];
            return switch (code) {
                0 => .{ .message = message },
                1 => error.Cancelled,
                else => error.Rejected,
            };
        }
    }

    const no_options: []const Entry = &.{};

    pub fn moveMouse(portal: *Portal, dx: i32, dy: i32) BackendError!void {
        try portal.notify("NotifyPointerMotion", .{
            portal.sessionPath(), no_options, @as(f64, @floatFromInt(dx)), @as(f64, @floatFromInt(dy)),
        });
    }

    pub fn scroll(portal: *Portal) BackendError!void {
        const vertical: u32 = 0;
        const steps: i32 = 2;
        try portal.notify("NotifyPointerAxisDiscrete", .{ portal.sessionPath(), no_options, vertical, steps });
    }

    pub fn tapShift(portal: *Portal) BackendError!void {
        for ([_]u32{ 1, 0 }) |state| {
            try portal.notify("NotifyKeyboardKeycode", .{
                portal.sessionPath(), no_options, @as(i32, key_left_shift), state,
            });
        }
    }

    /// The user can end the session from the desktop, which must pause the app
    /// instead of asking for permission again.
    fn notify(portal: *Portal, method: []const u8, args: anytype) BackendError!void {
        const connection = &portal.connection;
        // Nothing here needs the signals that came in the meantime.
        while (connection.inbox.popFront()) |message| {
            var unused = message;
            unused.deinit();
        }
        connection.callVoid(remote_desktop, method, args) catch |err| {
            const reason = if (err == error.Remote) connection.failure.slice() else @errorName(err);
            portal.problem = .print("The desktop ended input control: {s}", .{reason});
            return error.Permanent;
        };
    }
};

const testing = std.testing;

/// Plays the role of the desktop portal on the test bus.
const FakePortal = struct {
    connection: dbus.Connection,
    /// Answer to the permission dialog: 0 is yes, 1 is no.
    answer: u32,
    log: std.ArrayList(u8) = .empty,

    fn run(fake: *FakePortal) !void {
        while (true) {
            var message = try fake.connection.receive(dbus.default_timeout_ms);
            defer message.deinit();
            if (message.kind != .method_call) continue;
            if (std.mem.eql(u8, message.member, "Quit")) return fake.connection.respond(&message, .{});
            try fake.handle(&message);
        }
    }

    fn handle(fake: *FakePortal, message: *dbus.Message) !void {
        const connection = &fake.connection;
        const is = struct {
            fn is(a: *const dbus.Message, name: []const u8) bool {
                return std.mem.eql(u8, a.member, name);
            }
        }.is;
        if (is(message, "Register")) {
            return connection.respondError(message, "org.freedesktop.DBus.Error.UnknownMethod", "old portal");
        }
        try fake.log.print(testing.allocator, "{s}", .{message.member});
        var results: []const Entry = &.{};
        var code: u32 = 0;
        if (is(message, "CreateSession")) {
            results = &.{.{ .key = "session_handle", .value = .{ .string = "/session" } }};
        } else if (is(message, "SelectDevices")) {
            const args = try message.read(struct { ObjectPath, []const Entry });
            if (Variant.find(args[1], "restore_token")) |token| {
                try fake.log.print(testing.allocator, "({s})", .{token.string});
            }
        } else if (is(message, "Start")) {
            results = &.{.{ .key = "restore_token", .value = .{ .string = "new-token" } }};
            code = fake.answer;
        } else {
            if (is(message, "NotifyPointerMotion")) {
                const args = try message.read(struct { ObjectPath, []const Entry, f64, f64 });
                try fake.log.print(testing.allocator, "({s},{d},{d})", .{ args[0].text, args[2], args[3] });
            } else if (is(message, "NotifyKeyboardKeycode")) {
                const args = try message.read(struct { ObjectPath, []const Entry, i32, u32 });
                try fake.log.print(testing.allocator, "({d},{d})", .{ args[2], args[3] });
            } else {
                return connection.respondError(message, "org.freedesktop.DBus.Error.AccessDenied", "Invalid session");
            }
            try fake.log.append(testing.allocator, ' ');
            return connection.respond(message, .{});
        }
        try fake.log.append(testing.allocator, ' ');
        const path = "/org/freedesktop/portal/desktop/request/1";
        // The signal may come even before the reply.
        try connection.emit(path, "org.freedesktop.portal.Request", "Response", .{ code, results });
        try connection.respond(message, .{ObjectPath{ .text = path }});
    }
};

fn expectSession(answer: u32, token_path: []const u8, expected_log: []const u8) !void {
    var environ = try testing.environ.createMap(testing.allocator);
    defer environ.deinit();
    var fake: FakePortal = .{ .connection = try dbus.openForTest(), .answer = answer };
    defer fake.connection.close();
    defer fake.log.deinit(testing.allocator);
    // The session of a real desktop has its own portal already.
    if (try fake.connection.hasOwner(portal_name)) return error.SkipZigTest;
    try fake.connection.requestName(portal_name);
    const thread = try std.Thread.spawn(.{}, FakePortal.run, .{&fake});
    {
        defer thread.join();
        var control = try dbus.openForTest();
        defer control.close();
        defer control.callVoid(remote_desktop, "Quit", .{}) catch {};

        var problem: Text = .empty;
        const result = Portal.connect(testing.allocator, testing.io, &environ, token_path, &problem);
        if (answer != 0) {
            try testing.expectError(error.Permanent, result);
            try testing.expectEqualStrings("Permission to control the mouse and keyboard was denied", problem.slice());
        } else {
            var portal = try result;
            defer portal.deinit();
            try portal.moveMouse(3, -3);
            try portal.tapShift();
            try testing.expectError(error.Permanent, portal.scroll());
            try testing.expectEqualStrings("The desktop ended input control: Invalid session", portal.problem.slice());
        }
    }
    try testing.expectEqualStrings(expected_log, fake.log.items);
}

test "portal session with a saved token, and a denied one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const token_path = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/token", .{tmp.sub_path});

    const input = "NotifyPointerMotion(/session,3,-3) NotifyKeyboardKeycode(42,1) " ++
        "NotifyKeyboardKeycode(42,0) NotifyPointerAxisDiscrete";
    try expectSession(0, token_path, "CreateSession SelectDevices Start " ++ input);
    var token: [32]u8 = undefined;
    try testing.expectEqualStrings("new-token", try Io.Dir.cwd().readFile(testing.io, token_path, &token));
    try expectSession(0, token_path, "CreateSession SelectDevices(new-token) Start " ++ input);
    try expectSession(1, token_path, "CreateSession SelectDevices(new-token) Start ");
}
