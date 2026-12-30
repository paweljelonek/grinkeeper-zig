//! Window colors.

const std = @import("std");
const Io = std.Io;
const Environ = std.process.Environ;
const dvui = @import("dvui");

const dbus = @import("../dbus.zig");
const Theme = @import("../config.zig").Theme;

pub const Scheme = dvui.enums.ColorScheme;

/// Used when the desktop does not tell its color scheme.
pub const default_scheme: Scheme = .dark;

/// `system` is the color scheme of the desktop.
pub fn resolve(theme: Theme, system: Scheme) dvui.Theme {
    const scheme: Scheme = switch (theme) {
        .system => system,
        .light => .light,
        .dark => .dark,
    };
    return switch (scheme) {
        .light => dvui.Theme.builtin.adwaita_light,
        .dark => dvui.Theme.builtin.adwaita_dark,
    };
}

/// Asks the desktop portal for the color scheme, on X11 and Wayland alike.
pub fn detect(gpa: std.mem.Allocator, io: Io, environ: *const Environ.Map) !Scheme {
    var connection: dbus.Connection = try .open(gpa, io, environ);
    defer connection.close();
    const portal: dbus.Target = .{
        .destination = "org.freedesktop.portal.Desktop",
        .path = "/org/freedesktop/portal/desktop",
        .interface = "org.freedesktop.portal.Settings",
    };
    const args = .{ "org.freedesktop.appearance", "color-scheme" };
    var reply = connection.call(portal, "ReadOne", args, dbus.default_timeout_ms) catch |err| switch (err) {
        // Older portals have only this method.
        error.Remote => try connection.call(portal, "Read", args, dbus.default_timeout_ms),
        else => return err,
    };
    defer reply.deinit();
    return switch ((try reply.read(struct { dbus.Variant }))[0]) {
        .uint32 => |value| fromPortal(value),
        else => error.InvalidMessage,
    };
}

fn fromPortal(value: u32) Scheme {
    const prefer_light = 2;
    return if (value == prefer_light) .light else default_scheme;
}

const testing = std.testing;

test "only a light preference gives a light theme" {
    try testing.expectEqual(.light, fromPortal(2));
    try testing.expectEqual(.dark, fromPortal(1));
    try testing.expectEqual(.dark, fromPortal(0));
}

test "detected scheme is used only for the system theme" {
    try testing.expect(!resolve(.system, .light).dark);
    try testing.expect(resolve(.system, .dark).dark);
    try testing.expect(resolve(.dark, .light).dark);
    try testing.expect(!resolve(.light, .dark).dark);
}
