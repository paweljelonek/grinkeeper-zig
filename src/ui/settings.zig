//! Content of the settings window.

const std = @import("std");
const Io = std.Io;
const dvui = @import("dvui");

const about = @import("../about.zig");
const config = @import("../config.zig");
const Status = @import("../engine.zig").Status;
const ipc = @import("../ipc.zig");
const Text = @import("../text.zig").Text;
const theme = @import("theme.zig");

pub const title = about.name ++ " - Configuration";
pub const size: dvui.Size = .{ .w = 430, .h = 420 };

const label_width = 140;

pub const SettingsWindow = struct {
    form: ipc.Form,
    status: Status,
    /// Color scheme of the desktop.
    scheme: theme.Scheme,
    /// Messages to the tray process.
    output: *Io.Writer,
    problem: ?Text = null,
    /// Whether the number fields contain valid numbers.
    idle_valid: bool = true,
    pixels_valid: bool = true,

    /// Returns `false` when the window should close.
    pub fn handle(window: *SettingsWindow, message: ipc.ToWindow) bool {
        switch (message) {
            .status => |status| window.status = status,
            .saved => |problem| {
                if (problem == null) return false;
                window.problem = problem;
            },
            .init, .theme, .focus => {},
        }
        return true;
    }

    pub fn setScheme(window: *SettingsWindow, scheme: theme.Scheme) void {
        window.scheme = scheme;
    }

    /// The chosen theme is shown at once, but stays only after saving.
    pub fn currentTheme(window: *const SettingsWindow) dvui.Theme {
        return theme.resolve(window.form.settings.theme, window.scheme);
    }

    fn send(window: *SettingsWindow, message: ipc.FromWindow) void {
        ipc.write(window.output, message) catch |err| {
            window.problem = .print("Cannot reach {s}: {t}", .{ about.name, err });
        };
    }

    /// Draws one frame. Returns `false` when the window should close.
    pub fn frame(window: *SettingsWindow) bool {
        var page = dvui.box(@src(), .{}, .{ .expand = .both, .background = true, .style = .window, .padding = .all(8) });
        defer page.deinit();

        window.drawForm();
        _ = dvui.separator(@src(), .{ .expand = .horizontal, .margin = .{ .y = 8, .h = 4 } });
        window.drawStatus();
        _ = dvui.spacer(@src(), .{ .expand = .vertical });
        return window.drawButtons();
    }

    fn drawForm(window: *SettingsWindow) void {
        const settings = &window.form.settings;
        {
            var row = beginRow(@src(), "Mode");
            defer row.deinit();
            choice(@src(), config.Mode, &settings.mode, "Mode");
        }
        {
            var row = beginRow(@src(), "Idle interval");
            defer row.deinit();
            window.idle_valid = number(@src(), &settings.idle_seconds, config.idle_seconds_range, "s", "Idle interval");
        }
        {
            var row = beginRow(@src(), "Mouse movement");
            defer row.deinit();
            window.pixels_valid = number(@src(), &settings.pixels, config.pixels_range, "px", "Mouse movement");
        }
        {
            var row = beginRow(@src(), "Theme");
            defer row.deinit();
            choice(@src(), config.Theme, &settings.theme, "Theme");
        }
        _ = dvui.spacer(@src(), .{ .min_size_content = .height(4) });
        for ([_]struct { *bool, []const u8 }{
            .{ &settings.circular, "Circular mouse movement" },
            .{ &settings.start_on_launch, "Start when the app opens" },
            .{ &settings.notify, "Show a notification after each action" },
            .{ &window.form.launch_at_login, "Launch at login" },
        }, 0..) |option, index| {
            _ = dvui.checkbox(@src(), option[0], option[1], .{ .id_extra = index, .tag = option[1], .padding = .all(4) });
        }
    }

    fn drawStatus(window: *const SettingsWindow) void {
        const state = if (window.status.running) "Status: running" else "Status: paused";
        dvui.labelNoFmt(@src(), state, .{}, .{ .tag = state });
        for ([_]*const ?Text{ &window.status.problem, &window.problem }, 0..) |text, index| {
            if (text.*) |*problem| drawProblem(problem.slice(), index);
        }
    }

    fn drawProblem(text: []const u8, index: usize) void {
        const color = dvui.themeGet().err.fill orelse dvui.Color.red;
        // Wraps long texts, unlike a label.
        var layout = dvui.textLayout(@src(), .{}, .{
            .id_extra = index,
            .expand = .horizontal,
            .background = false,
            .color_text = .{ .color = color },
            .tag = text,
        });
        defer layout.deinit();
        layout.addText(text, .{});
    }

    fn drawButtons(window: *SettingsWindow) bool {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row.deinit();
        const toggle = if (window.status.running) "Pause" else "Start";
        if (dvui.button(@src(), toggle, .{}, .{ .tag = toggle })) window.send(.toggle);
        _ = dvui.spacer(@src(), .{ .expand = .horizontal });
        if (dvui.button(@src(), "Cancel", .{}, .{ .tag = "Cancel" })) return false;
        if (dvui.button(@src(), "Save", .{}, .{ .tag = "Save", .style = .highlight })) window.save();
        return true;
    }

    fn save(window: *SettingsWindow) void {
        window.problem = null;
        if (!window.idle_valid) {
            window.problem = rangeProblem("Idle interval", config.idle_seconds_range, "s");
        } else if (!window.pixels_valid) {
            window.problem = rangeProblem("Mouse movement", config.pixels_range, "px");
        } else {
            window.send(.{ .save = window.form });
        }
    }
};

fn rangeProblem(name: []const u8, range: config.Range, unit: []const u8) Text {
    return .print("{s} must be from {d} to {d} {s}", .{ name, range.min, range.max, unit });
}

fn beginRow(src: std.builtin.SourceLocation, label: []const u8) *dvui.BoxWidget {
    const row = dvui.box(src, .{ .dir = .horizontal }, .{ .expand = .horizontal });
    dvui.labelNoFmt(@src(), label, .{}, .{ .min_size_content = .width(label_width), .gravity_y = 0.5 });
    return row;
}

/// A list of the values of an enum that has a method `label`.
fn choice(src: std.builtin.SourceLocation, comptime T: type, value: *T, tag: []const u8) void {
    const values = comptime std.enums.values(T);
    comptime var labels: [values.len][]const u8 = undefined;
    comptime for (values, &labels) |item, *label| {
        label.* = item.label();
    };
    const shown = labels;
    var index: usize = @backingInt(value.*);
    if (dvui.dropdown(src, &shown, .{ .choice = &index }, .{}, .{
        .min_size_content = .width(110),
        .tag = tag,
        .label = .{ .text = tag },
    })) value.* = values[index];
}

/// Returns whether the field contains a number in the range.
fn number(src: std.builtin.SourceLocation, value: *u32, range: config.Range, unit: []const u8, tag: []const u8) bool {
    const result = dvui.textEntryNumber(src, u32, .{
        .min = range.min,
        .max = range.max,
        .value = value,
        .text_limit = 5,
    }, .{ .tag = tag, .label = .{ .text = tag } });
    dvui.labelNoFmt(@src(), unit, .{}, .{ .gravity_y = 0.5 });
    return result.value == .Valid;
}

const testing = std.testing;

/// The test functions of dvui take no context.
const Fixture = struct {
    var window: SettingsWindow = undefined;
    var output: Io.Writer.Allocating = undefined;

    fn init(status: Status) !dvui.testing {
        output = .init(testing.allocator);
        window = .{
            .form = .{ .settings = .{}, .launch_at_login = false },
            .status = status,
            .scheme = .dark,
            .output = &output.writer,
        };
        const harness: dvui.testing = try .init(.{ .window_size = size });
        try dvui.testing.settle(frame);
        return harness;
    }

    fn deinit(harness: *dvui.testing) void {
        harness.deinit();
        output.deinit();
    }

    fn frame() !dvui.App.Result {
        dvui.themeSet(window.currentTheme());
        return if (window.frame()) .ok else .close;
    }

    fn click(tag: []const u8) !void {
        try dvui.testing.moveTo(tag);
        try dvui.testing.click(.left);
        try dvui.testing.settle(frame);
    }

    fn replaceText(tag: []const u8, text: []const u8) !void {
        try click(tag);
        try dvui.testing.pressKey(.a, .lcontrol);
        try dvui.testing.settle(frame);
        try dvui.testing.writeText(text);
        try dvui.testing.settle(frame);
    }

    /// Returns the next message to the tray process.
    fn sent() !?ipc.FromWindow {
        var reader: Io.Reader = .fixed(output.written());
        defer output.clearRetainingCapacity();
        return ipc.read(ipc.FromWindow, &reader);
    }
};

test "save sends the edited form" {
    var harness = try Fixture.init(.{});
    defer Fixture.deinit(&harness);
    try Fixture.click("Launch at login");
    try Fixture.click("Circular mouse movement");
    try testing.expect(try Fixture.sent() == null);
    try Fixture.click("Save");
    const form = (try Fixture.sent()).?.save;
    try testing.expectEqual(ipc.Form{ .settings = .{ .circular = true }, .launch_at_login = true }, form);
}

test "numbers out of range are not saved" {
    var harness = try Fixture.init(.{});
    defer Fixture.deinit(&harness);
    try Fixture.replaceText("Idle interval", "3");
    try Fixture.click("Save");
    try testing.expect(try Fixture.sent() == null);
    try dvui.testing.expectVisible("Idle interval must be from 5 to 3600 s");

    try Fixture.replaceText("Idle interval", "30");
    try Fixture.click("Save");
    try testing.expectEqual(30, (try Fixture.sent()).?.save.settings.idle_seconds);
}

test "chosen theme is previewed and saved only on request" {
    var harness = try Fixture.init(.{});
    defer Fixture.deinit(&harness);
    try testing.expect(dvui.themeGet().dark);
    try Fixture.click("Theme");
    // The list opens over the field with the current item under the cursor.
    try dvui.testing.pressKey(.down, .none);
    try dvui.testing.settle(Fixture.frame);
    try dvui.testing.pressKey(.enter, .none);
    try dvui.testing.settle(Fixture.frame);
    try testing.expectEqual(.light, Fixture.window.form.settings.theme);
    try testing.expect(!dvui.themeGet().dark);
    try testing.expect(try Fixture.sent() == null);
    try Fixture.click("Save");
    try testing.expectEqual(.light, (try Fixture.sent()).?.save.settings.theme);
}

test "cancel closes without saving" {
    var harness = try Fixture.init(.{});
    defer Fixture.deinit(&harness);
    try testing.expectError(error.closed, Fixture.click("Cancel"));
    try testing.expect(try Fixture.sent() == null);
}

test "toggle button follows the status" {
    var harness = try Fixture.init(.{});
    defer Fixture.deinit(&harness);
    try Fixture.click("Start");
    try testing.expect((try Fixture.sent()).? == .toggle);
    try testing.expect(Fixture.window.handle(.{ .status = .{ .running = true } }));
    try dvui.testing.settle(Fixture.frame);
    try dvui.testing.expectVisible("Pause");
    try dvui.testing.expectVisible("Status: running");
}

test "problems are shown above the buttons, and a successful save closes" {
    const problem = "This Wayland desktop does not allow simulated keys, use the mouse mode";
    var harness = try Fixture.init(.{ .running = true, .problem = .init(problem) });
    defer Fixture.deinit(&harness);
    try testing.expect(Fixture.window.handle(.{ .saved = .init("disk full") }));
    try dvui.testing.settle(Fixture.frame);
    const buttons = (try dvui.testing.tagGet("Save")).rect;
    for ([_][]const u8{ problem, "disk full" }) |text| {
        const rect = (try dvui.testing.tagGet(text)).rect;
        try testing.expect(rect.y + rect.h <= buttons.y);
    }
    try testing.expect(buttons.y + buttons.h <= dvui.windowRectPixels().h);
    try testing.expect(!Fixture.window.handle(.{ .saved = null }));
}
