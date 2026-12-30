//! Starts the app when the user logs in.

const std = @import("std");
const Io = std.Io;

const about = @import("about.zig");
const writeAtomic = @import("paths.zig").writeAtomic;

/// An entry file in the autostart directory of the desktop.
pub const Autostart = struct {
    file: []const u8,
    program: []const u8,

    /// The paths live as long as the arena.
    pub fn init(arena: std.mem.Allocator, dir: []const u8, program: []const u8) !Autostart {
        return .{
            .file = try std.fs.path.join(arena, &.{ dir, about.app_id ++ ".desktop" }),
            .program = program,
        };
    }

    pub fn isEnabled(autostart: Autostart, io: Io) bool {
        Io.Dir.cwd().access(io, autostart.file, .{}) catch return false;
        return true;
    }

    pub fn setEnabled(autostart: Autostart, io: Io, enabled: bool) !void {
        if (enabled) {
            var buffer: [4 * Io.Dir.max_path_bytes]u8 = undefined;
            var writer: Io.Writer = .fixed(&buffer);
            try writeEntry(&writer, autostart.program);
            return writeAtomic(io, autostart.file, writer.buffered());
        }
        Io.Dir.cwd().deleteFile(io, autostart.file) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
};

fn writeEntry(writer: *Io.Writer, program: []const u8) !void {
    if (std.mem.findAny(u8, program, "\r\n") != null) return error.LineBreakInProgramPath;
    if (!std.unicode.utf8ValidateSlice(program)) return error.ProgramPathIsNotUtf8;
    try writer.writeAll("[Desktop Entry]\n" ++
        "Type=Application\n" ++
        "Name=" ++ about.name ++ "\n" ++
        "Comment=" ++ about.description ++ "\n" ++
        "Exec=\"");
    // Quoting rules of the Exec key, then those of string values, which double
    // each backslash.
    for (program) |byte| switch (byte) {
        '"', '`', '$' => try writer.print("\\\\{c}", .{byte}),
        '\\' => try writer.writeAll("\\\\\\\\"),
        '%' => try writer.writeAll("%%"),
        else => try writer.writeByte(byte),
    };
    try writer.writeAll("\"\n" ++
        "Terminal=false\n" ++
        "X-GNOME-Autostart-enabled=true\n");
}

const testing = std.testing;

test "special characters are escaped" {
    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    try writeEntry(&writer, "/a b/$x\"y\\z%");
    const expected =
        \\Exec="/a b/\\$x\\"y\\\\z%%"
    ;
    try testing.expect(std.mem.find(u8, writer.buffered(), expected) != null);
    try testing.expectError(error.LineBreakInProgramPath, writeEntry(&writer, "/a\nb"));
}

test "enabling creates the entry and disabling removes it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const dir = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}/autostart", .{tmp.sub_path});
    const autostart: Autostart = try .init(arena.allocator(), dir, "/opt/grinkeeper-zig");
    try testing.expect(!autostart.isEnabled(testing.io));
    try autostart.setEnabled(testing.io, false);
    try autostart.setEnabled(testing.io, true);
    try testing.expect(autostart.isEnabled(testing.io));
    try autostart.setEnabled(testing.io, false);
    try testing.expect(!autostart.isEnabled(testing.io));
}
