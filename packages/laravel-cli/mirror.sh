#!/usr/bin/env bash
# Mirrors the Laravel CLI (`laravel new`, `laravel dev`, and an application's console commands),
# checked against GitHub's SHA-256 of the release asset. The executable is unchanged, repacked
# with the license it comes with.
# Usage: packages/laravel-cli/mirror.sh <version> <platform> <out-file>
set -euo pipefail
. "$(dirname "$0")/../../scripts/lib.sh"
V="$1"; PLATFORM="$2"; OUT="$3"

case "$PLATFORM" in
  macos-arm64) asset="laravel-cli-aarch64-apple-darwin.tar.xz" ;;
  windows-x64) asset="laravel-cli-x86_64-pc-windows-msvc.zip" ;;
  # The static build: it runs whatever the distribution's C library is.
  linux-x64) asset="laravel-cli-x86_64-unknown-linux-musl.tar.xz" ;;
  linux-arm64) asset="laravel-cli-aarch64-unknown-linux-gnu.tar.xz" ;;
esac
tmp="$(mktemp -d)"; dir="$tmp/pkg"; mkdir "$dir" "$tmp/src"
fetch "https://github.com/laravel/cli-releases/releases/download/v$V/$asset" "$tmp/$asset"
check_sha256 "$tmp/$asset" "$(github_digest laravel/cli-releases "v$V" "$asset")"
case "$asset" in
  *.zip) unzip -q "$tmp/$asset" -d "$tmp/src" ;;
  *) tar -xJf "$tmp/$asset" -C "$tmp/src" ;;
esac
# The executable and its license, wherever the archive has them (in a folder, or at the top).
for f in laravel laravel.exe LICENSE.md; do
  found="$(find "$tmp/src" -name "$f" -type f | head -1)"
  [[ -z "$found" ]] || cp "$found" "$dir/$f"
done
[[ -f "$dir/laravel" || -f "$dir/laravel.exe" ]] || { echo "::error::no laravel executable in $asset" >&2; exit 1; }
[[ -f "$dir/LICENSE.md" ]] || { echo "::error::no license in $asset" >&2; exit 1; }
[[ ! -f "$dir/laravel" ]] || chmod 755 "$dir/laravel"
pack "$dir" "$OUT"
