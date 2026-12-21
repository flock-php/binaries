#!/usr/bin/env bash
# Builds a static ICU4C into <prefix> (the macOS SDK ships no linkable ICU4C, and Homebrew's
# changes with the machine). PostgreSQL's ICU collations need ICU on every platform, and
# collation order is ICU-version-specific, so packages don't rely on a system one. The data
# is compiled into the static library (--with-data-packaging=static), so the install needs no ICU
# data files at runtime and stays relocatable. Checked against the MD5 ICU publishes with
# the release (ICU publishes no SHA-256 for its sources). Reuses <prefix> when it already
# holds this build.
# Usage: scripts/macos/icu.sh <version> <prefix>
set -euo pipefail
. "$(dirname "$0")/../lib.sh"
V="${1:?usage: icu.sh <version> <prefix>}"; PREFIX="${2:?usage: icu.sh <version> <prefix>}"

[[ -f "$PREFIX/lib/libicui18n.a" && -f "$PREFIX/.version-$V" ]] && exit 0
tmp="$(mktemp -d)"
rel="release-${V/./-}"; file="icu4c-${V/./_}-src.tgz"
url="https://github.com/unicode-org/icu/releases/download/$rel/$file"
fetch "$url" "$tmp/$file"
check_md5 "$tmp/$file" "$(fetch_text "https://github.com/unicode-org/icu/releases/download/$rel/icu4c-${V/./_}-sources.md5" | grep -F "$file" | awk '{print $1}')"
mkdir "$tmp/src" && tar -C "$tmp/src" --strip-components 1 -xzf "$tmp/$file"
rm -rf "$PREFIX"
(cd "$tmp/src/source" \
  && ./runConfigureICU MacOSX --prefix="$PREFIX" --enable-static --disable-shared \
       --disable-tests --disable-samples --with-data-packaging=static \
       CFLAGS="-fPIC" CXXFLAGS="-fPIC" \
  && make -j"$(sysctl -n hw.ncpu)" && make install)
cp "$tmp/src/LICENSE" "$PREFIX/LICENSE.txt"
touch "$PREFIX/.version-$V"
rm -rf "$tmp"
