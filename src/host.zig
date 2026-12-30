//! Connects the app logic to the real system and runs the main loop.

const std = @import("std");
const Io = std.Io;
const Environ = std.process.Environ;

const app_module = @import("app.zig");
const App = app_module.App;
const Event = app_module.Event;
const Autostart = @import("autostart.zig").Autostart;
const LinuxBackend = @import("backend/linux.zig").LinuxBackend;
const Settings = @import("config.zig").Settings;
const SystemClock = @import("engine.zig").SystemClock;
const ipc = @import("ipc.zig");
const Mailbox = @import("mailbox.zig").Mailbox;
const notification = @import("notification.zig");
const Paths = @import("paths.zig").Paths;
const runner_module = @import("runner.zig");
const Text = @import("text.zig").Text;
const Tray = @import("tray.zig").Tray;

/// Time for the desktop to finish loading after login.
const tray_grace_ms = 15_000;

const SystemHost = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const Environ.Map,
    paths: Paths,
    program: []const u8,
    autostart: Autostart,
    events: Mailbox(Event),
    backend: LinuxBackend,
    runner: runner_module.Runner,
    /// Pipes to the open windows.
    windows: std.EnumArray(ipc.WindowKind, ?Io.File) = .initFill(null),

    pub fn startEngine(host: *SystemHost) void {
        host.runner.start();
    }

    pub fn stopEngine(host: *SystemHost) void {
        host.runner.stop();
    }

    pub fn configureEngine(host: *SystemHost, settings: Settings) void {
        host.runner.configure(settings);
    }

    /// Called on the engine thread.
    pub fn engineEvent(host: *SystemHost, event: runner_module.EngineEvent) void {
        host.events.send(.{ .engine = event });
    }

    pub fn saveSettings(host: *SystemHost, settings: Settings) ?Text {
        settings.save(host.io, host.paths.config) catch |err| return .print("{t}", .{err});
        return null;
    }

    pub fn launchAtLogin(host: *SystemHost) bool {
        return host.autostart.isEnabled(host.io);
    }

    pub fn setLaunchAtLogin(host: *SystemHost, enabled: bool) ?Text {
        host.autostart.setEnabled(host.io, enabled) catch |err|
            return .print("Cannot change launch at login: {t}", .{err});
        return null;
    }

    pub fn openWindow(host: *SystemHost, kind: ipc.WindowKind) bool {
        if (host.windows.get(kind) != null) return false;
        if (host.spawnWindow(kind)) |stdin| {
            host.windows.set(kind, stdin);
        } else |err| {
            host.notify(Text.print("Cannot open the window: {t}", .{err}).slice());
        }
        return true;
    }

    fn spawnWindow(host: *SystemHost, kind: ipc.WindowKind) !Io.File {
        var child = try std.process.spawn(host.io, .{
            .argv = &.{ host.program, "--window", @tagName(kind) },
            .stdin = .pipe,
            .stdout = .pipe,
        });
        errdefer child.kill(host.io);
        const thread = try std.Thread.spawn(.{}, followWindow, .{ host, kind, child });
        thread.detach();
        return child.stdin.?;
    }

    /// Forwards messages until the window closes.
    fn followWindow(host: *SystemHost, kind: ipc.WindowKind, spawned: std.process.Child) void {
        var child = spawned;
        // The main thread closes this pipe.
        child.stdin = null;
        var buffer: [ipc.max_line]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(host.io, &buffer);
        while (ipc.read(ipc.FromWindow, &reader.interface)) |message| {
            host.events.send(.{ .window = message orelse break });
        } else |err| {
            std.log.err("bad message from the {t} window: {t}", .{ kind, err });
            child.kill(host.io);
        }
        if (child.id != null) _ = child.wait(host.io) catch |err| {
            std.log.err("cannot wait for the {t} window: {t}", .{ kind, err });
        };
        host.events.send(.{ .window_closed = kind });
    }

    pub fn windowClosed(host: *SystemHost, kind: ipc.WindowKind) void {
        if (host.windows.get(kind)) |stdin| stdin.close(host.io);
        host.windows.set(kind, null);
    }

    pub fn send(host: *SystemHost, kind: ipc.WindowKind, message: ipc.ToWindow) void {
        const stdin = host.windows.get(kind) orelse return;
        var buffer: [ipc.max_line]u8 = undefined;
        var writer = stdin.writerStreaming(host.io, &buffer);
        ipc.write(&writer.interface, message) catch |err| {
            // The window is closing; its thread reports that.
            std.log.err("cannot reach the {t} window: {t}", .{ kind, err });
        };
    }

    pub fn notify(host: *SystemHost, text: []const u8) void {
        notification.show(host.gpa, host.io, host.environ, text);
    }
};

/// Runs until the user quits. After that the process must exit, because some
/// threads may still wait for the desktop.
pub fn run(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    environ: *const Environ.Map,
    paths: Paths,
) !void {
    const settings: Settings = .load(gpa, io, paths.config);
    const program = try std.process.executablePathAlloc(io, arena);
    const host = try arena.create(SystemHost);
    host.* = .{
        .gpa = gpa,
        .io = io,
        .environ = environ,
        .paths = paths,
        .program = program,
        .autostart = try .init(arena, paths.autostart, program),
        .events = .init(gpa, io),
        .backend = .init(gpa, io, environ, paths.portal_token),
        .runner = undefined,
    };
    const clock: SystemClock = .{ .io = io };
    try host.runner.spawn(gpa, io, &host.backend, clock, settings, host);

    var app: App(SystemHost) = .init(host, settings);
    var shown = app.trayState();
    const tray = try arena.create(Tray);
    var has_icon = true;
    var tray_deadline: ?u64 = null;
    if (tray.start(gpa, io, environ, &host.events, shown)) |visible| {
        if (!visible) tray_deadline = clock.now() + tray_grace_ms;
    } else |err| {
        std.log.err("cannot create the tray icon: {t}", .{err});
        has_icon = false;
        tray_deadline = clock.now();
    }

    while (true) {
        const timeout_ms = if (tray_deadline) |deadline| deadline -| clock.now() else null;
        const event = host.events.receive(timeout_ms) catch |err| switch (err) {
            error.Timeout => Event.tray_missing,
            error.Closed => return,
        };
        if (event == .tray_missing or event == .tray_found) tray_deadline = null;
        if (!app.handle(event)) return;
        const state = app.trayState();
        if (!state.eql(shown)) {
            shown = state;
            if (has_icon) tray.update(state);
        }
    }
}
