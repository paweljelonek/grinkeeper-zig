//! Icons built into the program.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const app_png = @embedFile("app-icon");
const active_png = @embedFile("tray-active-icon");
const paused_png = @embedFile("tray-paused-icon");

pub const Image = struct {
    width: u32,
    height: u32,
    /// Four bytes per pixel: red, green, blue, alpha.
    rgba: []u8,

    pub fn deinit(image: Image, gpa: Allocator) void {
        gpa.free(image.rgba);
    }

    /// Changes the pixels to the order that the tray expects.
    pub fn toArgb(image: Image) void {
        var pixels = std.mem.window(u8, image.rgba, 4, 4);
        while (pixels.next()) |pixel| {
            std.mem.rotate(u8, @constCast(pixel), 3);
        }
    }
};

/// The large app icon.
pub fn app(gpa: Allocator) !Image {
    return decode(gpa, app_png);
}

pub fn tray(gpa: Allocator, active: bool) !Image {
    return decode(gpa, if (active) active_png else paused_png);
}

const bytes_per_pixel = 4;

/// Decodes the only kind of PNG that the icons use: 8-bit RGBA, not interlaced.
fn decode(gpa: Allocator, png: []const u8) !Image {
    var reader: Io.Reader = .fixed(png);
    if (!std.mem.eql(u8, try reader.take(8), "\x89PNG\r\n\x1a\n")) return error.NotPng;

    var width: u32 = 0;
    var height: u32 = 0;
    var compressed: std.ArrayList(u8) = .empty;
    defer compressed.deinit(gpa);
    while (true) {
        const len = try reader.takeInt(u32, .big);
        const kind = (try reader.takeArray(4)).*;
        const data = try reader.take(len);
        try reader.discardAll(4); // Checksum.
        if (std.mem.eql(u8, &kind, "IHDR")) {
            if (data.len != 13) return error.InvalidPng;
            width = std.mem.readInt(u32, data[0..4], .big);
            height = std.mem.readInt(u32, data[4..8], .big);
            if (!std.mem.eql(u8, data[8..], &.{ 8, 6, 0, 0, 0 })) return error.UnsupportedPng;
        } else if (std.mem.eql(u8, &kind, "IDAT")) {
            try compressed.appendSlice(gpa, data);
        } else if (std.mem.eql(u8, &kind, "IEND")) break;
    }
    if (width == 0 or height == 0 or width > 4096 or height > 4096) return error.InvalidPng;

    const rgba = try gpa.alloc(u8, width * height * bytes_per_pixel);
    errdefer gpa.free(rgba);
    var input: Io.Reader = .fixed(compressed.items);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress: flate.Decompress = .init(&input, .zlib, &window);
    const stride = width * bytes_per_pixel;
    for (0..height) |y| {
        const filter = try decompress.reader.takeByte();
        const row = rgba[y * stride ..][0..stride];
        try decompress.reader.readSliceAll(row);
        const above: ?[]const u8 = if (y > 0) rgba[(y - 1) * stride ..][0..stride] else null;
        try removeFilter(filter, row, above);
    }
    return .{ .width = width, .height = height, .rgba = rgba };
}

fn removeFilter(filter: u8, row: []u8, above_row: ?[]const u8) !void {
    for (row, 0..) |*byte, x| {
        const has_left = x >= bytes_per_pixel;
        const left: i16 = if (has_left) row[x - bytes_per_pixel] else 0;
        const above: i16 = if (above_row) |above| above[x] else 0;
        const corner: i16 = if (above_row != null and has_left) above_row.?[x - bytes_per_pixel] else 0;
        const predicted: i16 = switch (filter) {
            0 => 0,
            1 => left,
            2 => above,
            3 => @divFloor(left + above, 2),
            4 => paeth(left, above, corner),
            else => return error.InvalidPng,
        };
        byte.* +%= @intCast(predicted);
    }
}

fn paeth(left: i16, above: i16, corner: i16) i16 {
    const estimate = left + above - corner;
    const to_left = @abs(estimate - left);
    const to_above = @abs(estimate - above);
    const to_corner = @abs(estimate - corner);
    if (to_left <= to_above and to_left <= to_corner) return left;
    return if (to_above <= to_corner) above else corner;
}

const testing = std.testing;

fn pixelAt(image: Image, x: usize, y: usize) [4]u8 {
    return image.rgba[(y * image.width + x) * 4 ..][0..4].*;
}

test "app icon is a large blue square with a transparent background" {
    const image = try app(testing.allocator);
    defer image.deinit(testing.allocator);
    try testing.expectEqual(256, image.width);
    try testing.expectEqual(256, image.height);
    try testing.expectEqual(0, pixelAt(image, 0, 0)[3]);
    // The forehead has the main color.
    try testing.expectEqual([4]u8{ 0x3b, 0x82, 0xf6, 0xff }, pixelAt(image, 128, 95));
}

test "tray icons differ in shape and not only in color" {
    const active = try tray(testing.allocator, true);
    defer active.deinit(testing.allocator);
    const paused = try tray(testing.allocator, false);
    defer paused.deinit(testing.allocator);
    try testing.expectEqual(active.rgba.len, paused.rgba.len);
    var different: usize = 0;
    for (0..active.rgba.len / 4) |index| {
        const opaque_in_active = active.rgba[index * 4 + 3] > 127;
        const opaque_in_paused = paused.rgba[index * 4 + 3] > 127;
        if (opaque_in_active != opaque_in_paused) different += 1;
    }
    try testing.expect(different > active.rgba.len / 4 / 10);
}

test "alpha goes first for the tray" {
    var rgba = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const image: Image = .{ .width = 2, .height = 1, .rgba = &rgba };
    image.toArgb();
    try testing.expectEqualSlices(u8, &.{ 4, 1, 2, 3, 8, 5, 6, 7 }, image.rgba);
}

test "broken images are errors" {
    try testing.expectError(error.NotPng, decode(testing.allocator, "GIF89a..."));
    try testing.expectError(error.EndOfStream, decode(testing.allocator, active_png[0..100]));
}
