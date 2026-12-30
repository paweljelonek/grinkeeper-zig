#!/bin/sh
# Regenerates the bitmap icons from the SVG sources.
# Needs uv (https://docs.astral.sh/uv/), which fetches the resvg renderer.
set -eu
cd "$(dirname "$0")/../assets"
uv run --no-project --with resvg-py==0.6.0 python - <<'PYTHON'
import pathlib

import resvg_py

for source, target, size in [
    ("icon.svg", "icon-256.png", 256),
    ("icon.svg", "tray-active.png", 64),
    ("icon-paused.svg", "tray-paused.png", 64),
]:
    svg = pathlib.Path(source).read_text()
    png = resvg_py.svg_to_bytes(svg_string=svg, width=size, height=size)
    pathlib.Path(target).write_bytes(bytes(png))
PYTHON
