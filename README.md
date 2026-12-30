<p align="center">
  <img src="assets/icon.svg" alt="Grinkeeper Zig icon" width="112">
</p>

<h1 align="center">Grinkeeper Zig</h1>

> **This is purely an experimental version.** It exists only to find out what the
> [Zig](https://ziglang.org) language can do. It is not a replacement for
> [Grinkeeper](https://github.com/paweljelonek/grinkeeper), has no releases or
> packages, and may stop working or change at any time.

A port of Grinkeeper to Zig, for Linux only: a small tray app that keeps your
computer awake and your status available by simulating input when you step away.
It runs on both X11 and Wayland.

## Features

- Mouse movement, Shift key, both, or scroll
- Idle time from 5 s to 1 h - real mouse and keyboard use always resets it
- Start, pause and mode switching from the tray
- Optional notifications and launch at login

It keeps its own settings, so it can run next to the original Grinkeeper.

## Build and run

There is nothing to install: build it from source. Needs only
[Zig](https://ziglang.org/download/) 0.17 (tested with 0.17.1).

```bash
zig build run
```

The first build downloads and compiles the GUI libraries, which takes a few
minutes. For a smaller and faster program add `-Doptimize=ReleaseSafe`.

"Launch at login" remembers the path of the built program, so turn it off before
you move or delete this directory.

## Compatibility

| Desktop | Status |
|---|---|
| X11 | Input tested under Xvfb |
| Wayland: Sway | Input tested under headless Sway |
| Wayland: Hyprland and other wlroots style desktops | Should work, not tested |
| Wayland: GNOME, KDE Plasma | Should work, asks for permission once; tested only against a fake portal |

GNOME needs the
[AppIndicator extension](https://extensions.gnome.org/extension/615/appindicator-support/)
to show tray icons (Ubuntu has it built in). Without a tray, the settings window
opens instead.

## Tests

```bash
dbus-run-session -- zig build test  # does not touch your desktop
zig build test-input                # moves your mouse and presses Shift
```

Without `dbus-run-session`, some of the D-Bus tests are skipped.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for how it works.

## License

[MIT](LICENSE). A port of
[Grinkeeper](https://github.com/paweljelonek/grinkeeper).
