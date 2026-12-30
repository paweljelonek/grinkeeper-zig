//! Picks the implementation for the current session.

const std = @import("std");
const Io = std.Io;
const Environ = std.process.Environ;

const BackendError = @import("../engine.zig").BackendError;
const Text = @import("../text.zig").Text;
const X11Backend = @import("x11.zig").X11Backend;

/// Connects to the session when first needed, and again after a failure.
pub const LinuxBackend = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ: *const Environ.Map,
    session: ?Session = null,
    problem: Text = .empty,

    const Session = union(enum) {
        x11: X11Backend,
    };

    pub fn init(gpa: std.mem.Allocator, io: Io, environ: *const Environ.Map) LinuxBackend {
        return .{ .gpa = gpa, .io = io, .environ = environ };
    }

    pub fn deinit(backend: *LinuxBackend) void {
        if (backend.session) |*session| switch (session.*) {
            inline else => |*inner| inner.deinit(),
        };
        backend.session = null;
    }

    fn connect(backend: *LinuxBackend) BackendError!Session {
        if (backend.isSet("DISPLAY")) {
            return .{ .x11 = try .connect(backend.gpa, backend.io, backend.environ, &backend.problem) };
        }
        backend.problem = .init("No X11 session found");
        return error.Permanent;
    }

    fn isSet(backend: *const LinuxBackend, name: []const u8) bool {
        const value = backend.environ.get(name) orelse return false;
        return value.len > 0;
    }

    fn call(
        backend: *LinuxBackend,
        comptime T: type,
        comptime method: []const u8,
        args: anytype,
    ) BackendError!T {
        if (backend.session == null) backend.session = try backend.connect();
        switch (backend.session.?) {
            inline else => |*session| {
                return @call(.auto, @field(@TypeOf(session.*), method), .{session} ++ args) catch |err| {
                    backend.problem = session.problem;
                    backend.deinit();
                    return err;
                };
            },
        }
    }

    pub fn prepare(backend: *LinuxBackend) BackendError!void {
        return backend.call(void, "prepare", .{});
    }
    pub fn idleTime(backend: *LinuxBackend) BackendError!u64 {
        return backend.call(u64, "idleTime", .{});
    }
    pub fn moveMouse(backend: *LinuxBackend, dx: i32, dy: i32) BackendError!void {
        return backend.call(void, "moveMouse", .{ dx, dy });
    }
    pub fn scroll(backend: *LinuxBackend) BackendError!void {
        return backend.call(void, "scroll", .{});
    }
    pub fn tapShift(backend: *LinuxBackend) BackendError!void {
        return backend.call(void, "tapShift", .{});
    }
};

test "a missing session needs the user to act" {
    const testing = std.testing;
    var environ: Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("DISPLAY", "");
    var backend: LinuxBackend = .init(testing.allocator, testing.io, &environ);
    defer backend.deinit();
    try testing.expectError(error.Permanent, backend.prepare());

    try environ.put("DISPLAY", ":54321");
    try testing.expectError(error.Temporary, backend.prepare());
    try testing.expectEqualStrings("X11 error: ConnectionFailed", backend.problem.slice());
}
