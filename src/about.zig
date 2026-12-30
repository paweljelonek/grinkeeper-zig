//! Names and texts that identify the program.

const options = @import("options");

pub const name = "Grinkeeper Zig";
pub const version = options.version;
pub const description = "Tray app that keeps your computer awake and your status available";
pub const author = "Paweł Jelonek";
pub const license = "MIT";
/// Differs from the original Grinkeeper, so that both can run side by side.
pub const app_id = "io.github.paweljelonek.grinkeeper-zig";
/// Name of the configuration directory and of the lock file.
pub const file_name = "grinkeeper-zig";
/// The program that this one is a port of.
pub const original = "https://github.com/paweljelonek/grinkeeper";
pub const inspiration = "https://github.com/paweljelonek/keep-presence-gui";
