const std = @import("std");
const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    if (target.result.os.tag != .linux) {
        std.debug.print("Grinkeeper Zig supports only Linux\n", .{});
        std.process.exit(1);
    }

    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);

    const exe = b.addExecutable(.{
        .name = "grinkeeper-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    addResources(b, exe.root_module, options);
    b.installArtifact(exe);

    // Runs the installed program and not the one in the cache, because "Launch at
    // login" remembers its path.
    const run = std.Build.Step.Run.create(b, "run");
    run.addFileArg(.{ .relative = .{ .base = .install_prefix, .sub_path = "bin/grinkeeper-zig" } });
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Build and start the app").dependOn(&run.step);

    addTests(b, target, optimize, options, "test", "Run the unit tests", "src/tests.zig");
    addTests(b, target, optimize, options, "test-input", "Simulate input on the current desktop", "src/input_tests.zig");
}

fn addTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    options: *std.Build.Step.Options,
    name: []const u8,
    description: []const u8,
    root: []const u8,
) void {
    const tests = b.addTest(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = optimize,
        }),
    });
    addResources(b, tests.root_module, options);
    const run = b.addRunArtifact(tests);
    // The result depends on the desktop and not only on the sources.
    run.has_side_effects = true;
    b.step(name, description).dependOn(&run.step);
}

fn addResources(b: *std.Build, module: *std.Build.Module, options: *std.Build.Step.Options) void {
    module.addOptions("options", options);
    for ([_][2][]const u8{
        .{ "app-icon", "assets/icon-256.png" },
        .{ "tray-active-icon", "assets/tray-active.png" },
        .{ "tray-paused-icon", "assets/tray-paused.png" },
    }) |icon| {
        module.addAnonymousImport(icon[0], .{ .root_source_file = b.path(icon[1]) });
    }
}
