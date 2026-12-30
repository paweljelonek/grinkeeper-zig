#!/bin/sh
# Puts libdecor, a dependency of SDL, in the Zig cache. Its server sometimes
# sends a bzip2 file in place of the .tar.gz, which Zig cannot read but tar can.
# Zig finds packages by the hash of their content, so a wrong one is never used.
set -eu
url=https://gitlab.freedesktop.org/libdecor/libdecor/-/archive/0.2.5/libdecor-0.2.5.tar.gz
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
curl -fsSL --max-time 60 --retry 3 -o "$dir/archive" "$url"
mkdir "$dir/libdecor"
tar -xf "$dir/archive" -C "$dir/libdecor" --strip-components=1
zig fetch "$dir/libdecor"
