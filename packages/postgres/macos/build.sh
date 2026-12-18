#!/usr/bin/env bash
# Builds the PostgreSQL server, client tools and contrib extensions for macOS (Apple Silicon),
# with a static OpenSSL (pgcrypto, sslinfo) and ICU (collations), and only macOS system libraries
# otherwise.
# Relocatable: PostgreSQL finds share/ and lib/ relative to bin/, libraries are @loader_path.
# Usage: packages/postgres/macos/build.sh <version> <out-dir>
#   OPENSSL_VERSION  OpenSSL to link statically (required)
#   ICU_VERSION      ICU to link statically (required)
set -euo pipefail
. "$(dirname "$0")/../../../scripts/lib.sh"
V="${1:?usage: build.sh <version> <out-dir>}"
OUT="$(mkdir -p "${2:?usage: build.sh <version> <out-dir>}" && cd "$2" && pwd)"
: "${OPENSSL_VERSION:?OPENSSL_VERSION is required}"
: "${ICU_VERSION:?ICU_VERSION is required}"
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WORK="${WORK_DIR:-$PWD/postgres-work}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
# Never pick up Homebrew's libraries or tools.
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
JOBS="$(sysctl -n hw.ncpu)"

mkdir -p "$WORK" && cd "$WORK"
echo "::group::OpenSSL $OPENSSL_VERSION"
bash "$ROOT/scripts/macos/openssl.sh" "$OPENSSL_VERSION" "$WORK/openssl"
echo "::endgroup::"
echo "::group::ICU $ICU_VERSION"
bash "$ROOT/scripts/macos/icu.sh" "$ICU_VERSION" "$WORK/icu"
echo "::endgroup::"

echo "::group::Configure PostgreSQL $V"
bash "$ROOT/packages/postgres/source.sh" "$V" postgresql.tar.bz2
rm -rf src && mkdir src && tar -C src --strip-components 1 -xjf postgresql.tar.bz2
cd src
# Installed straight into OUT; relocate.sh then removes every reference to that path.
# libedit ships with macOS and gives psql line editing. ICU is the static one from above, named
# outright (ICU_CFLAGS, ICU_LIBS) as there is no pkg-config on this PATH; it's C++, hence libc++.
./configure --prefix="$OUT" --with-openssl --with-uuid=e2fs --with-icu --with-libedit-preferred --with-zlib \
  CPPFLAGS="-I$WORK/openssl/include" LDFLAGS="-L$WORK/openssl/lib" \
  ICU_CFLAGS="-I$WORK/icu/include" ICU_LIBS="-L$WORK/icu/lib -licui18n -licuuc -licudata -lc++"
echo "::endgroup::"

# PostgreSQL 15+ refuses a libpq that references exit functions (libpq-refs-stamp, using nm).
# The static OpenSSL brings two: atexit (its cleanup handler) and pthread_exit, neither of which
# libpq calls on its own. Hide just those two from the check; anything else still fails it.
mkdir -p "$WORK/nm"
cat >"$WORK/nm/nm" <<'NM'
#!/bin/sh
/usr/bin/nm "$@" | grep -v -E ' _(atexit|pthread_exit)$'
NM
chmod +x "$WORK/nm/nm"

echo "::group::Build"
rm -rf "$OUT" && mkdir -p "$OUT"
PATH="$WORK/nm:$PATH" make -j"$JOBS"
make -C contrib -j"$JOBS"
make install
make -C contrib install
echo "::endgroup::"

# The headers and PGXS stay, so extensions can be built against this PostgreSQL (pg_config).
rm -rf "$OUT/lib/pkgconfig" "$OUT/share/doc" "$OUT/share/man"
# PGXS compiles with -isysroot $(PG_SYSROOT), which configure set to this machine's SDK: on
# another Mac (another Xcode) that path doesn't exist. Use whatever SDK the Mac building has.
makefile="$("$OUT/bin/pg_config" --pgxs | sed 's|/pgxs.mk$||')/../Makefile.global"
grep -q '^PG_SYSROOT = ' "$makefile" || { echo "::error::no PG_SYSROOT in $makefile" >&2; exit 1; }
sed -i '' 's|^PG_SYSROOT = .*|PG_SYSROOT = $(shell xcrun --sdk macosx --show-sdk-path 2>/dev/null)|' "$makefile"
find "$OUT/lib" -name '*.a' -delete
bash "$ROOT/scripts/macos/relocate.sh" "$OUT" "$OUT"

# With ICU, utils/pg_locale.h includes <unicode/ucol.h>: ICU's headers go next to the server's,
# where every extension build (pg_config --includedir-server) already looks.
cp -R "$WORK/icu/include/unicode" "$("$OUT/bin/pg_config" --includedir-server)/"

mkdir -p "$OUT/LICENSES"
cp COPYRIGHT "$OUT/LICENSES/postgresql.txt"
cp "$WORK/openssl/LICENSE.txt" "$OUT/LICENSES/openssl.txt"
cp "$WORK/icu/LICENSE" "$OUT/LICENSES/icu.txt"
"$OUT/bin/postgres" --version
