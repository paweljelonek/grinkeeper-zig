//! Collects the tests of every module.

test {
    _ = @import("about.zig");
    _ = @import("app.zig");
    _ = @import("autostart.zig");
    _ = @import("backend/linux.zig");
    _ = @import("backend/portal.zig");
    _ = @import("backend/wayland.zig");
    _ = @import("backend/x11.zig");
    _ = @import("config.zig");
    _ = @import("dbus.zig");
    _ = @import("dbus/wire.zig");
    _ = @import("engine.zig");
    _ = @import("icon.zig");
    _ = @import("instance.zig");
    _ = @import("ipc.zig");
    _ = @import("mailbox.zig");
    _ = @import("notification.zig");
    _ = @import("paths.zig");
    _ = @import("runner.zig");
    _ = @import("socket.zig");
    _ = @import("text.zig");
    _ = @import("tray.zig");
    _ = @import("ui/about.zig");
    _ = @import("ui/settings.zig");
    _ = @import("ui/theme.zig");
}
