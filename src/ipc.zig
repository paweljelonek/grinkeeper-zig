//! Messages between the tray process and its windows: one JSON value per line.

const std = @import("std");
const Io = std.Io;

const config = @import("config.zig");
const Status = @import("engine.zig").Status;
const Text = @import("text.zig").Text;

/// Longer than any message.
pub const max_line = 4096;

pub const WindowKind = enum { settings, about };

/// Values edited in the settings window.
pub const Form = struct {
    settings: config.Settings,
    launch_at_login: bool,
};

/// Sent to a window.
pub const ToWindow = union(enum) {
    /// Always the first message to the settings window.
    init: struct { form: Form, status: Status },
    status: Status,
    /// Always the first message to the about window, sent again on a change.
    theme: config.Theme,
    /// Come to the front.
    focus,
    /// Result of `FromWindow.save`: an error text, or `null` on success.
    saved: ?Text,
};

/// Sent by the settings window.
pub const FromWindow = union(enum) {
    toggle,
    save: Form,
};

pub fn write(writer: *Io.Writer, message: anytype) Io.Writer.Error!void {
    try std.json.Stringify.value(message, .{}, writer);
    try writer.writeByte('\n');
    try writer.flush();
}

/// Reads the next message. Returns `null` when the other side is gone.
///
/// The buffer of the reader must have at least `max_line` bytes.
pub fn read(comptime T: type, reader: *Io.Reader) !?T {
    const line = try reader.takeDelimiter('\n') orelse return null;
    var buffer: [4 * max_line]u8 = undefined;
    var allocator: std.heap.FixedBufferAllocator = .init(&buffer);
    // The messages keep no pointers, so the buffer can go away.
    return try std.json.parseFromSliceLeaky(T, allocator.allocator(), line, .{});
}

const testing = std.testing;

test "messages survive the pipe in order" {
    const status: Status = .{ .running = true, .problem = .init("line one\nline \"two\" ł") };
    const messages = [_]ToWindow{
        .{ .init = .{ .form = .{ .settings = .{ .mode = .scroll }, .launch_at_login = true }, .status = status } },
        .{ .status = status },
        .{ .theme = .light },
        .focus,
        .{ .saved = null },
        .{ .saved = .init("disk full") },
    };
    var buffer: [max_line]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    for (messages) |message| try write(&writer, message);

    var reader: Io.Reader = .fixed(writer.buffered());
    for (messages) |message| {
        const received = (try read(ToWindow, &reader)).?;
        try testing.expectEqualDeep(message, received);
    }
    try testing.expect(try read(ToWindow, &reader) == null);
}

test "garbage is an error" {
    var reader: Io.Reader = .fixed("hello\n");
    try testing.expectError(error.SyntaxError, read(ToWindow, &reader));
}
