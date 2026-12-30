//! Simulates real input, so these tests are not a part of `zig build test`:
//! they move the cursor of the current desktop. Run `zig build test-input`.

const std = @import("std");
const testing = std.testing;

const LinuxBackend = @import("backend/linux.zig").LinuxBackend;
const X11Backend = @import("backend/x11.zig").X11Backend;
const BackendError = @import("engine.zig").BackendError;
const SystemClock = @import("engine.zig").SystemClock;
const Text = @import("text.zig").Text;

const limit_ms = 1500;

fn waitForIdle(backend: *LinuxBackend, idle: bool) !void {
    const clock: SystemClock = .{ .io = testing.io };
    const deadline = clock.now() + 10 * std.time.ms_per_s;
    while ((try backend.idleTime() >= limit_ms) != idle) {
        if (clock.now() > deadline) return error.Timeout;
        try testing.io.sleep(.fromMilliseconds(50), .awake);
    }
}

fn moveMouse(backend: *LinuxBackend) BackendError!void {
    return backend.moveMouse(3, 3);
}

test "every kind of input resets the idle time" {
    var environ = try testing.environ.createMap(testing.allocator);
    defer environ.deinit();
    var backend: LinuxBackend = .init(testing.allocator, testing.io, &environ, ".zig-cache/portal-token");
    defer backend.deinit();
    errdefer std.debug.print("problem: {s}\n", .{backend.problem.slice()});
    try backend.prepare();
    for ([_]*const fn (*LinuxBackend) BackendError!void{
        moveMouse,
        LinuxBackend.scroll,
        LinuxBackend.tapShift,
    }) |action| {
        try waitForIdle(&backend, true);
        try action(&backend);
        try waitForIdle(&backend, false);
    }
}

test "X11 cursor moves exactly and stays on screen" {
    var environ = try testing.environ.createMap(testing.allocator);
    defer environ.deinit();
    if (environ.contains("WAYLAND_DISPLAY")) return error.SkipZigTest;
    var problem: Text = .empty;
    errdefer std.debug.print("problem: {s}\n", .{problem.slice()});
    var backend: X11Backend = try .connect(testing.allocator, testing.io, &environ, &problem);
    defer backend.deinit();

    try backend.moveMouse(-1, -1);
    const x, const y = try backend.cursor();
    try backend.moveMouse(7, 7);
    try testing.expectEqual([2]i32{ x + 7, y + 7 }, try backend.cursor());

    // Reaches the corner and turns back instead of getting stuck.
    var previous = try backend.cursor();
    for (0..100) |_| {
        try backend.moveMouse(100, 100);
        const current = try backend.cursor();
        try testing.expect(!std.meta.eql(current, previous));
        previous = current;
    }
}
