#!/usr/bin/env bash
# Builds Binary/MsQuic-android.artifactbundle: msquic and OpenSSL as one static library for Android arm64 (API 28), which
# SwiftPM links when it cross-compiles. Run it once before the first build for Android; Binary/ isn't in git.
#
#   Scripts/build-msquic-android.sh        build it, downloading the two source archives if they aren't there
#   Scripts/build-msquic-android.sh clean  remove the unpacked sources, the build and the bundle
#
# Every OpenSSL symbol gets a rossl_ prefix (Sources/CRemoteQUIC/openssl_names.h names the ones Remote calls): Swift's
# FoundationNetworking brings BoringSSL to Android, with the same names and other layouts.
#
# Needs cmake, perl and the NDK: ANDROID_NDK_HOME, or the one SwiftUI's Android/local.env names in the checkout next to
# this one. MSQUIC_SOURCES is where the archives are kept, MSQUIC_BUILD_DIR where they're built.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Binary/MsQuic-android.artifactbundle"
WORK="${MSQUIC_BUILD_DIR:-$ROOT/.build-android/msquic}"
SOURCES="${MSQUIC_SOURCES:-$WORK/sources}"
API=28

MSQUIC_VERSION="2.6.5"
MSQUIC_URL="https://github.com/microsoft/msquic/archive/refs/tags/v$MSQUIC_VERSION.tar.gz"
MSQUIC_SHA256="9ebc4eeca8556cf2a4ea45584abaf6db4b776bb57572ed975cb7065e2f3635e3"
OPENSSL_VERSION="3.5.10"
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz"
OPENSSL_SHA256="809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"

info() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

if [ "${1:-}" = clean ]; then
  rm -rf "$WORK" "$OUT"
  info "cleaned"
  exit 0
fi

[ -n "${ANDROID_NDK_HOME:-}" ] || . "$ROOT/../SwiftUI/Android/scripts/env.sh"
export ANDROID_NDK_ROOT="$ANDROID_NDK_HOME"
BIN="$(echo "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin)"
[ -x "$BIN/llvm-objcopy" ] || die "no NDK at $ANDROID_NDK_HOME"
command -v cmake >/dev/null || die "cmake not found (brew install cmake)"
mkdir -p "$WORK" "$SOURCES"

# An archive whose checksum must be the pinned one, unpacked afresh.
fetch() {
  local name="$1" url="$2" sum="$3" archive="$SOURCES/$1.tar.gz"
  if [ ! -f "$archive" ]; then
    info "downloading $name"
    curl -fL --retry 3 -o "$archive.part" "$url" || die "downloading $name failed"
    mv "$archive.part" "$archive"
  fi
  [ "$(shasum -a 256 "$archive" | cut -d' ' -f1)" = "$sum" ] || die "$archive isn't the pinned $name"
  rm -rf "${WORK:?}/$name" && mkdir -p "$WORK/$name"
  tar -xzf "$archive" -C "$WORK/$name" --strip-components 1
}
fetch "openssl-$OPENSSL_VERSION" "$OPENSSL_URL" "$OPENSSL_SHA256"
fetch "msquic-$MSQUIC_VERSION" "$MSQUIC_URL" "$MSQUIC_SHA256"

info "OpenSSL $OPENSSL_VERSION"
SSL="$WORK/openssl"
rm -rf "$SSL"
(
  cd "$WORK/openssl-$OPENSSL_VERSION"
  export PATH="$BIN:$PATH"
  ./Configure android-arm64 "-D__ANDROID_API__=$API" --prefix="$SSL" --libdir=lib no-shared no-tests no-apps no-docs \
    no-engine no-module no-legacy no-comp
  make -j6 build_libs
  make install_dev
) >"$WORK/openssl.log" 2>&1 || die "OpenSSL (log: $WORK/openssl.log)"

info "msquic $MSQUIC_VERSION"
QUIC="$WORK/msquic"
rm -rf "$QUIC"
{
  cmake -S "$WORK/msquic-$MSQUIC_VERSION" -B "$QUIC" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" -DANDROID_ABI=arm64-v8a \
    -DANDROID_PLATFORM="android-$API" -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DQUIC_BUILD_SHARED=OFF -DQUIC_BUILD_TEST=OFF -DQUIC_BUILD_TOOLS=OFF -DQUIC_BUILD_PERF=OFF \
    -DQUIC_ENABLE_LOGGING=OFF -DQUIC_TLS_LIB=openssl -DQUIC_USE_EXTERNAL_OPENSSL=ON \
    -DQUIC_OPENSSL_INCLUDE_DIR="$SSL/include" -DQUIC_OPENSSL_LIB_DIR="$SSL/lib" \
    -DLIB_CRYPTO="$SSL/lib/libcrypto.a" -DLIB_SSL="$SSL/lib/libssl.a" -DFETCHCONTENT_FULLY_DISCONNECTED=ON
  cmake --build "$QUIC" -j 6
} >"$WORK/msquic.log" 2>&1 || die "msquic (log: $WORK/msquic.log)"

info "one library, OpenSSL's symbols prefixed"
MERGED="$WORK/libmsquic.a"
# msquic's own build puts everything it links, OpenSSL too, into this one.
cp "$QUIC/bin/Release/libmsquic.a" "$MERGED"
"$BIN/llvm-nm" -g --defined-only "$SSL/lib/libssl.a" "$SSL/lib/libcrypto.a" 2>/dev/null \
  | awk 'NF == 3 {print $3, "rossl_" $3}' | sort -u >"$WORK/prefix-map.txt"
"$BIN/llvm-objcopy" --redefine-syms="$WORK/prefix-map.txt" --strip-debug "$MERGED"
"$BIN/llvm-nm" -g "$MERGED" 2>/dev/null | awk 'NF >= 2 {print $NF}' | sort -u >"$WORK/symbols.txt"
for symbol in MsQuicOpenVersion rossl_SSL_new rossl_X509_free; do
  grep -qx "$symbol" "$WORK/symbols.txt" || die "$symbol isn't in the library"
done
KEPT="$(cut -d' ' -f1 "$WORK/prefix-map.txt" | sort -u | comm -12 - "$WORK/symbols.txt")"
[ -z "$KEPT" ] || die "OpenSSL symbols without the prefix: $(echo "$KEPT" | head -5 | tr '\n' ' ')"

rm -rf "$OUT" && mkdir -p "$OUT/android-arm64" "$OUT/include" "$OUT/licenses"
cp "$MERGED" "$OUT/android-arm64/"
cp -R "$SSL/include/openssl" "$OUT/include/"
cp "$WORK/openssl-$OPENSSL_VERSION/LICENSE.txt" "$OUT/licenses/openssl.txt"
cp "$WORK/msquic-$MSQUIC_VERSION/LICENSE" "$OUT/licenses/msquic.txt"
cat >"$OUT/info.json" <<EOF
{
  "schemaVersion": "1.0",
  "artifacts": {
    "MsQuic": {
      "type": "staticLibrary",
      "version": "$MSQUIC_VERSION",
      "variants": [
        {
          "path": "android-arm64/libmsquic.a",
          "supportedTriples": ["aarch64-unknown-linux-android", "aarch64-unknown-linux-android$API"],
          "staticLibraryMetadata": { "headerPaths": ["include"] }
        }
      ]
    }
  }
}
EOF
{
  echo "MsQuic-android.artifactbundle, built $(date -u +%Y-%m-%dT%H:%M:%SZ) by Remote's Scripts/build-msquic-android.sh"
  echo "msquic $MSQUIC_VERSION  sha256 $MSQUIC_SHA256  ($MSQUIC_URL)"
  echo "OpenSSL $OPENSSL_VERSION  sha256 $OPENSSL_SHA256  ($OPENSSL_URL; symbols prefixed rossl_)"
  echo "$(basename "$ANDROID_NDK_HOME"), Android arm64, API $API"
  echo "  android-arm64  sha256 $(shasum -a 256 "$OUT/android-arm64/libmsquic.a" | cut -d' ' -f1)"
} >"$OUT/sbom.txt"
info "$OUT"
