const std = @import("std");

const about = @import("about.zig");

const usage = "Usage: grinkeeper-zig [--version | --help]";

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const arguments = args[1..];
    if (arguments.len == 1) {
        const argument = arguments[0];
        if (is(argument, "--version") or is(argument, "-V")) {
            return printLine(init.io, about.name ++ " " ++ about.version);
        }
        if (is(argument, "--help") or is(argument, "-h")) {
            return printLine(init.io, usage);
        }
    }
    std.log.err("{s}", .{usage});
    return 1;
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
