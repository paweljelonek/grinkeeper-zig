const std = @import("std");

const about = @import("about.zig");
const host = @import("host.zig");
const InstanceLock = @import("instance.zig").InstanceLock;
const ipc = @import("ipc.zig");
const Paths = @import("paths.zig").Paths;
const window = @import("ui/window.zig");

const usage = "Usage: grinkeeper-zig [--version | --help]";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const arguments = args[1..];
    if (arguments.len == 0) return runTray(init);
    if (arguments.len == 1) {
        const argument = arguments[0];
        if (is(argument, "--version") or is(argument, "-V")) {
            return printLine(init.io, about.name ++ " " ++ about.version);
        }
        if (is(argument, "--help") or is(argument, "-h")) {
            return printLine(init.io, usage);
        }
    }
    // Used only by the tray process.
    if (arguments.len == 2 and is(arguments[0], "--window")) {
        if (std.meta.stringToEnum(ipc.WindowKind, arguments[1])) |kind| {
            const arena = init.arena.allocator();
            try window.run(init.gpa, arena, init.io, init.environ_map, kind);
            std.process.exit(0);
        }
    }
    std.log.err("{s}", .{usage});
    return 1;
}

fn runTray(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const paths: Paths = try .forUser(arena, init.environ_map);
    // Held until the process ends.
    _ = try InstanceLock.acquire(init.io, paths.lock) orelse {
        return printLine(init.io, about.name ++ " is already running");
    };
    try host.run(init.gpa, arena, init.io, init.environ_map, paths);
    std.process.exit(0);
}

fn is(argument: []const u8, name: []const u8) bool {
    return std.mem.eql(u8, argument, name);
}

fn printLine(io: std.Io, line: []const u8) !u8 {
    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("{s}\n", .{line});
    try stdout.interface.flush();
    return 0;
}
