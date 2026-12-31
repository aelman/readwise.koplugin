#!/bin/sh
# Builds readwise-koplugin.zip, the file for a release. Run it from anywhere:
#   tools/package.sh [output.zip]
#
# The zip has Books to Readwise twice. Updaters up to version 1.15.0 only know it as
# readwisebooks.koplugin and refuse a zip without that folder; the copy moves itself to
# bookstoreadwise.koplugin the first time it runs. Newer updaters ignore the copy.
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-readwise-koplugin.zip}
case $out in /*) ;; *) out=$PWD/$out ;; esac

version() { sed -n 's/.*version *= *"\([0-9.]*\)".*/\1/p' "$repo/$1/_meta.lua"; }
v=$(version readwise.koplugin)
if [ -z "$v" ] || [ "$v" != "$(version bookstoreadwise.koplugin)" ]; then
    echo "The two plugins don't have the same version." >&2
    exit 1
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp -R "$repo/readwise.koplugin" "$repo/bookstoreadwise.koplugin" "$repo/extras" "$repo/README.md" "$repo/LICENSE" "$tmp/"
cp -R "$repo/bookstoreadwise.koplugin" "$tmp/readwisebooks.koplugin"
find "$tmp" -name '.*' -type f -exec rm -f {} +
rm -f "$out"
(cd "$tmp" && zip -q -X -r "$out" readwise.koplugin bookstoreadwise.koplugin readwisebooks.koplugin extras README.md LICENSE)
echo "$out: version $v"
