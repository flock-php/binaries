#!/usr/bin/env bash
# Mirrors the Go toolchain as one folder to run from (bin/, pkg/, src/): Go's own archive from
# go.dev, unchanged but for its top folder (go/), which is left out. It is checked against the
# SHA-256 go.dev's release list has for the file.
# Usage: packages/go/mirror.sh <version> <platform> <out-file>
set -euo pipefail
. "$(dirname "$0")/../../scripts/lib.sh"
V="$1"; PLATFORM="$2"; OUT="$3"

case "$PLATFORM" in
  macos-arm64) name="go$V.darwin-arm64.tar.gz" ;;
  windows-x64) name="go$V.windows-amd64.zip" ;;
  linux-x64) name="go$V.linux-amd64.tar.gz" ;;
  linux-arm64) name="go$V.linux-arm64.tar.gz" ;;
esac
tmp="$(mktemp -d)"; mkdir "$tmp/src"
sum="$(fetch_text 'https://go.dev/dl/?mode=json&include=all' \
  | jq -r --arg v "go$V" --arg n "$name" '.[] | select(.version == $v) | .files[] | select(.filename == $n) | .sha256')"
[[ -n "$sum" ]] || { echo "::error::Go $V has no $name in go.dev's release list" >&2; exit 1; }
fetch "https://go.dev/dl/$name" "$tmp/$name"
check_sha256 "$tmp/$name" "$sum"
case "$name" in
  *.zip) unzip -q "$tmp/$name" -d "$tmp/src" ;;
  *) tar -xzf "$tmp/$name" -C "$tmp/src" ;;
esac
dir="$tmp/src/go"
[[ -f "$dir/LICENSE" && -d "$dir/src" && -d "$dir/pkg" ]] && [[ -f "$dir/bin/go" || -f "$dir/bin/go.exe" ]] \
  || { echo "::error::$name isn't laid out as expected" >&2; exit 1; }
pack "$dir" "$OUT"
