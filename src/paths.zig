//! Per-user file locations.

const std = @import("std");
const Io = std.Io;
const Environ = std.process.Environ;

const about = @import("about.zig");

pub const Paths = struct {
    config: []const u8,
    lock: []const u8,
    /// Token that lets the Wayland portal skip the consent dialog.
    portal_token: []const u8,
    /// Directory with programs that the desktop starts after login.
    autostart: []const u8,

    /// The paths live as long as the arena.
    pub fn forUser(arena: std.mem.Allocator, environ: *const Environ.Map) !Paths {
        const join = std.fs.path.join;
        const base = absolute(environ, "XDG_CONFIG_HOME") orelse
            try join(arena, &.{ absolute(environ, "HOME") orelse return error.NoHomeDirectory, ".config" });
        const config = try join(arena, &.{ base, about.file_name });
        const runtime = absolute(environ, "XDG_RUNTIME_DIR") orelse config;
        return .{
            .config = try join(arena, &.{ config, "config.json" }),
            .lock = try join(arena, &.{ runtime, about.file_name ++ ".lock" }),
            .portal_token = try join(arena, &.{ config, "portal-token" }),
            .autostart = try join(arena, &.{ base, "autostart" }),
        };
    }
};

/// The XDG specification says to ignore paths that are not absolute.
fn absolute(environ: *const Environ.Map, name: []const u8) ?[]const u8 {
    const path = environ.get(name) orelse return null;
    return if (std.fs.path.isAbsolute(path)) path else null;
}

/// Replaces `path` in one step, so readers never see a partial file.
///
/// The file is readable only by the current user.
pub fn writeAtomic(io: Io, path: []const u8, content: []const u8) !void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{
        .permissions = .fromMode(0o600),
        .make_path = true,
        .replace = true,
    });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, content);
    try file.file.sync(io);
    try file.replace(io);
}

const testing = std.testing;

fn testPaths(arena: std.mem.Allocator, variables: []const [2][]const u8) !Paths {
    var environ: Environ.Map = .init(arena);
    for (variables) |variable| try environ.put(variable[0], variable[1]);
    return .forUser(arena, &environ);
}

test "paths follow the XDG variables" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const set = try testPaths(arena.allocator(), &.{
        .{ "HOME", "/home/me" },
        .{ "XDG_CONFIG_HOME", "/config" },
        .{ "XDG_RUNTIME_DIR", "/run/me" },
    });
    try testing.expectEqualStrings("/config/grinkeeper-zig/config.json", set.config);
    try testing.expectEqualStrings("/config/grinkeeper-zig/portal-token", set.portal_token);
    try testing.expectEqualStrings("/config/autostart", set.autostart);
    try testing.expectEqualStrings("/run/me/grinkeeper-zig.lock", set.lock);

    const unset = try testPaths(arena.allocator(), &.{
        .{ "HOME", "/home/me" },
        .{ "XDG_CONFIG_HOME", "relative" },
    });
    try testing.expectEqualStrings("/home/me/.config/grinkeeper-zig/config.json", unset.config);
    try testing.expectEqualStrings("/home/me/.config/grinkeeper-zig/grinkeeper-zig.lock", unset.lock);

    try testing.expectError(error.NoHomeDirectory, testPaths(arena.allocator(), &.{}));
}
