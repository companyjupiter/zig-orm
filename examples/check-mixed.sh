#!/bin/sh
set -eu
zig build mixed -Doptimize=ReleaseSafe
binary="$PWD/zig-out/bin/orm-mixed"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
(cd "$work" && "$binary")
