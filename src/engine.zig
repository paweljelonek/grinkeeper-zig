//! Decides when to simulate input. Contains no operating system calls.
//!
//! A backend gives access to the input system of the computer. It has:
//!
//! - `problem: Text` - describes the last returned `BackendError`,
//! - `prepare()` - makes sure input can be simulated, called before every check,
//! - `idleTime()` - milliseconds since the last mouse or keyboard input,
//! - `moveMouse(dx, dy)` - moves the cursor by pixels, staying on screen,
//! - `scroll()` - scrolls down by two notches,
//! - `tapShift()` - presses and releases Shift.
//!
//! A clock has `now()`, which returns milliseconds from any fixed moment.

const std = @import("std");
const Io = std.Io;

const config = @import("config.zig");
const Mode = config.Mode;
const Settings = config.Settings;
const Text = @import("text.zig").Text;

/// Pause before trying again after a temporary problem.
const retry_ms = 5 * std.time.ms_per_s;
/// Longest wait between checks, so a clock that stops during system sleep
/// delays an action only slightly.
const max_wait_ms = 30 * std.time.ms_per_s;

pub const BackendError = error{
    /// May go away without the user pressing Start, so the engine tries again.
    Temporary,
    /// Needs the user to act, so the engine pauses.
    Permanent,
};

pub const SystemClock = struct {
    io: Io,

    pub fn now(clock: SystemClock) u64 {
        return @intCast(Io.Timestamp.now(clock.io, .awake).toMilliseconds());
    }
};

/// Whether the engine is on and what stops it from working.
pub const Status = struct {
    running: bool = false,
    problem: ?Text = null,

    pub fn eql(a: Status, b: Status) bool {
        return a.running == b.running and Text.eqlOptional(a.problem, b.problem);
    }
};

pub const Tick = struct {
    /// The action performed in this tick.
    action: ?Mode = null,
    /// Time until the next tick, or `null` to wait for a command.
    wait_ms: ?u64 = null,
};

pub fn Engine(comptime Backend: type, comptime Clock: type) type {
    return struct {
        backend: *Backend,
        clock: Clock,
        settings: Settings,
        status: Status = .{},
        /// Start of the current idle period at the earliest: the moment of the
        /// last start or action. Not every system counts simulated input.
        baseline: u64,
        direction: usize = 0,

        const Self = @This();

        pub fn init(backend: *Backend, clock: Clock, settings: Settings) Self {
            return .{
                .backend = backend,
                .clock = clock,
                .settings = settings,
                .baseline = clock.now(),
            };
        }

        pub fn configure(engine: *Self, settings: Settings) void {
            engine.settings = settings;
        }

        pub fn start(engine: *Self) void {
            if (engine.status.running) return;
            engine.status = .{ .running = true };
            engine.baseline = engine.clock.now();
        }

        pub fn stop(engine: *Self) void {
            engine.status = .{};
        }

        /// Checks the idle time and acts if it reached the configured interval.
        pub fn tick(engine: *Self) Tick {
            if (!engine.status.running) return .{};
            const result = engine.check() catch |err| {
                const running = err == error.Temporary;
                engine.status = .{ .running = running, .problem = engine.backend.problem };
                return .{ .wait_ms = if (running) retry_ms else null };
            };
            engine.status.problem = null;
            return result;
        }

        fn check(engine: *Self) BackendError!Tick {
            try engine.backend.prepare();
            const interval = @as(u64, engine.settings.idle_seconds) * std.time.ms_per_s;
            const since_baseline = engine.clock.now() -| engine.baseline;
            const idle = @min(try engine.backend.idleTime(), since_baseline);
            if (idle < interval) {
                return .{ .wait_ms = @min(interval - idle, max_wait_ms) };
            }
            try engine.act();
            engine.baseline = engine.clock.now();
            return .{ .action = engine.settings.mode, .wait_ms = @min(interval, max_wait_ms) };
        }

        fn act(engine: *Self) BackendError!void {
            switch (engine.settings.mode) {
                .mouse => try engine.moveMouse(),
                .keyboard => try engine.backend.tapShift(),
                .both => {
                    try engine.moveMouse();
                    try engine.backend.tapShift();
                },
                .scroll => try engine.backend.scroll(),
            }
        }

        fn moveMouse(engine: *Self) BackendError!void {
            const directions = [_][2]i32{ .{ 1, 1 }, .{ -1, 1 }, .{ -1, -1 }, .{ 1, -1 } };

            if (!engine.settings.circular) engine.direction = 0;
            const x, const y = directions[engine.direction];
            const pixels: i32 = @intCast(engine.settings.pixels);
            try engine.backend.moveMouse(x * pixels, y * pixels);
            if (engine.settings.circular) {
                engine.direction = (engine.direction + 1) % directions.len;
            }
        }
    };
}

/// Size of the screen in pixels.
pub const Screen = struct {
    width: i32,
    height: i32,

    /// Picks the target of a cursor movement. If the plain target is off
    /// screen, the movement is mirrored on one axis, then on both.
    pub fn target(screen: Screen, from: [2]i32, by: [2]i32) [2]i32 {
        for ([_][2]i32{ .{ 1, 1 }, .{ -1, 1 }, .{ 1, -1 }, .{ -1, -1 } }) |sign| {
            const x = from[0] +| sign[0] * by[0];
            const y = from[1] +| sign[1] * by[1];
            if (x >= 0 and x < screen.width and y >= 0 and y < screen.height) return .{ x, y };
        }
        return from;
    }
};

const testing = std.testing;

const Call = union(enum) {
    move: [2]i32,
    scroll,
    shift,
};

/// Fake computer: time moves only when a test says so.
const Fake = struct {
    now_ms: u64 = 0,
    last_input: u64 = 0,
    simulated_input_counts: bool = true,
    calls: [16]Call = undefined,
    call_count: usize = 0,
    failure: ?BackendError = null,
    problem: Text = .empty,

    const Clock = struct {
        fake: *const Fake,

        pub fn now(clock: Clock) u64 {
            return clock.fake.now_ms;
        }
    };

    fn engine(fake: *Fake, settings: Settings) Engine(Fake, Clock) {
        return .init(fake, .{ .fake = fake }, settings);
    }

    fn advance(fake: *Fake, seconds: u64) void {
        fake.now_ms += seconds * std.time.ms_per_s;
    }

    fn userInput(fake: *Fake) void {
        fake.last_input = fake.now_ms;
    }

    fn fail(fake: *Fake, failure: BackendError, problem: []const u8) void {
        fake.failure = failure;
        fake.problem = .init(problem);
    }

    fn record(fake: *Fake, call: Call) void {
        fake.calls[fake.call_count] = call;
        fake.call_count += 1;
        if (fake.simulated_input_counts) fake.userInput();
    }

    fn expectCalls(fake: *Fake, expected: []const Call) !void {
        try testing.expectEqualSlices(Call, expected, fake.calls[0..fake.call_count]);
        fake.call_count = 0;
    }

    pub fn prepare(fake: *Fake) BackendError!void {
        if (fake.failure) |failure| return failure;
    }
    pub fn idleTime(fake: *Fake) BackendError!u64 {
        return fake.now_ms - fake.last_input;
    }
    pub fn moveMouse(fake: *Fake, dx: i32, dy: i32) BackendError!void {
        fake.record(.{ .move = .{ dx, dy } });
    }
    pub fn scroll(fake: *Fake) BackendError!void {
        fake.record(.scroll);
    }
    pub fn tapShift(fake: *Fake) BackendError!void {
        fake.record(.shift);
    }
};

fn testSettings(mode: Mode) Settings {
    return .{ .mode = mode, .idle_seconds = 10, .pixels = 3 };
}

test "acts exactly at the interval" {
    var fake: Fake = .{};
    var engine = fake.engine(testSettings(.mouse));
    engine.start();
    fake.advance(9);
    try testing.expectEqual(1000, engine.tick().wait_ms);
    try fake.expectCalls(&.{});
    fake.advance(1);
    try testing.expectEqual(.mouse, engine.tick().action);
    try fake.expectCalls(&.{.{ .move = .{ 3, 3 } }});
}

test "each mode simulates its input" {
    const move: Call = .{ .move = .{ 3, 3 } };
    const cases = [_]struct { Mode, []const Call }{
        .{ .mouse, &.{move} },
        .{ .keyboard, &.{.shift} },
        .{ .both, &.{ move, .shift } },
        .{ .scroll, &.{.scroll} },
    };
    for (cases) |case| {
        var fake: Fake = .{};
        var engine = fake.engine(testSettings(case[0]));
        engine.start();
        fake.advance(10);
        _ = engine.tick();
        try fake.expectCalls(case[1]);
    }
}

test "user input postpones the action" {
    var fake: Fake = .{};
    var engine = fake.engine(testSettings(.mouse));
    engine.start();
    fake.advance(8);
    fake.userInput();
    fake.advance(8);
    try testing.expectEqual(2000, engine.tick().wait_ms);
    try fake.expectCalls(&.{});
}

test "repeats once per interval even if the system ignores simulated input" {
    var fake: Fake = .{ .simulated_input_counts = false };
    var engine = fake.engine(testSettings(.keyboard));
    engine.start();
    fake.advance(10);
    _ = engine.tick();
    _ = engine.tick();
    try fake.expectCalls(&.{.shift});
    fake.advance(10);
    _ = engine.tick();
    try fake.expectCalls(&.{.shift});
}

test "idle time before start does not count" {
    var fake: Fake = .{};
    var engine = fake.engine(testSettings(.scroll));
    fake.advance(100);
    try testing.expectEqual(null, engine.tick().wait_ms);
    engine.start();
    _ = engine.tick();
    try fake.expectCalls(&.{});
    fake.advance(10);
    _ = engine.tick();
    try fake.expectCalls(&.{.scroll});
}

test "repeated start keeps the idle period" {
    var fake: Fake = .{};
    var engine = fake.engine(testSettings(.mouse));
    engine.start();
    fake.advance(9);
    engine.start();
    fake.advance(1);
    try testing.expect(engine.tick().action != null);
}

test "paused engine does nothing" {
    var fake: Fake = .{};
    var engine = fake.engine(testSettings(.mouse));
    engine.start();
    engine.stop();
    fake.advance(100);
    try testing.expectEqual(Tick{}, engine.tick());
    try fake.expectCalls(&.{});
}

test "circular movement returns to the start" {
    var fake: Fake = .{};
    var settings = testSettings(.mouse);
    settings.circular = true;
    var engine = fake.engine(settings);
    engine.start();
    for (0..5) |_| {
        fake.advance(10);
        _ = engine.tick();
    }
    try fake.expectCalls(&.{
        .{ .move = .{ 3, 3 } },
        .{ .move = .{ -3, 3 } },
        .{ .move = .{ -3, -3 } },
        .{ .move = .{ 3, -3 } },
        .{ .move = .{ 3, 3 } },
    });
}

test "new settings apply to the current idle period" {
    var fake: Fake = .{};
    var engine = fake.engine(testSettings(.mouse));
    engine.start();
    fake.advance(6);
    var settings = testSettings(.scroll);
    settings.idle_seconds = 5;
    engine.configure(settings);
    _ = engine.tick();
    try fake.expectCalls(&.{.scroll});
}

test "long waits are split" {
    var fake: Fake = .{};
    var engine = fake.engine(.{});
    engine.start();
    try testing.expectEqual(max_wait_ms, engine.tick().wait_ms);
}

test "temporary problem is retried and cleared" {
    var fake: Fake = .{};
    var engine = fake.engine(testSettings(.mouse));
    engine.start();
    fake.fail(error.Temporary, "no access");
    fake.advance(10);
    try testing.expectEqual(retry_ms, engine.tick().wait_ms);
    try testing.expect(engine.status.running);
    try testing.expectEqualStrings("no access", engine.status.problem.?.slice());
    fake.failure = null;
    try testing.expect(engine.tick().action != null);
    try testing.expect(engine.status.problem == null);
}

test "permanent problem pauses until the next start" {
    var fake: Fake = .{};
    var engine = fake.engine(testSettings(.mouse));
    engine.start();
    fake.fail(error.Permanent, "denied");
    try testing.expectEqual(null, engine.tick().wait_ms);
    try testing.expect(!engine.status.running);
    try testing.expectEqualStrings("denied", engine.status.problem.?.slice());
    fake.failure = null;
    engine.start();
    try testing.expect(engine.status.problem == null);
    try testing.expect(engine.tick().wait_ms != null);
}

test "cursor target stays on screen" {
    const screen: Screen = .{ .width = 100, .height = 50 };
    const by: [2]i32 = .{ 3, 3 };
    try testing.expectEqual([2]i32{ 13, 13 }, screen.target(.{ 10, 10 }, by));
    try testing.expectEqual([2]i32{ 96, 13 }, screen.target(.{ 99, 10 }, by));
    try testing.expectEqual([2]i32{ 13, 46 }, screen.target(.{ 10, 49 }, by));
    try testing.expectEqual([2]i32{ 96, 46 }, screen.target(.{ 99, 49 }, by));
    try testing.expectEqual([2]i32{ 3, 3 }, screen.target(.{ 0, 0 }, .{ -3, -3 }));
    const tiny: Screen = .{ .width = 0, .height = 0 };
    try testing.expectEqual([2]i32{ 5, 5 }, tiny.target(.{ 5, 5 }, by));
}
