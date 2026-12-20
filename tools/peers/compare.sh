#!/bin/sh
# Run from the repository root. Peers stay outside the package dependency tree.
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp -R tools/peers "$tmp/compare"
ln -s "$PWD" "$tmp/compare/orm"
fetch() {
    git init -q "$tmp/$2"
    git -C "$tmp/$2" fetch -q --depth 1 "https://github.com/$1/$2.git" "$3"
    git -C "$tmp/$2" checkout --quiet --detach FETCH_HEAD
    test "$(git -C "$tmp/$2" rev-parse HEAD)" = "$3"
}
fetch karlseguin pg.zig 59e71ce87238b29a67b897e553d2b97db2cea75c
fetch vrischmann zig-sqlite 1eba1e490629897e71dc3a23aad6fe9a319e0c82
cd "$tmp/compare"
if [ "${1:-}" = sqlite ]; then
    zig build sqlite-read
else
    sh run.sh
fi
