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
    exe.root_module.addImport("dvui", dvuiModule(b, target, optimize, .sdl3));
    b.installArtifact(exe);

    // Runs the installed program and not the one in the cache, because "Launch at
    // login" remembers its path.
    const run = std.Build.Step.Run.create(b, "run");
    run.addFileArg(.{ .relative = .{ .base = .install_prefix, .sub_path = "bin/grinkeeper-zig" } });
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Build and start the app").dependOn(&run.step);

    const unit_tests = addTests(b, target, optimize, options, "test", "Run the unit tests", "src/tests.zig");
    unit_tests.addImport("dvui", dvuiModule(b, target, optimize, .testing));
    _ = addTests(b, target, optimize, options, "test-input", "Simulate input on the current desktop", "src/input_tests.zig");
}

fn addTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    options: *std.Build.Step.Options,
    name: []const u8,
    description: []const u8,
    root: []const u8,
) *std.Build.Module {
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
    return tests.root_module;
}

/// The GUI library, with real windows or with fake ones for the tests.
fn dvuiModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    comptime backend: enum { sdl3, testing },
) *std.Build.Module {
    const dependency = b.dependency("dvui", .{
        .target = target,
        .optimize = optimize,
        .backend = @as([]const u8, @tagName(backend)),
        .@"tiny-file-dialogs" = false,
        .@"tree-sitter" = false,
    });
    if (backend == .sdl3) supportOlderXkbcommon(dependency.module("sdl3"));
    return dependency.module("dvui_" ++ @tagName(backend));
}

/// SDL is configured for the newest libxkbcommon, and then its Wayland driver
/// refuses to start with a version older than 1.10, for example the one in
/// Ubuntu 24.04. Given a lower version, SDL uses functions that both have.
fn supportOlderXkbcommon(sdl_backend: *std.Build.Module) void {
    const name = "SDL_XKBCOMMON_VERSION_MINOR";
    for (sdl_backend.link_objects.items) |object| {
        if (object != .other_step) continue;
        for (object.other_step.root_module.include_dirs.items) |dir| {
            if (dir != .config_header_step) continue;
            const header = dir.config_header_step;
            if (!header.values.contains(name)) continue;
            header.addValue(name, i64, 9);
            return;
        }
    }
    // The first run of the build only finds out which packages to download.
    if (sdl_backend.link_objects.items.len == 0) return;
    @panic("SDL is configured in a different way, check supportOlderXkbcommon");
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
