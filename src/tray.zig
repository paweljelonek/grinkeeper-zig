//! StatusNotifierItem tray icon and its menu over D-Bus. The desktop draws
//! both, so they work the same on X11 and Wayland.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

const about = @import("about.zig");
const app = @import("app.zig");
const Event = app.Event;
const TrayState = app.TrayState;
const Mode = @import("config.zig").Mode;
const dbus = @import("dbus.zig");
const Entry = dbus.Entry;
const Variant = dbus.Variant;
const icon = @import("icon.zig");
const Mailbox = @import("mailbox.zig").Mailbox;

const item_path = "/StatusNotifierItem";
const item_interface = "org.kde.StatusNotifierItem";
const menu_path = "/MenuBar";
const menu_interface = "com.canonical.dbusmenu";
const properties_interface = "org.freedesktop.DBus.Properties";
const watcher: dbus.Target = .{
    .destination = "org.kde.StatusNotifierWatcher",
    .path = "/StatusNotifierWatcher",
    .interface = "org.kde.StatusNotifierWatcher",
};

/// Identifies the items of the menu.
const Item = enum(i32) {
    root = 0,
    configure,
    first_separator,
    toggle,
    modes,
    second_separator,
    about,
    quit,
    mode_mouse,
    mode_keyboard,
    mode_both,
    mode_scroll,

    const top = [_]Item{ .configure, .first_separator, .toggle, .modes, .second_separator, .about, .quit };
    const mode_items = [_]Item{ .mode_mouse, .mode_keyboard, .mode_both, .mode_scroll };

    fn children(item: Item) []const Item {
        return switch (item) {
            .root => &top,
            .modes => &mode_items,
            else => &.{},
        };
    }

    fn mode(item: Item) ?Mode {
        return switch (item) {
            .mode_mouse => .mouse,
            .mode_keyboard => .keyboard,
            .mode_both => .both,
            .mode_scroll => .scroll,
            else => null,
        };
    }

    fn event(item: Item) ?Event {
        if (item.mode()) |chosen| return .{ .set_mode = chosen };
        return switch (item) {
            .configure => .configure,
            .toggle => .toggle,
            .about => .about,
            .quit => .quit,
            else => null,
        };
    }

    fn properties(item: Item, arena: Allocator, state: TrayState) Allocator.Error![]const Entry {
        var entries: std.ArrayList(Entry) = .empty;
        const label: ?[]const u8 = switch (item) {
            .root, .first_separator, .second_separator => null,
            .configure => "Configure...",
            .toggle => state.toggleLabel(),
            .modes => "Mode",
            .about => "About " ++ about.name,
            .quit => "Quit",
            else => item.mode().?.label(),
        };
        if (label) |text| {
            try entries.append(arena, .{ .key = "label", .value = .{ .string = text } });
        } else if (item != .root) {
            try entries.append(arena, .{ .key = "type", .value = .{ .string = "separator" } });
        }
        if (item.children().len > 0) {
            try entries.append(arena, .{ .key = "children-display", .value = .{ .string = "submenu" } });
        }
        if (item.mode()) |own_mode| try entries.appendSlice(arena, &.{
            .{ .key = "toggle-type", .value = .{ .string = "radio" } },
            .{ .key = "toggle-state", .value = .{ .int32 = @intFromBool(own_mode == state.mode) } },
        });
        return entries.items;
    }

    /// Describes the item with `depth` levels below it, or all if negative.
    fn node(item: Item, arena: Allocator, state: TrayState, depth: i32) Allocator.Error!dbus.wire.MenuNode {
        const items = if (depth == 0) &.{} else item.children();
        const nodes = try arena.alloc(Variant, items.len);
        for (items, nodes) |child, *child_node| {
            child_node.* = .{ .node = try child.node(arena, state, depth -| 1) };
        }
        return .{
            .id = @backingInt(item),
            .properties = try item.properties(arena, state),
            .children = nodes,
        };
    }
};

pub const Tray = struct {
    gpa: Allocator,
    io: Io,
    events: *Mailbox(Event),
    connection: dbus.Connection,
    /// Well-known name of this item on the bus.
    name: []const u8,
    active_icon: icon.Image,
    paused_icon: icon.Image,
    /// Counter that wakes the thread after a change of `next`.
    wake: linux.fd_t,
    mutex: Io.Mutex = .init,
    next: TrayState,
    thread: std.Thread = undefined,

    // Used only by the thread:
    shown: TrayState,
    revision: u32 = 1,

    /// Starts the thread that serves the icon. The tray must not move after
    /// that. Returns `false` if the desktop has no tray yet; the icon appears
    /// as soon as there is one, and `Event.tray_found` reports it.
    pub fn start(
        tray: *Tray,
        gpa: Allocator,
        io: Io,
        environ: *const Environ.Map,
        events: *Mailbox(Event),
        state: TrayState,
    ) !bool {
        const active_icon = try icon.tray(gpa, true);
        errdefer active_icon.deinit(gpa);
        active_icon.toArgb();
        const paused_icon = try icon.tray(gpa, false);
        errdefer paused_icon.deinit(gpa);
        paused_icon.toArgb();

        const wake = linux.eventfd(0, linux.EFD.CLOEXEC);
        if (linux.errno(wake) != .SUCCESS) return error.NoEventCounter;
        errdefer _ = linux.close(@intCast(wake));

        const name = try std.fmt.allocPrint(gpa, "org.kde.StatusNotifierItem-{d}-1", .{linux.getpid()});
        errdefer gpa.free(name);
        tray.* = .{
            .gpa = gpa,
            .io = io,
            .events = events,
            .connection = try .open(gpa, io, environ),
            .name = name,
            .active_icon = active_icon,
            .paused_icon = paused_icon,
            .wake = @intCast(wake),
            .next = state,
            .shown = state,
        };
        const connection = &tray.connection;
        errdefer connection.close();
        try connection.requestName(name);
        try connection.addMatch("type='signal',sender='org.freedesktop.DBus',member='NameOwnerChanged'," ++
            "arg0='" ++ watcher.destination ++ "'");
        try connection.addMatch("type='signal',sender='" ++ watcher.destination ++ "'," ++
            "member='StatusNotifierHostRegistered'");
        const visible = try tray.register();
        tray.thread = try std.Thread.spawn(.{}, run, .{tray});
        tray.thread.setName(io, "tray") catch {};
        return visible;
    }

    /// Ends the thread and frees everything.
    pub fn stop(tray: *Tray) void {
        tray.connection.socket.shutdown();
        tray.thread.join();
        tray.connection.close();
        tray.gpa.free(tray.name);
        tray.active_icon.deinit(tray.gpa);
        tray.paused_icon.deinit(tray.gpa);
        _ = linux.close(tray.wake);
    }

    pub fn update(tray: *Tray, state: TrayState) void {
        {
            tray.mutex.lockUncancelable(tray.io);
            defer tray.mutex.unlock(tray.io);
            tray.next = state;
        }
        const one: u64 = 1;
        _ = linux.write(tray.wake, std.mem.asBytes(&one), @sizeOf(u64));
    }

    /// Returns `false` if there is no tray now.
    fn register(tray: *Tray) dbus.Connection.ReceiveError!bool {
        const connection = &tray.connection;
        connection.callVoid(watcher, "RegisterStatusNotifierItem", .{tray.name}) catch |err| switch (err) {
            error.Remote => return false,
            else => |other| return other,
        };
        var reply = connection.call(.{
            .destination = watcher.destination,
            .path = watcher.path,
            .interface = properties_interface,
        }, "Get", .{ watcher.interface, "IsStatusNotifierHostRegistered" }, dbus.default_timeout_ms) catch |err| switch (err) {
            error.Remote => return false,
            else => |other| return other,
        };
        defer reply.deinit();
        return switch ((try reply.read(struct { Variant }))[0]) {
            .boolean => |has_host| has_host,
            else => false,
        };
    }

    fn run(tray: *Tray) void {
        tray.serve() catch |err| switch (err) {
            // The program or the desktop session is ending.
            error.ConnectionLost => {},
            else => std.log.err("the tray icon has stopped: {t}", .{err}),
        };
    }

    fn serve(tray: *Tray) !void {
        const connection = &tray.connection;
        while (true) {
            // Calls may have come while waiting for a reply.
            while (connection.inbox.popFront()) |message| try tray.handle(message);
            var fds = [_]linux.pollfd{
                .{ .fd = connection.socket.fd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = tray.wake, .events = linux.POLL.IN, .revents = 0 },
            };
            const result = linux.poll(&fds, fds.len, -1);
            switch (linux.errno(result)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.ConnectionLost,
            }
            if (fds[1].revents != 0) try tray.showNext();
            if (fds[0].revents != 0) try tray.handle(try connection.receive(null));
        }
    }

    fn showNext(tray: *Tray) !void {
        var count: u64 = undefined;
        _ = linux.read(tray.wake, std.mem.asBytes(&count), @sizeOf(u64));
        const state = state: {
            tray.mutex.lockUncancelable(tray.io);
            defer tray.mutex.unlock(tray.io);
            break :state tray.next;
        };
        if (state.eql(tray.shown)) return;
        tray.shown = state;
        tray.revision += 1;
        const connection = &tray.connection;
        const root: i32 = @backingInt(Item.root);
        try connection.emit(item_path, item_interface, "NewIcon", .{});
        try connection.emit(item_path, item_interface, "NewToolTip", .{});
        try connection.emit(menu_path, menu_interface, "LayoutUpdated", .{ tray.revision, root });
    }

    /// Handles and frees a message.
    fn handle(tray: *Tray, received: dbus.Message) !void {
        var message = received;
        defer message.deinit();
        const connection = &tray.connection;
        switch (message.kind) {
            .signal => if (message.isSignal("org.freedesktop.DBus", "NameOwnerChanged")) {
                const change = message.read(struct { []const u8, []const u8, []const u8 }) catch return;
                const new_owner = change[2];
                if (new_owner.len > 0 and try tray.register()) tray.events.send(.tray_found);
            } else if (message.isSignal(watcher.interface, "StatusNotifierHostRegistered")) {
                tray.events.send(.tray_found);
            },
            .method_call => tray.answer(&message) catch |err| switch (err) {
                error.InvalidMessage => try connection.respondError(
                    &message,
                    "org.freedesktop.DBus.Error.InvalidArgs",
                    "Invalid arguments",
                ),
                error.UnknownMethod => try connection.respondError(
                    &message,
                    "org.freedesktop.DBus.Error.UnknownMethod",
                    "Unknown method or property",
                ),
                else => |other| return other,
            },
            else => {},
        }
    }

    fn answer(tray: *Tray, message: *dbus.Message) !void {
        const connection = &tray.connection;
        const interface = message.interface;
        if (std.mem.eql(u8, interface, properties_interface)) {
            return tray.answerProperties(message);
        }
        if (std.mem.eql(u8, interface, "org.freedesktop.DBus.Peer") and isMethod(message, "Ping")) {
            return connection.respond(message, .{});
        }
        if (std.mem.eql(u8, interface, "org.freedesktop.DBus.Introspectable") and isMethod(message, "Introspect")) {
            return connection.respond(message, .{introspection(message.path)});
        }
        if (std.mem.eql(u8, message.path, item_path)) return tray.answerItem(message);
        if (std.mem.eql(u8, message.path, menu_path)) return tray.answerMenu(message);
        return error.UnknownMethod;
    }

    fn answerItem(tray: *Tray, message: *dbus.Message) !void {
        if (isMethod(message, "Activate")) {
            tray.events.send(.configure);
        } else if (!isMethod(message, "SecondaryActivate") and
            !isMethod(message, "ContextMenu") and
            !isMethod(message, "Scroll")) return error.UnknownMethod;
        return tray.connection.respond(message, .{});
    }

    fn answerMenu(tray: *Tray, message: *dbus.Message) !void {
        const connection = &tray.connection;
        const arena = message.arena.allocator();
        if (isMethod(message, "GetLayout")) {
            const parent, const depth, _ = try message.read(struct { i32, i32, []const []const u8 });
            const item = std.enums.fromInt(Item, parent) orelse return error.InvalidMessage;
            return connection.respond(message, .{ tray.revision, try item.node(arena, tray.shown, depth) });
        }
        if (isMethod(message, "GetGroupProperties")) {
            const ids = (try message.read(struct { []const i32 }))[0];
            const Group = struct { i32, []const Entry };
            var groups: std.ArrayList(Group) = .empty;
            // No IDs means all of them.
            for (std.enums.values(Item)) |item| {
                const id = @backingInt(item);
                if (ids.len > 0 and std.mem.findScalar(i32, ids, id) == null) continue;
                try groups.append(arena, .{ id, try item.properties(arena, tray.shown) });
            }
            return connection.respond(message, .{@as([]const Group, groups.items)});
        }
        if (isMethod(message, "GetProperty")) {
            const id, const name = try message.read(struct { i32, []const u8 });
            const item = std.enums.fromInt(Item, id) orelse return error.InvalidMessage;
            const value = Variant.find(try item.properties(arena, tray.shown), name) orelse return error.InvalidMessage;
            return connection.respond(message, .{value});
        }
        if (isMethod(message, "Event")) {
            const id, const kind = try message.read(struct { i32, []const u8 });
            tray.menuEvent(id, kind);
            return connection.respond(message, .{});
        }
        if (isMethod(message, "EventGroup")) {
            const events = (try message.read(struct { []const struct { i32, []const u8, Variant, u32 } }))[0];
            for (events) |event| tray.menuEvent(event[0], event[1]);
            return connection.respond(message, .{@as([]const i32, &.{})});
        }
        if (isMethod(message, "AboutToShow")) {
            const needs_update = false;
            return connection.respond(message, .{needs_update});
        }
        if (isMethod(message, "AboutToShowGroup")) {
            const none: []const i32 = &.{};
            return connection.respond(message, .{ none, none });
        }
        return error.UnknownMethod;
    }

    fn menuEvent(tray: *Tray, id: i32, kind: []const u8) void {
        if (!std.mem.eql(u8, kind, "clicked")) return;
        const item = std.enums.fromInt(Item, id) orelse return;
        if (item.event()) |event| tray.events.send(event);
    }

    fn answerProperties(tray: *Tray, message: *dbus.Message) !void {
        const arena = message.arena.allocator();
        const interface = (try message.read(struct { []const u8 }))[0];
        const properties = if (std.mem.eql(u8, interface, item_interface))
            try tray.itemProperties(arena)
        else if (std.mem.eql(u8, interface, menu_interface))
            menu_properties
        else
            return error.UnknownMethod;
        if (isMethod(message, "GetAll")) return tray.connection.respond(message, .{properties});
        if (isMethod(message, "Get")) {
            const name = (try message.read(struct { []const u8, []const u8 }))[1];
            const value = Variant.find(properties, name) orelse return error.UnknownMethod;
            return tray.connection.respond(message, .{value});
        }
        return error.UnknownMethod;
    }

    fn itemProperties(tray: *Tray, arena: Allocator) ![]const Entry {
        const image = if (tray.shown.isActive()) tray.active_icon else tray.paused_icon;
        const pixmaps = try arena.dupe(dbus.wire.Pixmap, &.{.{
            .width = @intCast(image.width),
            .height = @intCast(image.height),
            .bytes = .{ .data = image.rgba },
        }});
        const tooltip = tray.shown.tooltip();
        const no_pixmaps: []const dbus.wire.Pixmap = &.{};
        return arena.dupe(Entry, &.{
            .{ .key = "Category", .value = .{ .string = "ApplicationStatus" } },
            .{ .key = "Id", .value = .{ .string = about.file_name } },
            .{ .key = "Title", .value = .{ .string = about.name } },
            .{ .key = "Status", .value = .{ .string = "Active" } },
            .{ .key = "WindowId", .value = .{ .int32 = 0 } },
            .{ .key = "IconName", .value = .{ .string = "" } },
            .{ .key = "IconThemePath", .value = .{ .string = "" } },
            .{ .key = "IconPixmap", .value = .{ .pixmaps = pixmaps } },
            .{ .key = "OverlayIconName", .value = .{ .string = "" } },
            .{ .key = "OverlayIconPixmap", .value = .{ .pixmaps = no_pixmaps } },
            .{ .key = "AttentionIconName", .value = .{ .string = "" } },
            .{ .key = "AttentionIconPixmap", .value = .{ .pixmaps = no_pixmaps } },
            .{ .key = "AttentionMovieName", .value = .{ .string = "" } },
            .{ .key = "ToolTip", .value = .{ .tooltip = .{
                .icon_name = "",
                .icon = no_pixmaps,
                .title = try arena.dupe(u8, tooltip.slice()),
                .description = "",
            } } },
            .{ .key = "ItemIsMenu", .value = .{ .boolean = false } },
            .{ .key = "Menu", .value = .{ .path = .{ .text = menu_path } } },
        });
    }

    const menu_properties: []const Entry = &.{
        .{ .key = "Version", .value = .{ .uint32 = 3 } },
        .{ .key = "TextDirection", .value = .{ .string = "ltr" } },
        .{ .key = "Status", .value = .{ .string = "normal" } },
        .{ .key = "IconThemePath", .value = .{ .strings = &.{} } },
    };
};

fn isMethod(message: *const dbus.Message, name: []const u8) bool {
    return std.mem.eql(u8, message.member, name);
}

/// Names the objects and their interfaces for debugging tools.
fn introspection(path: []const u8) []const u8 {
    if (std.mem.eql(u8, path, item_path)) return "<node><interface name=\"" ++ item_interface ++ "\"/></node>";
    if (std.mem.eql(u8, path, menu_path)) return "<node><interface name=\"" ++ menu_interface ++ "\"/></node>";
    return "<node><node name=\"StatusNotifierItem\"/><node name=\"MenuBar\"/></node>";
}

const testing = std.testing;

fn testCall(client: *dbus.Connection, tray: *const Tray, path: []const u8, interface: []const u8, member: []const u8, args: anytype) !dbus.Message {
    return client.call(.{ .destination = tray.name, .path = path, .interface = interface }, member, args, 5000);
}

test "tray serves its icon and menu, and reports clicks" {
    var client = try dbus.openForTest();
    defer client.close();
    // Do not show an icon in the tray of the real desktop.
    if (try client.hasOwner(watcher.destination)) return error.SkipZigTest;
    var environ = try testing.environ.createMap(testing.allocator);
    defer environ.deinit();
    var events: Mailbox(Event) = .init(testing.allocator, testing.io);
    defer events.deinit();
    const state: TrayState = .{ .mode = .both, .status = .{} };
    var tray: Tray = undefined;
    try testing.expect(!try tray.start(testing.allocator, testing.io, &environ, &events, state));
    defer tray.stop();
    const root: i32 = 0;
    const no_names: []const []const u8 = &.{};

    var all = try testCall(&client, &tray, item_path, properties_interface, "GetAll", .{item_interface});
    defer all.deinit();
    const properties = (try all.read(struct { []const Entry }))[0];
    try testing.expectEqualStrings(about.name, Variant.find(properties, "Title").?.string);
    try testing.expectEqualStrings(menu_path, Variant.find(properties, "Menu").?.path.text);

    const Layout = struct { u32, struct { i32, []const Entry, []const Variant } };
    var layout = try testCall(&client, &tray, menu_path, menu_interface, "GetLayout", .{ root, @as(i32, -1), no_names });
    defer layout.deinit();
    try testing.expectEqual(Item.top.len, (try layout.read(Layout))[1][2].len);

    const Groups = struct { []const struct { i32, []const Entry } };
    const ids: []const i32 = &.{ @backingInt(Item.toggle), @backingInt(Item.mode_both), @backingInt(Item.mode_mouse) };
    var groups = try testCall(&client, &tray, menu_path, menu_interface, "GetGroupProperties", .{ ids, no_names });
    defer groups.deinit();
    const items = (try groups.read(Groups))[0];
    try testing.expectEqualStrings("Start", Variant.find(items[0][1], "label").?.string);
    try testing.expectEqual(0, Variant.find(items[1][1], "toggle-state").?.int32);
    try testing.expectEqual(1, Variant.find(items[2][1], "toggle-state").?.int32);

    const click = struct {
        fn click(connection: *dbus.Connection, target: *const Tray, item: Item) !void {
            const data: Variant = .{ .int32 = 0 };
            var reply = try testCall(connection, target, menu_path, menu_interface, "Event", .{ @as(i32, @backingInt(item)), "clicked", data, @as(u32, 0) });
            reply.deinit();
        }
    }.click;
    try click(&client, &tray, .mode_scroll);
    try testing.expectEqual(.scroll, (try events.receive(1000)).set_mode);
    try click(&client, &tray, .first_separator);
    try click(&client, &tray, .quit);
    try testing.expect(try events.receive(1000) == .quit);
    var activated = try testCall(&client, &tray, item_path, item_interface, "Activate", .{ @as(i32, 0), @as(i32, 0) });
    activated.deinit();
    try testing.expect(try events.receive(1000) == .configure);
    try testing.expectError(error.Remote, testCall(&client, &tray, menu_path, menu_interface, "Explode", .{}));

    // A change of the state reaches the desktop.
    try client.addMatch("type='signal',interface='" ++ menu_interface ++ "'");
    tray.update(.{ .mode = .both, .status = .{ .running = true } });
    while (true) {
        var signal = try client.receive(5000);
        defer signal.deinit();
        if (signal.isSignal(menu_interface, "LayoutUpdated")) break;
    }
    const toggle_id: i32 = @backingInt(Item.toggle);
    var label = try testCall(&client, &tray, menu_path, menu_interface, "GetProperty", .{ toggle_id, "label" });
    defer label.deinit();
    try testing.expectEqualStrings("Pause", (try label.read(struct { Variant }))[0].string);

    // The icon is registered as soon as a tray appears.
    try client.requestName(watcher.destination);
    while (true) {
        var request = try client.receive(5000);
        defer request.deinit();
        if (request.kind != .method_call) continue;
        if (isMethod(&request, "RegisterStatusNotifierItem")) {
            try testing.expectEqualStrings(tray.name, (try request.read(struct { []const u8 }))[0]);
            try client.respond(&request, .{});
        } else {
            const has_host: Variant = .{ .boolean = true };
            try client.respond(&request, .{has_host});
            break;
        }
    }
    try testing.expect(try events.receive(5000) == .tray_found);
}
