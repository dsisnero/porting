#!/usr/bin/env sh
# Resolve and verify a prebuilt porting release for this platform.
# Prints the absolute binary path on stdout.
set -eu

REPO="${PORTING_REPO:-dsisnero/porting}"
PLATFORM=""
case "$(uname -s)" in
  Darwin)
    case "$(uname -m)" in
      arm64) PLATFORM="darwin-aarch64" ;;
      x86_64) PLATFORM="darwin-x86_64" ;;
      *) echo "Unsupported macOS architecture: $(uname -m)" >&2; exit 1 ;;
    esac
    ;;
  Linux)
    case "$(uname -m)" in
      x86_64) PLATFORM="linux-x86_64" ;;
      *) echo "Unsupported Linux architecture: $(uname -m)" >&2; exit 1 ;;
    esac
    ;;
  *)
    echo "This resolver supports macOS and Linux. Use resolve.ps1 on Windows." >&2
    exit 1
    ;;
esac

VERSION="${PORTING_VERSION:-}"
if [ -z "$VERSION" ]; then
  VERSION="$(gh release view --repo "$REPO" --json tagName --jq .tagName)"
fi
if [ -z "$VERSION" ]; then
  echo "Could not resolve a porting release version." >&2
  exit 1
fi

CACHE_ROOT="${PORTING_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/porting}"
DEST="$CACHE_ROOT/$VERSION/$PLATFORM"
BINARY="$DEST/porting"
if [ -x "$BINARY" ] && [ -f "$DEST/porting-manifest.json" ]; then
  grep -q "\"platform\": \"$PLATFORM\"" "$DEST/porting-manifest.json" || {
    echo "Cached manifest platform does not match $PLATFORM." >&2
    exit 1
  }
  printf '%s\n' "$BINARY"
  exit 0
fi

ARCHIVE="porting-$PLATFORM.tar.gz"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
gh release download "$VERSION" --repo "$REPO" \
  --pattern "$ARCHIVE" --pattern "$ARCHIVE.sha256" --dir "$TMP"

if command -v sha256sum >/dev/null 2>&1; then
  (cd "$TMP" && sha256sum -c "$ARCHIVE.sha256")
elif command -v shasum >/dev/null 2>&1; then
  (cd "$TMP" && shasum -a 256 -c "$ARCHIVE.sha256")
else
  echo "No SHA-256 tool found (sha256sum or shasum)." >&2
  exit 1
fi

mkdir -p "$DEST"
tar -xzf "$TMP/$ARCHIVE" -C "$DEST"
[ -f "$DEST/porting-manifest.json" ] || {
  echo "Release archive is missing porting-manifest.json." >&2
  exit 1
}
grep -q "\"platform\": \"$PLATFORM\"" "$DEST/porting-manifest.json" || {
  echo "Release manifest platform does not match $PLATFORM." >&2
  exit 1
}
chmod +x "$BINARY"
printf '%s\n' "$BINARY"
