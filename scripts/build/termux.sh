#!/usr/bin/env bash
# termux.sh - build a native bionic (Termux) ZcodeGateway.
#
#   bash scripts/build/termux.sh
#
# Output:
#   .local/dist/ZcodeGateway    aarch64 Android/bionic ELF, no proot, no glibc
#
# Account *generation* still needs Chromium/Playwright, which has no Android
# build; the gateway/proxy/dashboard work. The captcha-mint sidecar is a Bun
# glibc binary and is intentionally not bundled here.
#
# Runs inside Termux on-device, or in CI inside termux/termux-docker:aarch64
# (see .github/workflows/release-termux.yml). In Docker, TERMUX_DOCKER_BUILD=1
# skips the PREFIX check and the device-only wake-lock calls.

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd -- "$ROOT"

case "${TERMUX_DOCKER_BUILD:-}" in
    1) ;;  # running inside the termux/termux-docker image on CI
    *)
        case "${PREFIX:-}" in
            *com.termux*) ;;
            *) echo "termux.sh must run inside Termux (PREFIX is not Termux's)" >&2; exit 1 ;;
        esac
        ;;
esac
case "$(uname -m)" in
    aarch64|arm64) ;;
    *) echo "This build targets aarch64 Termux; got $(uname -m)" >&2; exit 1 ;;
esac

echo "Zcode Gateway - Termux (bionic) build"
echo "  root: $ROOT"

if [[ -z "${TERMUX_DOCKER_BUILD:-}" ]]; then
    command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock || true
fi

# 1. Toolchain + runtime libs. rust is for pydantic-core; python-cryptography
#    comes prebuilt from the Termux repo so we don't compile it too. binutils
#    provides ldd, which PyInstaller's own build script requires at install
#    time. In the CI docker image the repo snapshot may not carry
#    python-cryptography, so install it best-effort and let pip handle it
#    later if missing.
echo "  installing packages..."
pkg update -y
pkg install -y python python-pip rust clang binutils ldd make pkg-config zlib libffi openssl
pkg install -y python-cryptography || echo "  python-cryptography not in repo; pip will build it"

# 2. Python deps. python-pip ships in the Termux repo and its wrapper refuses
#    `pip install pip` (upgrading breaks the package), so only bootstrap pip
#    when it is missing. Rust builds (pydantic-core via maturin) need the API
#    level exported; 24 is Termux's minimum, safe on every device it runs on.
#    Plain uvicorn (no [standard]) keeps uvloop/httptools out of the build;
#    the gateway does not use websockets.
echo "  installing python deps..."
export ANDROID_API_LEVEL=24
if ! python -m pip --version >/dev/null 2>&1; then
    pkg install -y python-pip
fi
python -m pip install --break-system-packages --upgrade \
    fastapi uvicorn httpx pydantic PyYAML requests PySocks socksio truststore certifi

# 3. PyInstaller. The wheel's prebuilt bootloader is glibc-linked, so force a
#    local compile with clang against bionic. Termux's clang treats bionic's
#    deprecation attributes as errors (-Werror), and the bootloader still uses
#    strtok(), so relax deprecation warnings for the bootloader build only.
echo "  installing pyinstaller (compiles the bootloader; be patient)..."
export PYINSTALLER_COMPILE_BOOTLOADER=1
export CFLAGS="${CFLAGS:-} -Wno-deprecated-declarations"
python -m pip install --break-system-packages pyinstaller

# 4. Stage the generator sources (live folder holds profiles/caches we don't
#    ship) and prepare build dirs. Everything PyInstaller writes goes to a
#    temp dir — bind-mounted checkouts may be root-owned/read-only (CI) and
#    a repo-local .local can conflict with the glibc build's artifacts. The
#    final binary is copied to the requested output location below.
GEN_STAGE="$(mktemp -d)"
BUILD_TMP="$(mktemp -d)"
DIST_DIR="${ZCODE_DIST_DIR:-$PWD/dist-termux}"
if ! mkdir -p "$DIST_DIR" 2>/dev/null; then
    DIST_DIR="$BUILD_TMP/dist"
    mkdir -p "$DIST_DIR"
fi
# The distpath must not live inside the workpath tree: PyInstaller deletes and
# recreates the workpath, which can take the distpath (and the binary) with it.
case "$DIST_DIR" in "$BUILD_TMP"|"$BUILD_TMP"/*)
    DIST_DIR="$(dirname "$BUILD_TMP")/dist-out"
    mkdir -p "$DIST_DIR" ;;
esac
cleanup() {
    # BUILD_TMP holds workpath/specpath only; DIST_DIR is deliberately outside
    # it (or on a mounted volume), so wiping BUILD_TMP never takes the binary.
    rm -rf "$GEN_STAGE" "$BUILD_TMP"
    if [[ -z "${TERMUX_DOCKER_BUILD:-}" ]]; then
        command -v termux-wake-unlock >/dev/null 2>&1 && termux-wake-unlock || true
    fi
}
trap cleanup EXIT
cp generator/*.py "$GEN_STAGE/"
for f in README.md requirements.txt; do
    [[ -f "generator/$f" ]] && cp "generator/$f" "$GEN_STAGE/"
done

# 5. Onefile build. No captcha-mint, no psiphon (x86-64 only); wireproxy arm64
#    is a static Go binary and works on Android.
echo "  building..."
python -m PyInstaller \
    --noconfirm --clean --onefile \
    --name ZcodeGateway \
    --collect-submodules uvicorn \
    --hidden-import uvicorn.logging \
    --hidden-import uvicorn.loops \
    --hidden-import uvicorn.loops.auto \
    --hidden-import uvicorn.protocols \
    --hidden-import uvicorn.protocols.http \
    --hidden-import uvicorn.protocols.http.auto \
    --hidden-import uvicorn.protocols.http.h11_impl \
    --hidden-import uvicorn.protocols.websockets \
    --hidden-import uvicorn.protocols.websockets.auto \
    --hidden-import uvicorn.lifespan \
    --hidden-import uvicorn.lifespan.on \
    --hidden-import uvicorn.lifespan.off \
    --hidden-import anyio._backends._asyncio \
    --hidden-import httpcore --hidden-import h11 \
    --hidden-import requests --hidden-import urllib3 \
    --hidden-import urllib3.contrib.socks --hidden-import socks \
    --hidden-import socksio --hidden-import certifi \
    --hidden-import yaml \
    --hidden-import zcode_gateway.generator \
    --hidden-import zcode_gateway.accounts_dir_bridge \
    --hidden-import fastapi.staticfiles \
    --add-data "$ROOT/config.example.yaml:." \
    --add-data "$ROOT/zcode_gateway/dashboard:zcode_gateway/dashboard" \
    --add-data "$ROOT/mail-worker:mail-worker" \
    --add-data "$GEN_STAGE:generator" \
    --add-binary "$ROOT/vendor/surfshark/wireproxy-linux-arm64:surfshark" \
    --add-data "$ROOT/vendor/surfshark/LICENSE:surfshark" \
    --paths "$ROOT" \
    --workpath "$BUILD_TMP/build" --distpath "$BUILD_TMP/dist" --specpath "$BUILD_TMP/specs" \
    "$ROOT/zcode_gateway/main.py"

[[ -f "$BUILD_TMP/dist/ZcodeGateway" ]] || { echo "build output missing" >&2; exit 1; }
chmod +x "$BUILD_TMP/dist/ZcodeGateway"
cp "$BUILD_TMP/dist/ZcodeGateway" "$DIST_DIR/ZcodeGateway"

if readelf -l "$DIST_DIR/ZcodeGateway" 2>/dev/null | grep -q 'interpreter: /system/bin/linker64'; then
    echo
    echo "  built: $DIST_DIR/ZcodeGateway  (native bionic aarch64)"
    echo "  dash:  http://127.0.0.1:8788/dash"
else
    echo "WARNING: output does not look like a bionic ELF; the bootloader may not have been recompiled." >&2
    readelf -l "$DIST_DIR/ZcodeGateway" 2>/dev/null | grep -i interp >&2 || true
    exit 1
fi
