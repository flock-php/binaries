#!/usr/bin/env bash
# Mirrors the Rust toolchain as one folder to run from (bin/, lib/): rustc, cargo, the standard
# library of the platform, clippy and rustfmt, unchanged, from static.rust-lang.org. The release's
# manifest (channel-rust-<version>.toml) is verified with the Rust release signing key, and every
# archive against the SHA-256 the manifest lists for it. The documentation and the other
# components of Rust's own installer are left out.
#
# Windows gets the GNU/LLVM toolchain (RUST_WINDOWS_HOST), which builds with LLVM-MinGW rather than
# with Microsoft's Build Tools. LLVM-MinGW (LLVM_MINGW_VERSION, mstorsjo/llvm-mingw) comes in the
# package, in llvm-mingw/: the linker Rust calls (x86_64-w64-mingw32-clang) and the C compiler
# crates with C code are built with. It is checked against GitHub's SHA-256 of the release asset,
# and goes in without what only other architectures or its debugger need.
# Usage: packages/rust/mirror.sh <version> <platform> <out-file>
set -euo pipefail
. "$(dirname "$0")/../../scripts/lib.sh"
V="$1"; PLATFORM="$2"; OUT="$3"

# The Rust Language (Tag and Release Signing Key), https://www.rust-lang.org/tools/install → keys.
KEY=108F66205EAEB0AAA8DD5E1C85AB96E6FA1BE5FE

components=(rustc cargo rust-std clippy-preview rustfmt-preview)
case "$PLATFORM" in
  macos-arm64) host=aarch64-apple-darwin ;;
  linux-x64) host=x86_64-unknown-linux-gnu ;;
  linux-arm64) host=aarch64-unknown-linux-gnu ;;
  windows-x64) host="${RUST_WINDOWS_HOST:-x86_64-pc-windows-gnullvm}" ;;
esac
[[ "$host" == *-windows-gnu* ]] && components+=(rust-mingw)

tmp="$(mktemp -d)"; dir="$tmp/pkg"; mkdir "$dir"
base=https://static.rust-lang.org
fetch "$base/dist/channel-rust-$V.toml" "$tmp/channel.toml"
fetch "$base/dist/channel-rust-$V.toml.asc" "$tmp/channel.toml.asc"
fetch "$base/rust-key.gpg.ascii" "$tmp/rust-key.asc"
# The key is whatever the site serves: only the one named above counts. gpgv checks against that
# key file alone, whatever keys the machine has.
gpg --batch --show-keys --with-colons "$tmp/rust-key.asc" | awk -F: '$1 == "fpr" { print $10; exit }' | grep -qx "$KEY" \
  || { echo "::error::static.rust-lang.org doesn't serve the Rust release signing key $KEY" >&2; exit 1; }
gpg --batch --dearmor <"$tmp/rust-key.asc" >"$tmp/rust-key.gpg"
gpgv --keyring "$tmp/rust-key.gpg" "$tmp/channel.toml.asc" "$tmp/channel.toml"
echo "✓ channel-rust-$V.toml signed by the Rust release signing key"

# field <component> <key>: a value of the component's entry for the host in the manifest.
field() {
  awk -v s="[pkg.$1.target.$host]" -v k="$2" '
    $0 == s { found = 1; next } /^\[/ { found = 0 }
    found && $1 == k { gsub(/"/, "", $3); print $3; exit }' "$tmp/channel.toml"
}

for c in "${components[@]}"; do
  url="$(field "$c" xz_url)"
  [[ "$(field "$c" available)" == true && -n "$url" ]] || { echo "::error::Rust $V has no $c for $host" >&2; exit 1; }
  fetch "$url" "$tmp/$c.tar.xz"
  check_sha256 "$tmp/$c.tar.xz" "$(field "$c" xz_hash)"
  mkdir "$tmp/$c"
  tar -xJf "$tmp/$c.tar.xz" -C "$tmp/$c" --strip-components 1
  # An archive holds its components as folders, each laid out like the folder it installs into.
  while read -r part; do
    cp -R "$tmp/$c/$part/." "$dir/"
    rm -f "$dir/manifest.in"
  done <"$tmp/$c/components"
  for f in COPYRIGHT LICENSE-APACHE LICENSE-MIT; do
    [[ -f "$dir/$f" || ! -f "$tmp/$c/$f" ]] || cp "$tmp/$c/$f" "$dir/$f"
  done
  rm -rf "$tmp/$c" "$tmp/$c.tar.xz"
done
[[ -f "$dir/LICENSE-APACHE" && -f "$dir/LICENSE-MIT" ]] || { echo "::error::no license in the Rust archives" >&2; exit 1; }

if [[ "$host" == x86_64-pc-windows-gnullvm ]]; then
  lm="llvm-mingw-${LLVM_MINGW_VERSION:?LLVM_MINGW_VERSION is required}-ucrt-x86_64"
  fetch "https://github.com/mstorsjo/llvm-mingw/releases/download/$LLVM_MINGW_VERSION/$lm.zip" "$tmp/$lm.zip"
  check_sha256 "$tmp/$lm.zip" "$(github_digest mstorsjo/llvm-mingw "$LLVM_MINGW_VERSION" "$lm.zip")"
  unzip -q "$tmp/$lm.zip" -d "$tmp"
  rm "$tmp/$lm.zip"
  mv "$tmp/$lm" "$dir/llvm-mingw"
  (
    cd "$dir/llvm-mingw"
    [[ -f LICENSE.TXT && -f bin/x86_64-w64-mingw32-clang.exe && -d x86_64-w64-mingw32 ]] \
      || { echo "::error::$lm.zip isn't laid out as expected" >&2; exit 1; }
    # The other architectures' libraries and compiler names, and the debugger with its Python.
    rm -rf aarch64-w64-mingw32 armv7-w64-mingw32 i686-w64-mingw32 python
    rm -f bin/aarch64-w64-* bin/armv7-w64-* bin/i686-w64-* bin/*lldb* bin/libpython*
  )
  echo "✓ LLVM-MinGW $LLVM_MINGW_VERSION in llvm-mingw/"
fi
pack "$dir" "$OUT"
