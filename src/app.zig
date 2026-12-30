//! Reacts to events from the tray, the engine and the windows.
//!
//! A host does everything that the app does to the outside world. It has:
//!
//! - `startEngine()`, `stopEngine()`, `configureEngine(Settings)`,
//! - `saveSettings(Settings) ?Text` - returns an error text on failure,
//! - `launchAtLogin() bool`, `setLaunchAtLogin(bool) ?Text`,
//! - `openWindow(WindowKind) bool` - returns `false` if it is already open,
//! - `windowClosed(WindowKind)` - called after a window has closed,
//! - `send(WindowKind, ToWindow)` - does nothing if the window is closed,
//! - `notify([]const u8)`.

const std = @import("std");

const about = @import("about.zig");
const config = @import("config.zig");
const Mode = config.Mode;
const Settings = config.Settings;
const Status = @import("engine.zig").Status;
const EngineEvent = @import("runner.zig").EngineEvent;
const ipc = @import("ipc.zig");
const FromWindow = ipc.FromWindow;
const ToWindow = ipc.ToWindow;
const WindowKind = ipc.WindowKind;
const Text = @import("text.zig").Text;

pub const Event = union(enum) {
    configure,
    toggle,
    set_mode: Mode,
    about,
    quit,
    /// The desktop has no place to show the tray icon.
    tray_missing,
    tray_found,
    engine: EngineEvent,
    window: FromWindow,
    window_closed: WindowKind,
};

/// What the tray icon and menu show.
pub const TrayState = struct {
    mode: Mode,
    status: Status,

    pub fn eql(a: TrayState, b: TrayState) bool {
        return a.mode == b.mode and a.status.eql(b.status);
    }

    /// Whether to show the active icon.
    pub fn isActive(state: TrayState) bool {
        return state.status.running and state.status.problem == null;
    }

    pub fn toggleLabel(state: TrayState) []const u8 {
        return if (state.status.running) "Pause" else "Start";
    }

    pub fn tooltip(state: *const TrayState) Text {
        const text = if (state.status.problem) |*problem|
            problem.slice()
        else if (state.status.running) "running" else "paused";
        return .print("{s} - {s}", .{ about.name, text });
    }
};

pub fn App(comptime Host: type) type {
    return struct {
        host: *Host,
        settings: Settings,
        status: Status = .{},
        has_tray: bool = true,

        const Self = @This();

        /// Starts the engine too if the settings ask for it.
        pub fn init(host: *Host, settings: Settings) Self {
            if (settings.start_on_launch) host.startEngine();
            return .{ .host = host, .settings = settings };
        }

        pub fn trayState(app: *const Self) TrayState {
            return .{ .mode = app.settings.mode, .status = app.status };
        }

        /// Handles one event. Returns `false` when the program should end.
        pub fn handle(app: *Self, event: Event) bool {
            const host = app.host;
            switch (event) {
                .configure => app.openSettings(),
                .toggle => app.toggle(),
                .set_mode => |mode| {
                    app.settings.mode = mode;
                    host.configureEngine(app.settings);
                    if (host.saveSettings(app.settings)) |problem| {
                        host.notify(Text.print("Cannot save settings: {s}", .{problem.slice()}).slice());
                    }
                },
                .about => host.send(.about, if (host.openWindow(.about))
                    .{ .theme = app.settings.theme }
                else
                    .focus),
                .quit => return false,
                .tray_missing => {
                    app.has_tray = false;
                    host.notify("No system tray found. Closing the settings window will quit the app.");
                    app.openSettings();
                },
                .tray_found => app.has_tray = true,
                .engine => |engine_event| switch (engine_event) {
                    .status => |status| {
                        // Temporary problems, such as a locked screen, only
                        // change the icon.
                        if (status.problem) |*problem| {
                            if (!status.running) host.notify(problem.slice());
                        }
                        host.send(.settings, .{ .status = status });
                        app.status = status;
                    },
                    .acted => |mode| if (app.settings.notify) host.notify(actionText(mode)),
                },
                .window => |message| switch (message) {
                    .toggle => app.toggle(),
                    .save => |form| {
                        const old_theme = app.settings.theme;
                        host.send(.settings, .{ .saved = app.save(form) });
                        if (app.settings.theme != old_theme) {
                            host.send(.about, .{ .theme = app.settings.theme });
                        }
                    },
                },
                .window_closed => |kind| {
                    host.windowClosed(kind);
                    // Without a tray there is no other way to reach the app.
                    return app.has_tray or kind != .settings;
                },
            }
            return true;
        }

        fn toggle(app: *Self) void {
            if (app.status.running) app.host.stopEngine() else app.host.startEngine();
        }

        fn openSettings(app: *Self) void {
            const opened = app.host.openWindow(.settings);
            app.host.send(.settings, if (opened) .{ .init = .{
                .form = .{
                    .settings = app.settings,
                    .launch_at_login = app.host.launchAtLogin(),
                },
                .status = app.status,
            } } else .focus);
        }

        /// Returns an error text on failure.
        fn save(app: *Self, form: ipc.Form) ?Text {
            const settings = form.settings.validated();
            if (app.host.saveSettings(settings)) |problem| return problem;
            app.host.configureEngine(settings);
            app.settings = settings;
            if (form.launch_at_login == app.host.launchAtLogin()) return null;
            return app.host.setLaunchAtLogin(form.launch_at_login);
        }
    };
}

fn actionText(mode: Mode) []const u8 {
    return switch (mode) {
        .mouse => "Mouse moved",
        .keyboard => "Shift key pressed",
        .both => "Mouse moved and Shift key pressed",
        .scroll => "Mouse wheel scrolled",
    };
}

const testing = std.testing;

const FakeHost = struct {
    running: bool = false,
    engine_settings: ?Settings = null,
    saved: ?Settings = null,
    save_error: ?Text = null,
    login: bool = false,
    open: std.EnumSet(WindowKind) = .empty,
    sent_buffer: [8]struct { WindowKind, ToWindow } = undefined,
    sent_count: usize = 0,
    notification: ?Text = null,

    fn app(host: *FakeHost, settings: Settings) App(FakeHost) {
        return .init(host, settings);
    }

    fn sent(host: *const FakeHost, index: usize) ToWindow {
        return host.sent_buffer[index][1];
    }

    fn expectNotification(host: *FakeHost, expected: ?[]const u8) !void {
        defer host.notification = null;
        if (expected) |text| {
            try testing.expectEqualStrings(text, host.notification.?.slice());
        } else try testing.expect(host.notification == null);
    }

    pub fn startEngine(host: *FakeHost) void {
        host.running = true;
    }
    pub fn stopEngine(host: *FakeHost) void {
        host.running = false;
    }
    pub fn configureEngine(host: *FakeHost, settings: Settings) void {
        host.engine_settings = settings;
    }
    pub fn saveSettings(host: *FakeHost, settings: Settings) ?Text {
        if (host.save_error) |problem| return problem;
        host.saved = settings;
        return null;
    }
    pub fn launchAtLogin(host: *FakeHost) bool {
        return host.login;
    }
    pub fn setLaunchAtLogin(host: *FakeHost, enabled: bool) ?Text {
        host.login = enabled;
        return null;
    }
    pub fn openWindow(host: *FakeHost, kind: WindowKind) bool {
        const closed = !host.open.contains(kind);
        host.open.insert(kind);
        return closed;
    }
    pub fn windowClosed(host: *FakeHost, kind: WindowKind) void {
        host.open.remove(kind);
    }
    pub fn send(host: *FakeHost, kind: WindowKind, message: ToWindow) void {
        host.sent_buffer[host.sent_count] = .{ kind, message };
        host.sent_count += 1;
    }
    pub fn notify(host: *FakeHost, text: []const u8) void {
        host.notification = .init(text);
    }
};

fn statusEvent(running: bool, problem: ?[]const u8) Event {
    return .{ .engine = .{ .status = .{
        .running = running,
        .problem = if (problem) |text| .init(text) else null,
    } } };
}

fn saveEvent(settings: Settings, launch_at_login: bool) Event {
    return .{ .window = .{ .save = .{ .settings = settings, .launch_at_login = launch_at_login } } };
}

test "start on launch is respected" {
    var host: FakeHost = .{};
    _ = host.app(.{});
    try testing.expect(host.running);
    var idle_host: FakeHost = .{};
    _ = idle_host.app(.{ .start_on_launch = false });
    try testing.expect(!idle_host.running);
}

test "toggle follows the reported status" {
    var host: FakeHost = .{};
    var app = host.app(.{});
    try testing.expect(app.handle(statusEvent(true, null)));
    try testing.expectEqualStrings("Pause", app.trayState().toggleLabel());
    try testing.expect(app.handle(.toggle));
    try testing.expect(!host.running);
    try testing.expect(app.handle(statusEvent(false, null)));
    try testing.expectEqualStrings("Start", app.trayState().toggleLabel());
    try testing.expect(app.handle(.{ .window = .toggle }));
    try testing.expect(host.running);
}

test "mode from the tray is applied and saved" {
    var host: FakeHost = .{};
    var app = host.app(.{});
    try testing.expect(app.handle(.{ .set_mode = .scroll }));
    try testing.expectEqual(.scroll, app.trayState().mode);
    try testing.expectEqual(.scroll, host.saved.?.mode);
    try testing.expectEqual(.scroll, host.engine_settings.?.mode);
    host.save_error = .init("disk full");
    try testing.expect(app.handle(.{ .set_mode = .both }));
    try host.expectNotification("Cannot save settings: disk full");
}

test "settings window opens once" {
    var host: FakeHost = .{};
    var app = host.app(.{});
    try testing.expect(app.handle(.configure));
    try testing.expect(app.handle(.configure));
    try testing.expect(host.sent(0) == .init);
    try testing.expect(host.sent(1) == .focus);
    try testing.expect(app.handle(.{ .window_closed = .settings }));
    try testing.expect(app.handle(.configure));
    try testing.expect(host.sent(2) == .init);
}

test "about window gets the theme first and opens once" {
    var host: FakeHost = .{};
    var app = host.app(.{ .theme = .light });
    try testing.expect(app.handle(.about));
    try testing.expect(app.handle(.about));
    try testing.expectEqual(.about, host.sent_buffer[0][0]);
    try testing.expectEqual(.light, host.sent(0).theme);
    try testing.expect(host.sent(1) == .focus);
}

test "saved theme reaches the about window only when changed" {
    var host: FakeHost = .{};
    var app = host.app(.{});
    try testing.expect(app.handle(saveEvent(.{}, false)));
    try testing.expectEqual(1, host.sent_count);
    try testing.expect(app.handle(saveEvent(.{ .theme = .light }, false)));
    try testing.expectEqual(.light, host.saved.?.theme);
    try testing.expectEqual(3, host.sent_count);
    try testing.expectEqual(.about, host.sent_buffer[2][0]);
    try testing.expectEqual(.light, host.sent(2).theme);
}

test "save applies everything" {
    var host: FakeHost = .{};
    var app = host.app(.{});
    try testing.expect(app.handle(saveEvent(.{ .pixels = 5, .idle_seconds = 1 }, true)));
    // Values out of range never get through.
    const expected: Settings = .{ .pixels = 5 };
    try testing.expectEqual(expected, host.saved.?);
    try testing.expectEqual(expected, host.engine_settings.?);
    try testing.expect(host.login);
    try testing.expect(host.sent(0).saved == null);
}

test "failed save changes nothing and is reported" {
    var host: FakeHost = .{ .save_error = .init("disk full") };
    var app = host.app(.{});
    try testing.expect(app.handle(saveEvent(.{ .mode = .both, .theme = .dark }, true)));
    try testing.expectEqual(Settings{}, app.settings);
    try testing.expect(host.engine_settings == null);
    try testing.expect(!host.login);
    try testing.expectEqual(1, host.sent_count);
    try testing.expectEqualStrings("disk full", host.sent(0).saved.?.slice());
}

test "action notification is optional" {
    var host: FakeHost = .{};
    var app = host.app(.{});
    const acted: Event = .{ .engine = .{ .acted = .mouse } };
    try testing.expect(app.handle(acted));
    try host.expectNotification(null);
    app.settings.notify = true;
    try testing.expect(app.handle(acted));
    try host.expectNotification("Mouse moved");
}

test "a problem is shown, and announced when it pauses the app" {
    var host: FakeHost = .{};
    var app = host.app(.{});
    try testing.expect(app.handle(statusEvent(true, "no access")));
    try host.expectNotification(null);
    try testing.expect(app.handle(statusEvent(false, "no access")));
    try host.expectNotification("no access");
    try testing.expect(!app.trayState().isActive());
    try testing.expectEqualStrings("Grinkeeper Zig - no access", app.trayState().tooltip().slice());
}

test "closing settings quits only without a tray" {
    var host: FakeHost = .{};
    var app = host.app(.{});
    try testing.expect(app.handle(.{ .window_closed = .settings }));
    try testing.expect(app.handle(.tray_missing));
    try testing.expect(host.open.contains(.settings));
    try testing.expect(app.handle(.{ .window_closed = .about }));
    try testing.expect(!app.handle(.{ .window_closed = .settings }));
    try testing.expect(app.handle(.tray_found));
    try testing.expect(app.handle(.{ .window_closed = .settings }));
    try testing.expect(!app.handle(.quit));
}
