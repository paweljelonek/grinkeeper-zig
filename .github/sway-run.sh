#!/bin/sh
# Runs a command inside a headless Sway session.
set -eu
XDG_RUNTIME_DIR=$(mktemp -d)
export XDG_RUNTIME_DIR
export WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1
unset DISPLAY WAYLAND_DISPLAY
sway --config /dev/null >"$XDG_RUNTIME_DIR/sway.log" 2>&1 &
sway=$!
trap 'kill $sway 2>/dev/null || true' EXIT

for _ in $(seq 100); do
    for socket in "$XDG_RUNTIME_DIR"/wayland-*; do
        if [ -S "$socket" ]; then
            WAYLAND_DISPLAY=$(basename "$socket")
            export WAYLAND_DISPLAY
            "$@"
            exit
        fi
    done
    sleep 0.1
done
cat "$XDG_RUNTIME_DIR/sway.log"
echo "Sway did not start" >&2
exit 1
