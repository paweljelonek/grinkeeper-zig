//! Runs the engine on its own thread.

const std = @import("std");
const Io = std.Io;

const config = @import("config.zig");
const engine_module = @import("engine.zig");
const Engine = engine_module.Engine;
const Status = engine_module.Status;
const Mailbox = @import("mailbox.zig").Mailbox;

pub const EngineEvent = union(enum) {
    status: Status,
    acted: config.Mode,
};

const Command = union(enum) {
    start,
    stop,
    configure: config.Settings,
};

/// Controls the engine thread.
pub const Runner = struct {
    commands: Mailbox(Command),
    thread: std.Thread,

    /// Only the new thread uses the backend. The runner must not move.
    ///
    /// `listener` needs a method `engineEvent(EngineEvent)`, called on the
    /// engine thread.
    pub fn spawn(
        runner: *Runner,
        gpa: std.mem.Allocator,
        io: Io,
        backend: anytype,
        clock: anytype,
        settings: config.Settings,
        listener: anytype,
    ) !void {
        runner.commands = .init(gpa, io);
        const engine: Engine(@TypeOf(backend.*), @TypeOf(clock)) = .init(backend, clock, settings);
        runner.thread = try std.Thread.spawn(.{}, run, .{ engine, &runner.commands, listener });
        runner.thread.setName(io, "engine") catch {};
    }

    /// Ends the thread and waits for it.
    pub fn join(runner: *Runner) void {
        runner.commands.close();
        runner.thread.join();
        runner.commands.deinit();
    }

    pub fn start(runner: *Runner) void {
        runner.commands.send(.start);
    }

    pub fn stop(runner: *Runner) void {
        runner.commands.send(.stop);
    }

    pub fn configure(runner: *Runner, settings: config.Settings) void {
        runner.commands.send(.{ .configure = settings });
    }
};

fn run(initial: anytype, commands: *Mailbox(Command), listener: anytype) void {
    var engine = initial;
    var reported: Status = .{};
    var wait_ms: ?u64 = null;
    while (true) {
        if (commands.receive(wait_ms)) |command| switch (command) {
            .start => engine.start(),
            .stop => engine.stop(),
            .configure => |settings| engine.configure(settings),
        } else |err| switch (err) {
            error.Timeout => {},
            error.Closed => return,
        }
        // The tick may wait for the user to answer a permission dialog.
        report(engine.status, &reported, listener);
        const tick = engine.tick();
        report(engine.status, &reported, listener);
        if (tick.action) |mode| listener.engineEvent(.{ .acted = mode });
        wait_ms = tick.wait_ms;
    }
}

fn report(status: Status, reported: *Status, listener: anytype) void {
    if (status.eql(reported.*)) return;
    reported.* = status;
    listener.engineEvent(.{ .status = status });
}

test "reports each status change once and ends when joined" {
    const testing = std.testing;
    const Text = @import("text.zig").Text;
    const BackendError = engine_module.BackendError;

    const AlwaysReady = struct {
        problem: Text = .empty,

        pub fn prepare(_: *@This()) BackendError!void {}
        pub fn idleTime(_: *@This()) BackendError!u64 {
            return 0;
        }
        pub fn moveMouse(_: *@This(), _: i32, _: i32) BackendError!void {}
        pub fn scroll(_: *@This()) BackendError!void {}
        pub fn tapShift(_: *@This()) BackendError!void {}
    };
    const Listener = struct {
        events: std.ArrayList(EngineEvent) = .empty,

        pub fn engineEvent(listener: *@This(), event: EngineEvent) void {
            listener.events.append(testing.allocator, event) catch @panic("out of memory");
        }
    };

    var backend: AlwaysReady = .{};
    var listener: Listener = .{};
    defer listener.events.deinit(testing.allocator);
    const clock: engine_module.SystemClock = .{ .io = testing.io };
    var runner: Runner = undefined;
    try runner.spawn(testing.allocator, testing.io, &backend, clock, .{}, &listener);
    runner.start();
    runner.start();
    runner.configure(.{});
    runner.stop();
    runner.join();

    try testing.expectEqual(2, listener.events.items.len);
    try testing.expect(listener.events.items[0].status.eql(.{ .running = true }));
    try testing.expect(listener.events.items[1].status.eql(.{}));
}
