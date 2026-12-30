//! Content of the about window.

const std = @import("std");
const dvui = @import("dvui");

const about = @import("../about.zig");
const config = @import("../config.zig");
const icon = @import("../icon.zig");
const ipc = @import("../ipc.zig");
const theme = @import("theme.zig");

pub const title = "About " ++ about.name;
pub const size: dvui.Size = .{ .w = 430, .h = 310 };

const icon_size = 64;
const label_width = 90;

const full_text = about.description ++ ".";
const second_line = std.mem.indexOf(u8, full_text, " and your").?;

pub const AboutWindow = struct {
    theme: config.Theme,
    /// Color scheme of the desktop.
    scheme: theme.Scheme,

    pub fn handle(window: *AboutWindow, message: ipc.ToWindow) bool {
        switch (message) {
            .theme => |chosen| window.theme = chosen,
            else => {},
        }
        return true;
    }

    pub fn setScheme(window: *AboutWindow, scheme: theme.Scheme) void {
        window.scheme = scheme;
    }

    pub fn currentTheme(window: *const AboutWindow) dvui.Theme {
        return theme.resolve(window.theme, window.scheme);
    }

    /// Draws one frame. The window closes only from its title bar.
    pub fn frame(_: *AboutWindow) bool {
        var page = dvui.box(@src(), .{}, .{ .expand = .both, .background = true, .style = .window, .padding = .all(8) });
        defer page.deinit();

        _ = dvui.image(@src(), .{ .source = .{ .imageFile = .{ .bytes = icon.app_png, .name = "icon" } } }, .{
            .min_size_content = .all(icon_size),
            .gravity_x = 0.5,
            .margin = .{ .y = 4, .h = 4 },
            .label = .{ .text = about.name ++ " icon" },
            .tag = "icon",
        });
        const centered: dvui.Options = .{ .gravity_x = 0.5, .padding = .all(2) };
        dvui.labelNoFmt(@src(), about.name, .{}, centered.override(.{ .font = .theme(.heading), .tag = "name" }));
        dvui.labelNoFmt(@src(), "Version " ++ about.version, .{}, centered);
        dvui.labelNoFmt(@src(), "Only an experiment with the Zig language", .{}, centered);
        // A label does not wrap, and the whole text is too wide for one line.
        dvui.labelNoFmt(@src(), full_text[0..second_line], .{}, centered.override(.{ .margin = .{ .y = 6 } }));
        dvui.labelNoFmt(@src(), full_text[second_line + 1 ..], .{}, centered.override(.{
            .margin = .{ .h = 8 },
            .tag = "description",
        }));

        detail(@src(), "Author", about.author, null);
        detail(@src(), "License", about.license, null);
        detail(@src(), "Port of", "grinkeeper", about.original);
        detail(@src(), "Inspired by", "keep-presence-gui", about.inspiration);
        return true;
    }
};

fn detail(src: std.builtin.SourceLocation, name: []const u8, text: []const u8, url: ?[]const u8) void {
    var row = dvui.box(src, .{ .dir = .horizontal }, .{});
    defer row.deinit();
    const padding: dvui.Options = .{ .padding = .all(3) };
    dvui.labelNoFmt(@src(), name, .{}, padding.override(.{ .min_size_content = .width(label_width) }));
    if (url) |address| {
        dvui.link(@src(), .{ .url = address, .label = text }, padding.override(.{ .tag = text }));
    } else {
        dvui.labelNoFmt(@src(), text, .{}, padding);
    }
}

const testing = std.testing;

const Fixture = struct {
    var window: AboutWindow = undefined;

    fn frame() !dvui.App.Result {
        dvui.themeSet(window.currentTheme());
        return if (window.frame()) .ok else .close;
    }
};

test "content is centered, fits, and follows the theme" {
    Fixture.window = .{ .theme = .light, .scheme = .dark };
    var harness: dvui.testing = try .init(.{ .window_size = size });
    defer harness.deinit();
    try dvui.testing.settle(Fixture.frame);
    try testing.expect(!dvui.themeGet().dark);

    const screen = dvui.windowRectPixels();
    const image = (try dvui.testing.tagGet("icon")).rect;
    const name = (try dvui.testing.tagGet("name")).rect;
    try testing.expect(image.y + image.h <= name.y);
    try testing.expectApproxEqAbs(screen.w / 2, image.center().x, 2);
    try testing.expectApproxEqAbs(screen.w / 2, name.center().x, 2);
    const description = (try dvui.testing.tagGet("description")).rect;
    try testing.expect(description.x >= 0 and description.x + description.w <= screen.w);
    const last = (try dvui.testing.tagGet("keep-presence-gui")).rect;
    try testing.expect(last.y + last.h <= screen.h);

    try testing.expect(Fixture.window.handle(.{ .theme = .dark }));
    try dvui.testing.settle(Fixture.frame);
    try testing.expect(dvui.themeGet().dark);
}
