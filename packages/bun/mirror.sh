#!/usr/bin/env bash
# Mirror the official Bun executable with its license at the root of the archive.
# Usage: packages/bun/mirror.sh <version> <platform> <out-file>
set -euo pipefail
. "$(dirname "$0")/../../scripts/lib.sh"
V="$1"; PLATFORM="$2"; OUT="$3"

bin=bun
case "$PLATFORM" in
  macos-arm64) target=darwin-aarch64 ;;
  windows-x64) target=windows-x64; bin=bun.exe ;;
  linux-x64) target=linux-x64 ;;
  linux-arm64) target=linux-aarch64 ;;
  *) echo "unsupported Bun platform: $PLATFORM" >&2; exit 1 ;;
esac

tag="bun-v$V"
asset="bun-$target.zip"
tmp="$(mktemp -d)"
mkdir "$tmp/pkg" "$tmp/src"
fetch "https://github.com/oven-sh/bun/releases/download/$tag/$asset" "$tmp/$asset"
check_sha256 "$tmp/$asset" "$(github_digest oven-sh/bun "$tag" "$asset")"
unpack_zip "$tmp/$asset" "$tmp/src"
cp "$tmp/src/bun-$target/$bin" "$tmp/pkg/$bin"
chmod 755 "$tmp/pkg/$bin"
fetch "https://raw.githubusercontent.com/oven-sh/bun/$tag/LICENSE.md" "$tmp/pkg/LICENSE.md"
pack "$tmp/pkg" "$OUT"
