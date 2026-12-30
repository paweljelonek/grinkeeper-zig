# Architecture

The design follows the original
[Grinkeeper](https://github.com/paweljelonek/grinkeeper). One binary plays two
roles:

- **Tray process** - owns the configuration, the tray icon and the presence engine.
- **Window process** - the same binary started with `--window settings` or
  `--window about`. It talks to the tray process over stdin / stdout, one JSON
  message per line, and exits when the pipe closes.

Separate processes keep the GUI out of the tray process and free all GUI memory
when no window is open.

## Modules

| Module | Responsibility |
|---|---|
| `config` | Settings, validation, atomic load / save |
| `engine` | Decides when to act; no OS calls, works with any clock and backend |
| `runner` | Background thread around the engine |
| `backend/` | Idle time and input simulation |
| `app` | Reacts to events from the tray, engine and windows |
| `host` | Connects `app` to the real system and runs the main loop |
| `tray`, `notification` | Tray icon with its menu, and notifications, over D-Bus |
| `dbus`, `socket` | D-Bus client and the Unix sockets under every protocol |
| `ui/`, `ipc` | Windows and their message protocol |
| `autostart`, `instance`, `paths` | System integration |
| `mailbox`, `text` | Messages between threads, without shared state |

## Backends

`backend/linux` picks Wayland if `WAYLAND_DISPLAY` is set, and X11 otherwise.

| Session | Idle time | Input |
|---|---|---|
| X11 | MIT-SCREEN-SAVER | XTEST |
| Wayland, wlroots | `ext-idle-notify-v1` | `wlr-virtual-pointer`, `virtual-keyboard` |
| Wayland, GNOME / KDE | `ext-idle-notify-v1` or Mutter `IdleMonitor` | RemoteDesktop portal (asks for consent once) |

The app speaks the X11, Wayland and D-Bus protocols itself, without C libraries.
Only local X displays are supported.

`/dev/uinput` is not used on purpose: the udev rule it needs would let every
program of the user inject input.

## Windows

The windows use [dvui](https://github.com/david-vanderson/dvui) on SDL3, both
compiled from source. SDL loads the X11 and Wayland libraries of the system when
a window opens.

SDL is configured for the newest libxkbcommon, and its Wayland driver then does
not start with a version older than 1.10. `supportOlderXkbcommon` in `build.zig`
lowers the configured version, so the windows open on Ubuntu 24.04 too.

The system theme comes from the Settings portal. Without an answer the theme is
dark.

## Tests

- The engine runs against a fake clock and a fake backend, so tests never wait.
- File code takes its location as a parameter, so tests never touch real user
  settings.
- D-Bus code talks to fake services on a private bus.
- The windows run on the `testing` backend of dvui, which has no screen.
- `zig build test-input` simulates real input in the current session.
