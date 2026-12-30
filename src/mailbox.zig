//! A queue that passes messages between threads.

const std = @import("std");
const Io = std.Io;

pub fn Mailbox(comptime T: type) type {
    return struct {
        gpa: std.mem.Allocator,
        io: Io,
        mutex: Io.Mutex = .init,
        changed: Io.Condition = .init,
        items: std.Deque(T) = .empty,
        closed: bool = false,

        const Self = @This();

        pub fn init(gpa: std.mem.Allocator, io: Io) Self {
            return .{ .gpa = gpa, .io = io };
        }

        /// Call only when no thread uses the mailbox any more.
        pub fn deinit(mailbox: *Self) void {
            mailbox.items.deinit(mailbox.gpa);
        }

        /// Messages sent to a closed mailbox are dropped.
        pub fn send(mailbox: *Self, item: T) void {
            mailbox.mutex.lockUncancelable(mailbox.io);
            defer mailbox.mutex.unlock(mailbox.io);
            if (mailbox.closed) return;
            mailbox.items.pushBack(mailbox.gpa, item) catch {
                std.log.err("out of memory, a message was lost", .{});
                return;
            };
            mailbox.changed.signal(mailbox.io);
        }

        /// Messages already sent can still be received.
        pub fn close(mailbox: *Self) void {
            mailbox.mutex.lockUncancelable(mailbox.io);
            defer mailbox.mutex.unlock(mailbox.io);
            mailbox.closed = true;
            mailbox.changed.broadcast(mailbox.io);
        }

        /// Returns `null` if there is no message now.
        pub fn poll(mailbox: *Self) ?T {
            mailbox.mutex.lockUncancelable(mailbox.io);
            defer mailbox.mutex.unlock(mailbox.io);
            return mailbox.items.popFront();
        }

        /// Waits for a message, without a limit if `timeout_ms` is `null`.
        pub fn receive(mailbox: *Self, timeout_ms: ?u64) error{ Timeout, Closed }!T {
            const io = mailbox.io;
            const timeout: Io.Timeout = if (timeout_ms) |ms| .{ .duration = .{
                .raw = .fromMilliseconds(std.math.lossyCast(i64, ms)),
                .clock = .awake,
            } } else .none;
            const deadline = timeout.toDeadline(io);

            mailbox.mutex.lockUncancelable(io);
            defer mailbox.mutex.unlock(io);
            while (true) {
                if (mailbox.items.popFront()) |item| return item;
                if (mailbox.closed) return error.Closed;
                mailbox.changed.waitTimeout(io, &mailbox.mutex, deadline) catch |err| switch (err) {
                    error.Timeout => return mailbox.items.popFront() orelse error.Timeout,
                    error.Canceled => return error.Closed,
                };
            }
        }
    };
}

const testing = std.testing;

test "messages arrive in order, also after closing" {
    var mailbox: Mailbox(u32) = .init(testing.allocator, testing.io);
    defer mailbox.deinit();
    mailbox.send(1);
    mailbox.send(2);
    mailbox.close();
    mailbox.send(3);
    try testing.expectEqual(1, try mailbox.receive(null));
    try testing.expectEqual(2, mailbox.poll());
    try testing.expectEqual(null, mailbox.poll());
    try testing.expectError(error.Closed, mailbox.receive(null));
}

test "waiting ends with a message or a timeout" {
    var mailbox: Mailbox(u32) = .init(testing.allocator, testing.io);
    defer mailbox.deinit();
    try testing.expectError(error.Timeout, mailbox.receive(1));
    const thread = try std.Thread.spawn(.{}, Mailbox(u32).send, .{ &mailbox, 7 });
    defer thread.join();
    try testing.expectEqual(7, try mailbox.receive(null));
}
