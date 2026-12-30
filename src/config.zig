//! User settings and their storage.

const std = @import("std");
const Io = std.Io;

const writeAtomic = @import("paths.zig").writeAtomic;

pub const Range = struct {
    min: u32,
    max: u32,

    pub fn contains(range: Range, value: u32) bool {
        return value >= range.min and value <= range.max;
    }
};

pub const idle_seconds_range: Range = .{ .min = 5, .max = 3600 };
pub const pixels_range: Range = .{ .min = 1, .max = 100 };

/// What to simulate when the computer is idle.
pub const Mode = enum {
    mouse,
    keyboard,
    both,
    scroll,

    pub fn label(mode: Mode) []const u8 {
        return switch (mode) {
            .mouse => "Mouse",
            .keyboard => "Keyboard",
            .both => "Both",
            .scroll => "Scroll",
        };
    }
};

/// Colors of the windows.
pub const Theme = enum {
    /// Same as the desktop.
    system,
    light,
    dark,

    pub fn label(theme: Theme) []const u8 {
        return switch (theme) {
            .system => "System",
            .light => "Light",
            .dark => "Dark",
        };
    }
};

pub const Settings = struct {
    mode: Mode = .mouse,
    idle_seconds: u32 = 240,
    pixels: u32 = 1,
    circular: bool = false,
    start_on_launch: bool = true,
    notify: bool = false,
    theme: Theme = .system,

    /// Loads settings. A missing file gives the defaults, and so does each
    /// field that is missing or invalid.
    pub fn load(gpa: std.mem.Allocator, io: Io, path: []const u8) Settings {
        const content = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch |err| {
            if (err != error.FileNotFound) std.log.err("cannot read {s}: {t}", .{ path, err });
            return .{};
        };
        defer gpa.free(content);
        return parse(gpa, content);
    }

    pub fn save(settings: Settings, io: Io, path: []const u8) !void {
        var buffer: [1024]u8 = undefined;
        var writer: Io.Writer = .fixed(&buffer);
        try std.json.Stringify.value(settings, .{ .whitespace = .indent_2 }, &writer);
        try writeAtomic(io, path, writer.buffered());
    }

    fn parse(gpa: std.mem.Allocator, content: []const u8) Settings {
        const root = std.json.parseFromSlice(std.json.Value, gpa, content, .{
            .duplicate_field_behavior = .use_last,
        }) catch return .{};
        defer root.deinit();
        const object = switch (root.value) {
            .object => |object| object,
            else => return .{},
        };
        var settings: Settings = .{};
        inline for (comptime std.meta.fieldNames(Settings)) |name| {
            const field = &@field(settings, name);
            if (object.get(name)) |value| {
                if (convert(@TypeOf(field.*), value)) |valid| field.* = valid;
            }
        }
        return settings.validated();
    }

    fn convert(comptime T: type, value: std.json.Value) ?T {
        switch (value) {
            .integer => |integer| if (T == u32) return std.math.cast(u32, integer),
            .bool => |boolean| if (T == bool) return boolean,
            .string => |string| if (@typeInfo(T) == .@"enum") return std.meta.stringToEnum(T, string),
            else => {},
        }
        return null;
    }

    /// Replaces out of range numbers with their defaults.
    pub fn validated(settings: Settings) Settings {
        const default: Settings = .{};
        var result = settings;
        if (!idle_seconds_range.contains(result.idle_seconds)) result.idle_seconds = default.idle_seconds;
        if (!pixels_range.contains(result.pixels)) result.pixels = default.pixels;
        return result;
    }
};

const testing = std.testing;

const custom: Settings = .{
    .mode = .scroll,
    .idle_seconds = 60,
    .pixels = 7,
    .circular = true,
    .start_on_launch = false,
    .notify = true,
    .theme = .light,
};

fn testParse(content: []const u8) Settings {
    return Settings.parse(testing.allocator, content);
}

fn testFile(tmp: *const testing.TmpDir, buffer: []u8, name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
}

test "save then load keeps every field" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const path = try testFile(&tmp, &buffer, "nested/config.json");
    for ([_]Settings{ custom, .{} }) |settings| {
        try settings.save(testing.io, path);
        try testing.expectEqual(settings, Settings.load(testing.allocator, testing.io, path));
    }
    const dir = try tmp.dir.openDir(testing.io, "nested", .{ .iterate = true });
    defer dir.close(testing.io);
    var entries = dir.iterate();
    try testing.expectEqualStrings("config.json", (try entries.next(testing.io)).?.name);
    // Temporary files must not stay behind.
    try testing.expect(try entries.next(testing.io) == null);
}

test "missing file gives defaults" {
    try testing.expectEqual(Settings{}, Settings.load(testing.allocator, testing.io, ".zig-cache/none.json"));
}

test "corrupt content gives defaults" {
    for ([_][]const u8{ "", "{", "[1]", "null", "\"text\"", "\x00\x01" }) |content| {
        try testing.expectEqual(Settings{}, testParse(content));
    }
}

test "only invalid fields fall back" {
    const parsed = testParse(
        \\{"mode":"dance","idle_seconds":"60","pixels":9,"circular":1,"notify":true,"extra":0}
    );
    try testing.expectEqual(Settings{ .pixels = 9, .notify = true }, parsed);
}

test "every theme is saved and loaded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const path = try testFile(&tmp, &buffer, "config.json");
    for (std.enums.values(Theme)) |theme| {
        var settings = custom;
        settings.theme = theme;
        try settings.save(testing.io, path);
        try testing.expectEqual(settings, Settings.load(testing.allocator, testing.io, path));
    }
}

test "config of the original app is understood" {
    const parsed = testParse(
        \\{"mode":"scroll","idle_seconds":60,"pixels":7,"circular":true,"start_on_launch":false,"notify":true}
    );
    var expected = custom;
    expected.theme = .system;
    try testing.expectEqual(expected, parsed);
}

test "unknown theme falls back to system" {
    inline for (.{ "\"blue\"", "1", "null" }) |theme| {
        const parsed = testParse("{\"pixels\":9,\"theme\":" ++ theme ++ "}");
        try testing.expectEqual(Settings{ .pixels = 9 }, parsed);
    }
}

test "range limits" {
    const cases = [_]struct { i64, i64, u32, u32 }{
        .{ 5, 1, 5, 1 },
        .{ 3600, 100, 3600, 100 },
        .{ 4, 0, 240, 1 },
        .{ 3601, 101, 240, 1 },
        .{ -5, -1, 240, 1 },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        const content = try std.fmt.bufPrint(&buffer, "{{\"idle_seconds\":{d},\"pixels\":{d}}}", .{ case[0], case[1] });
        const parsed = testParse(content);
        try testing.expectEqual(case[2], parsed.idle_seconds);
        try testing.expectEqual(case[3], parsed.pixels);
    }
}
