//! Blocking Unix sockets, used for X11, Wayland and D-Bus.

const std = @import("std");
const linux = std.os.linux;

pub const Error = error{ ConnectionFailed, ConnectionLost, Timeout };

pub const Socket = struct {
    fd: linux.fd_t,

    /// `path` can start with a zero byte to use the abstract namespace.
    pub fn connect(path: []const u8) Error!Socket {
        var address: linux.sockaddr.un = .{ .path = @splat(0) };
        // One byte is left for the final zero of a file path.
        if (path.len == 0 or path.len >= address.path.len) return error.ConnectionFailed;
        @memcpy(address.path[0..path.len], path);
        const abstract = path[0] == 0;
        const length = @offsetOf(linux.sockaddr.un, "path") + path.len + @intFromBool(!abstract);

        const result = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(result) != .SUCCESS) return error.ConnectionFailed;
        const socket: Socket = .{ .fd = @intCast(result) };
        errdefer socket.close();
        while (true) switch (linux.errno(linux.connect(socket.fd, &address, @intCast(length)))) {
            .SUCCESS => return socket,
            .INTR => {},
            else => return error.ConnectionFailed,
        };
    }

    pub fn close(socket: Socket) void {
        _ = linux.close(socket.fd);
    }

    /// Ends the connection, which wakes a thread that is reading from it.
    pub fn shutdown(socket: Socket) void {
        _ = linux.shutdown(socket.fd, linux.SHUT.RDWR);
    }

    pub fn write(socket: Socket, bytes: []const u8) Error!void {
        return socket.writeWithFile(bytes, null);
    }

    /// Also passes an open file to the other side.
    pub fn writeWithFile(socket: Socket, bytes: []const u8, file: ?linux.fd_t) Error!void {
        const Control = extern struct {
            header: linux.cmsghdr,
            fd: linux.fd_t align(linux.cmsg_align),
        };
        const control: Control = .{
            .header = .{
                .len = @offsetOf(Control, "fd") + @sizeOf(linux.fd_t),
                .level = linux.SOL.SOCKET,
                .type = linux.SCM.RIGHTS,
            },
            .fd = file orelse -1,
        };
        var pass_file = file != null;
        var rest = bytes;
        while (rest.len > 0) {
            const part: [1]std.posix.iovec_const = .{.{ .base = rest.ptr, .len = rest.len }};
            const message: linux.msghdr_const = .{
                .name = null,
                .namelen = 0,
                .iov = &part,
                .iovlen = 1,
                .control = if (pass_file) &control else null,
                .controllen = if (pass_file) @sizeOf(Control) else 0,
                .flags = 0,
            };
            const result = linux.sendmsg(socket.fd, &message, linux.MSG.NOSIGNAL);
            switch (linux.errno(result)) {
                .SUCCESS => {
                    rest = rest[result..];
                    pass_file = false;
                },
                .INTR => {},
                else => return error.ConnectionLost,
            }
        }
    }

    /// Waits until there is something to read.
    pub fn waitReadable(socket: Socket, timeout_ms: ?u64) Error!void {
        var fds = [_]linux.pollfd{.{ .fd = socket.fd, .events = linux.POLL.IN, .revents = 0 }};
        const timeout: i32 = if (timeout_ms) |ms| std.math.lossyCast(i32, ms) else -1;
        while (true) {
            const result = linux.poll(&fds, fds.len, timeout);
            switch (linux.errno(result)) {
                .SUCCESS => return if (result == 0) error.Timeout else {},
                .INTR => {},
                else => return error.ConnectionLost,
            }
        }
    }

    /// Reads at least one byte.
    pub fn read(socket: Socket, buffer: []u8) Error!usize {
        while (true) {
            const result = linux.read(socket.fd, buffer.ptr, buffer.len);
            switch (linux.errno(result)) {
                .SUCCESS => return if (result == 0) error.ConnectionLost else result,
                .INTR => {},
                else => return error.ConnectionLost,
            }
        }
    }

    pub fn readAll(socket: Socket, buffer: []u8) Error!void {
        var filled: usize = 0;
        while (filled < buffer.len) filled += try socket.read(buffer[filled..]);
    }
};

test "bytes and files pass through a socket" {
    const testing = std.testing;
    var fds: [2]linux.fd_t = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &fds)));
    const left: Socket = .{ .fd = fds[0] };
    const right: Socket = .{ .fd = fds[1] };
    defer right.close();
    try left.write("he");
    try left.writeWithFile("llo", 0);
    var buffer: [5]u8 = undefined;
    try right.readAll(&buffer);
    try testing.expectEqualStrings("hello", &buffer);
    left.close();
    try testing.expectError(error.ConnectionLost, right.read(&buffer));
}

test "bad socket paths are errors" {
    const long: [200]u8 = @splat('a');
    for ([_][]const u8{ "", "/nonexistent/socket", &long }) |path| {
        try std.testing.expectError(error.ConnectionFailed, Socket.connect(path));
    }
}
