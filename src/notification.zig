//! Desktop notifications.

const std = @import("std");
const Io = std.Io;
const Environ = std.process.Environ;

const about = @import("about.zig");
const dbus = @import("dbus.zig");
const icon = @import("icon.zig");
const Text = @import("text.zig").Text;

/// Shows a notification without waiting for it. Some desktops block until the
/// notification is handled.
pub fn show(gpa: std.mem.Allocator, io: Io, environ: *const Environ.Map, text: []const u8) void {
    const thread = std.Thread.spawn(.{}, run, .{ gpa, io, environ, Text.init(text) }) catch |err| {
        std.log.err("cannot show a notification: {t}", .{err});
        return;
    };
    thread.detach();
}

fn run(gpa: std.mem.Allocator, io: Io, environ: *const Environ.Map, text: Text) void {
    send(gpa, io, environ, text.slice()) catch |err| {
        std.log.err("cannot show a notification: {t}", .{err});
    };
}

fn send(gpa: std.mem.Allocator, io: Io, environ: *const Environ.Map, text: []const u8) !void {
    const image = try icon.app(gpa);
    defer image.deinit(gpa);
    var connection: dbus.Connection = try .open(gpa, io, environ);
    defer connection.close();

    const width: i32 = @intCast(image.width);
    const hints: []const dbus.Entry = &.{
        .{ .key = "desktop-entry", .value = .{ .string = about.app_id } },
        // The program is not installed, so the desktop does not know its icon.
        .{ .key = "image-data", .value = .{ .image = .{
            .width = width,
            .height = @intCast(image.height),
            .row_size = width * 4,
            .has_alpha = true,
            .bits_per_sample = 8,
            .channels = 4,
            .bytes = .{ .data = image.rgba },
        } } },
    };
    const new: u32 = 0;
    const no_icon_name = "";
    const no_actions: []const []const u8 = &.{};
    const default_time: i32 = -1;
    try connection.callVoid(.{
        .destination = "org.freedesktop.Notifications",
        .path = "/org/freedesktop/Notifications",
        .interface = "org.freedesktop.Notifications",
    }, "Notify", .{ about.name, new, no_icon_name, about.name, text, no_actions, hints, default_time });
}

test "notification has a title, a text and an icon" {
    const testing = std.testing;
    const service = "org.freedesktop.Notifications";
    var server = try dbus.openForTest();
    defer server.close();
    if (try server.hasOwner(service)) return error.SkipZigTest;
    try server.requestName(service);
    var environ = try testing.environ.createMap(testing.allocator);
    defer environ.deinit();
    const thread = try std.Thread.spawn(.{}, run, .{ testing.allocator, testing.io, &environ, Text.init("Mouse moved") });
    defer thread.join();
    while (true) {
        var message = try server.receive(5000);
        defer message.deinit();
        if (message.kind != .method_call) continue;
        const args = try message.read(struct { []const u8, u32, []const u8, []const u8, []const u8, []const []const u8, []const dbus.Entry });
        try testing.expectEqualStrings(about.name, args[3]);
        try testing.expectEqualStrings("Mouse moved", args[4]);
        try testing.expect(dbus.Variant.find(args[6], "image-data") != null);
        return server.respond(&message, .{@as(u32, 1)});
    }
}
