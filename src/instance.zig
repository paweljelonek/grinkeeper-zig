//! Allows only one running copy per user.

const std = @import("std");
const Io = std.Io;

/// Held while the program runs. The system releases it on any kind of exit.
pub const InstanceLock = struct {
    file: Io.File,

    /// Returns `null` if another process holds the lock.
    pub fn acquire(io: Io, path: []const u8) !?InstanceLock {
        const cwd = Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
        const file = cwd.createFile(io, path, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.WouldBlock => return null,
            else => return err,
        };
        return .{ .file = file };
    }

    pub fn release(lock: InstanceLock, io: Io) void {
        lock.file.close(io);
    }
};

test "second lock fails until the first is released" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/run/app.lock", .{tmp.sub_path});
    const first = (try InstanceLock.acquire(testing.io, path)).?;
    try testing.expect(try InstanceLock.acquire(testing.io, path) == null);
    first.release(testing.io);
    const second = (try InstanceLock.acquire(testing.io, path)).?;
    second.release(testing.io);
}
