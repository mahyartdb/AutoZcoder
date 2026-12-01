#!/usr/bin/env bash
# install-termux.sh — install the native Termux build of ZcodeGateway.
#
# Public repo, no token needed. In Termux:
#   curl -fsSL https://raw.githubusercontent.com/mahyartdb/AutoZcoder/master/scripts/install-termux.sh | bash
#
# Or via gh (works for private forks too):
#   gh api repos/mahyartdb/AutoZcoder/contents/scripts/install-termux.sh --jq .content | base64 -d | bash
#
# Env overrides: ZCODE_REPO, ZCODE_TAG, ZCODE_DIR, GH_TOKEN.

set -euo pipefail

REPO="${ZCODE_REPO:-mahyartdb/AutoZcoder}"
TAG="${ZCODE_TAG:-termux-3.0.0}"
DIR="${ZCODE_DIR:-$HOME/zcode}"
BIN="$DIR/ZcodeGateway"

say() { printf '\n  %s\n' "$1"; }
die() { printf '\n  ERROR: %s\n' "$1" >&2; exit 1; }

# --- environment checks -------------------------------------------------
case "${PREFIX:-}" in
    *com.termux*) ;;
    *) die "This installer must run inside Termux (PREFIX=$PREFIX)" ;;
esac
[[ "$(uname -m)" == "aarch64" ]] || die "This build is aarch64-only; your device is $(uname -m)"

command -v curl >/dev/null 2>&1 || pkg install -y curl
mkdir -p "$DIR"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- fetch (gh auth > GH_TOKEN > unauthenticated) ------------------------
gh_api() { gh api "$1"; }
gh_dl() { gh release download "$TAG" -R "$REPO" -p "$1" -O "$2" --clobber; }

curl_dl() { # curl_dl <asset-name> <dest> — resolves via the release API
    local tok="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
    local hdr=() url
    [[ -n "$tok" ]] && hdr=(-H "Authorization: token $tok")
    curl -fsSL "${hdr[@]}" "https://api.github.com/repos/$REPO/releases/tags/$TAG" > "$TMP/rel.json" \
        || die "cannot reach release $TAG of $REPO (private repo? run: pkg install gh && gh auth login)"
    url="$(grep -o "\"browser_download_url\": *\"[^\"]*/$1\"" "$TMP/rel.json" | head -1 | sed 's/.*"\(https[^"]*\)"/\1/')"
    [[ -n "$url" ]] || die "asset $1 not found in release $TAG"
    curl -fsSL "${hdr[@]}" -H "Accept: application/octet-stream" "$url" -o "$2" \
        || die "download failed: $url"
}

have_gh() { command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; }

say "Fetching $REPO @ $TAG ..."
if have_gh; then
    gh_dl "ZcodeGateway" "$TMP/ZcodeGateway" \
        || curl_dl "ZcodeGateway" "$TMP/ZcodeGateway"
    gh_dl "ZcodeGateway.sha256" "$TMP/ZcodeGateway.sha256" \
        || curl_dl "ZcodeGateway.sha256" "$TMP/ZcodeGateway.sha256"
else
    curl_dl "ZcodeGateway" "$TMP/ZcodeGateway"
    curl_dl "ZcodeGateway.sha256" "$TMP/ZcodeGateway.sha256"
fi

# --- verify --------------------------------------------------------------
grep -aq '/system/bin/linker64' "$TMP/ZcodeGateway" \
    || die "downloaded binary is not a bionic ELF (wrong asset or corrupt download)"
(cd "$TMP" && sha256sum -c ZcodeGateway.sha256 >/dev/null 2>&1) \
    || die "sha256 mismatch — download corrupted"

# --- runtime deps the binary needs at link time -------------------------
# On real Termux these come from `pkg install zlib libandroid-support` (both
# are tiny; python already drags them in on most installs). Verify and
# install anything missing so first launch never dies on dlopen.
if [[ "${PREFIX:-}" == *com.termux* ]]; then
    MISSING=()
    [[ -e "$PREFIX/lib/libz.so" ]] || MISSING+=(zlib)
    [[ -e "$PREFIX/lib/libandroid-support.so" ]] || MISSING+=(libandroid-support)
    if ((${#MISSING[@]})); then
        say "Installing runtime libs: ${MISSING[*]}"
        pkg install -y "${MISSING[@]}" || true
    fi
fi

# --- install -------------------------------------------------------------
install -m 700 "$TMP/ZcodeGateway" "$BIN"
say "Installed $BIN"

# Launcher on PATH ($PREFIX/bin is always in Termux's PATH). The binary keeps
# its data (config.yaml, accounts/, gateway.db) beside itself, so run it from
# a stable writable directory instead of $PREFIX/bin.
cat > "$PREFIX/bin/zcode" <<EOF
#!/data/data/com.termux/files/usr/bin/sh
cd "$DIR"
exec ./ZcodeGateway "\$@"
EOF
chmod 700 "$PREFIX/bin/zcode"
say "Added launcher: $PREFIX/bin/zcode"

# --- first-run hints -----------------------------------------------------
if [[ ! -f "$DIR/config.yaml" ]]; then
    say "First run will create config.yaml with fresh random admin/client keys."
fi
say "Start it:      zcode            (dashboard: http://127.0.0.1:8788/dash)"
say "Data folder:   $DIR   (keys: grep -A2 admin_key $DIR/config.yaml)"
say "If port 8788 is busy:  zcode --port 8789"
