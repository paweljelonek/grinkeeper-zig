//! A short text stored by value, so messages between threads need no
//! allocation. Longer texts are cut.

const std = @import("std");

pub const Text = struct {
    buffer: [capacity]u8,
    len: u8,

    pub const capacity = 240;
    pub const empty: Text = .{ .buffer = @splat(0), .len = 0 };

    pub fn init(text: []const u8) Text {
        var result: Text = .empty;
        var len = @min(text.len, capacity);
        // Never cut in the middle of a UTF-8 character.
        if (len < text.len) {
            while (len > 0 and text[len] & 0xc0 == 0x80) len -= 1;
        }
        @memcpy(result.buffer[0..len], text[0..len]);
        result.len = @intCast(len);
        return result;
    }

    pub fn print(comptime format: []const u8, args: anytype) Text {
        var buffer: [1024]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        // A full buffer keeps the beginning, which is all that fits anyway.
        writer.print(format, args) catch {};
        return .init(writer.buffered());
    }

    pub fn slice(text: *const Text) []const u8 {
        return text.buffer[0..text.len];
    }

    pub fn eql(a: Text, b: Text) bool {
        return std.mem.eql(u8, a.slice(), b.slice());
    }

    pub fn eqlOptional(a: ?Text, b: ?Text) bool {
        const left = a orelse return b == null;
        const right = b orelse return false;
        return left.eql(right);
    }

    pub fn jsonStringify(text: *const Text, json: *std.json.Stringify) !void {
        try json.write(text.slice());
    }

    pub fn jsonParse(gpa: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Text {
        return .init(try std.json.innerParse([]const u8, gpa, source, options));
    }
};

test "long text is cut between characters" {
    const letters: [Text.capacity][2]u8 = @splat("ł".*);
    const text: Text = .print("a{s}", .{@as([]const u8, @ptrCast(&letters))});
    try std.testing.expect(std.unicode.utf8ValidateSlice(text.slice()));
    try std.testing.expectEqual(Text.capacity - 1, text.len);
    try std.testing.expectEqualStrings("short", Text.init("short").slice());
}

test "optional texts are compared by content" {
    const a: Text = .init("a");
    try std.testing.expect(Text.eqlOptional(null, null));
    try std.testing.expect(Text.eqlOptional(a, .print("{s}", .{"a"})));
    try std.testing.expect(!Text.eqlOptional(a, null));
    try std.testing.expect(!Text.eqlOptional(null, a));
    try std.testing.expect(!Text.eqlOptional(a, .init("b")));
}
