//! Collects the tests of every module.

test {
    _ = @import("about.zig");
    _ = @import("config.zig");
    _ = @import("engine.zig");
    _ = @import("instance.zig");
    _ = @import("mailbox.zig");
    _ = @import("paths.zig");
    _ = @import("runner.zig");
    _ = @import("text.zig");
}
