//! Windows, each running in its own process.

const std = @import("std");
const Io = std.Io;
const Environ = std.process.Environ;
const dvui = @import("dvui");
const Backend = dvui.backend;
const sdl = Backend.c;

const about = @import("../about.zig");
const icon = @import("../icon.zig");
const ipc = @import("../ipc.zig");
const Mailbox = @import("../mailbox.zig").Mailbox;
const AboutWindow = @import("about.zig").AboutWindow;
const about_window = @import("about.zig");
const SettingsWindow = @import("settings.zig").SettingsWindow;
const settings_window = @import("settings.zig");
const theme = @import("theme.zig");

/// The longest time that a window waits for the color scheme of the desktop.
/// A later answer is still used, but the window opens without it.
const scheme_wait_ms = 200;

const Update = union(enum) {
    message: ipc.ToWindow,
    scheme: theme.Scheme,
};

/// What the threads of a window share. Lives until the process ends.
const Shared = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const Environ.Map,
    updates: Mailbox(Update),
    /// Set when the window can be woken up.
    is_open: std.atomic.Value(bool) = .init(false),

    fn send(shared: *Shared, update: Update) void {
        shared.updates.send(update);
        if (!shared.is_open.load(.acquire)) return;
        var event = std.mem.zeroes(sdl.SDL_Event);
        event.type = sdl.SDL_EVENT_USER;
        _ = sdl.SDL_PushEvent(&event);
    }

    fn detectScheme(shared: *Shared) void {
        const scheme = theme.detect(shared.gpa, shared.io, shared.environ) catch |err| scheme: {
            std.log.warn("cannot read the system theme: {t}", .{err});
            break :scheme theme.default_scheme;
        };
        shared.send(.{ .scheme = scheme });
    }

    fn receiveMessages(shared: *Shared, reader: *Io.Reader) void {
        while (ipc.read(ipc.ToWindow, reader) catch null) |message| {
            shared.send(.{ .message = message });
        }
        // The tray process has ended and there is nothing left to save.
        std.process.exit(0);
    }
};

/// Shows a window until it is closed. The process must exit after that.
pub fn run(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    environ: *Environ.Map,
    kind: ipc.WindowKind,
) !void {
    const stdin = try arena.create(Io.File.Reader);
    stdin.* = Io.File.stdin().readerStreaming(io, try arena.alloc(u8, ipc.max_line));
    const first = try ipc.read(ipc.ToWindow, &stdin.interface) orelse return error.OpenedWithoutTray;

    const shared = try arena.create(Shared);
    shared.* = .{ .gpa = gpa, .io = io, .environ = environ, .updates = .init(gpa, io) };
    const detector = try std.Thread.spawn(.{}, Shared.detectScheme, .{shared});
    detector.detach();
    const scheme: theme.Scheme = if (shared.updates.receive(scheme_wait_ms)) |update|
        update.scheme
    else |_|
        theme.default_scheme;
    const receiver = try std.Thread.spawn(.{}, Shared.receiveMessages, .{ shared, &stdin.interface });
    receiver.detach();

    switch (kind) {
        .settings => {
            if (first != .init) return error.UnexpectedMessage;
            var buffer: [ipc.max_line]u8 = undefined;
            var stdout = Io.File.stdout().writerStreaming(io, &buffer);
            var content: SettingsWindow = .{
                .form = first.init.form,
                .status = first.init.status,
                .scheme = scheme,
                .output = &stdout.interface,
            };
            try show(shared, environ, &content, settings_window.title, settings_window.size);
        },
        .about => {
            if (first != .theme) return error.UnexpectedMessage;
            var content: AboutWindow = .{ .theme = first.theme, .scheme = scheme };
            try show(shared, environ, &content, about_window.title, about_window.size);
        },
    }
}

fn show(shared: *Shared, environ: *Environ.Map, content: anytype, title: [:0]const u8, size: dvui.Size) !void {
    // SDL prefers XWayland on some Wayland desktops.
    if (environ.contains("WAYLAND_DISPLAY")) {
        _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "wayland,x11");
    }
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_APP_ID, about.app_id);
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_APP_NAME, about.name);

    var backend = try Backend.initWindow(.{
        .io = shared.io,
        .environ_map = environ,
        .size = size,
        .min_size = size,
        .vsync = true,
        .org = about.file_name,
        .app = about.file_name,
        .title = title,
        .icon = icon.app_png,
        .persist_window_geometry = false,
    });
    defer backend.deinit();
    _ = sdl.SDL_SetWindowResizable(backend.window, false);
    const center = sdl.SDL_WINDOWPOS_CENTERED;
    _ = sdl.SDL_SetWindowPosition(backend.window, center, center);
    // The app itself decides when to keep the computer awake.
    _ = sdl.SDL_EnableScreenSaver();

    var is_open = true;
    var window = try dvui.Window.init(@src(), shared.gpa, backend.backend(), .{
        .theme = content.currentTheme(),
        .open_flag = &is_open,
    });
    defer window.deinit();
    shared.is_open.store(true, .release);

    var interrupted = false;
    while (is_open) {
        try window.begin(window.beginWait(interrupted));
        try backend.addAllEvents(&window);
        while (shared.updates.poll()) |update| switch (update) {
            .scheme => |scheme| content.setScheme(scheme),
            .message => |message| {
                if (message == .focus) {
                    _ = sdl.SDL_RestoreWindow(backend.window);
                    _ = sdl.SDL_RaiseWindow(backend.window);
                }
                if (!content.handle(message)) is_open = false;
            },
        };
        dvui.themeSet(content.currentTheme());
        if (!content.frame()) is_open = false;
        const end = try window.end(.{});
        interrupted = try backend.waitEventTimeout(if (is_open) window.waitTime(end) else 0);
    }
}
