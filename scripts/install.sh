#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
PREFIX_DIR="${HOME}/.local"
BIN_DIR="${PREFIX_DIR}/bin"
OPTIMIZE="ReleaseSafe"
FROM_PATH=""
BINARY_NAME="lsh"

usage() {
  cat <<'EOF'
Usage: scripts/install.sh [options]

Build and install lsh into the user's local bin directory.

Options:
  --prefix <dir>   Installation prefix (default: ~/.local)
  --bin-dir <dir>  Binary directory (default: <prefix>/bin)
  --from <path>    Install an existing binary instead of building
  --debug          Use Debug optimize mode
  --help           Show this help
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

normalize_path() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    ~/*) printf '%s/%s\n' "$HOME" "${1#~/}" ;;
    *) printf '%s/%s\n' "$PWD" "$1" ;;
  esac
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --prefix)
      [[ $# -ge 2 ]] || die "--prefix requires a value"
      PREFIX_DIR=$(normalize_path "$2")
      BIN_DIR="$PREFIX_DIR/bin"
      shift 2
      ;;
    --bin-dir)
      [[ $# -ge 2 ]] || die "--bin-dir requires a value"
      BIN_DIR=$(normalize_path "$2")
      shift 2
      ;;
    --from)
      [[ $# -ge 2 ]] || die "--from requires a value"
      FROM_PATH=$(normalize_path "$2")
      shift 2
      ;;
    --debug)
      OPTIMIZE="Debug"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

if [[ -n "$FROM_PATH" ]]; then
  [[ -f "$FROM_PATH" ]] || die "binary not found: $FROM_PATH"
  SOURCE_BINARY="$FROM_PATH"
else
  require_cmd zig
  TEMP_ROOT=$(mktemp -d)
  cleanup() {
    rm -rf "$TEMP_ROOT"
  }
  trap cleanup EXIT

  prefix_dir="$TEMP_ROOT/install-prefix"
  printf '==> Building host binary (%s)\n' "$OPTIMIZE"
  zig build \
    --prefix "$prefix_dir" \
    -Doptimize="$OPTIMIZE" \
    --build-file "$ROOT_DIR/build.zig" \
    --cache-dir "$TEMP_ROOT/cache" \
    --global-cache-dir "$TEMP_ROOT/global-cache"

  SOURCE_BINARY="$prefix_dir/bin/$BINARY_NAME"
  [[ -f "$SOURCE_BINARY" ]] || die "built binary not found: $SOURCE_BINARY"
fi

mkdir -p "$BIN_DIR"
DEST_PATH="$BIN_DIR/$BINARY_NAME"
install -m 755 "$SOURCE_BINARY" "$DEST_PATH"

printf 'Installed %s to %s\n' "$BINARY_NAME" "$DEST_PATH"
printf 'Note: connecting with `lsh <number>` also requires `ssh` and `sshpass` in PATH.\n'

case ":$PATH:" in
  *":$BIN_DIR:"*)
    ;;
  *)
    printf 'PATH warning: %s is not currently in PATH.\n' "$BIN_DIR"
    printf 'Add this to your shell profile:\n'
    printf '  export PATH="%s:$PATH"\n' "$BIN_DIR"
    ;;
esac
