#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
BUILD_ZON="$ROOT_DIR/build.zig.zon"
OUTPUT_DIR="$ROOT_DIR/dist"
OPTIMIZE="ReleaseSafe"
NO_ARCHIVE=0
VERSION_OVERRIDE=""
TARGETS=()
DEFAULT_TARGETS=(
  "x86_64-linux"
  "aarch64-linux"
  "x86_64-macos"
  "aarch64-macos"
)
BINARY_NAME="lsh"

usage() {
  cat <<'EOF'
Usage: scripts/package.sh [options]

Build lsh for one or more targets and place versioned artifacts under dist/.

Options:
  --target <triple>   Build only the given Zig target; repeatable
  --version <value>   Override version parsed from build.zig.zon
  --output <dir>      Output directory (default: ./dist)
  --no-archive        Skip .tar.gz creation
  --debug             Use Debug optimize mode
  --help              Show this help
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

parse_version() {
  python3 - "$BUILD_ZON" <<'PY'
import re
import sys
path = sys.argv[1]
text = open(path, 'r', encoding='utf-8').read()
match = re.search(r'\.version\s*=\s*"([^"]+)"', text)
if not match:
    sys.exit(1)
print(match.group(1))
PY
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target)
      [[ $# -ge 2 ]] || die "--target requires a value"
      TARGETS+=("$2")
      shift 2
      ;;
    --version)
      [[ $# -ge 2 ]] || die "--version requires a value"
      VERSION_OVERRIDE="$2"
      shift 2
      ;;
    --output)
      [[ $# -ge 2 ]] || die "--output requires a value"
      case "$2" in
        /*) OUTPUT_DIR="$2" ;;
        *) OUTPUT_DIR="$ROOT_DIR/$2" ;;
      esac
      shift 2
      ;;
    --no-archive)
      NO_ARCHIVE=1
      shift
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

require_cmd zig
require_cmd python3
require_cmd tar

if [[ -n "$VERSION_OVERRIDE" ]]; then
  VERSION="$VERSION_OVERRIDE"
else
  VERSION=$(parse_version) || die "failed to parse version from $BUILD_ZON"
fi

if [[ ${#TARGETS[@]} -eq 0 ]]; then
  TARGETS=("${DEFAULT_TARGETS[@]}")
fi

mkdir -p "$OUTPUT_DIR"
TEMP_ROOT=$(mktemp -d)
cleanup() {
  rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT

for target in "${TARGETS[@]}"; do
  package_dir_name="${BINARY_NAME}-${VERSION}-${target}"
  package_dir="$OUTPUT_DIR/$package_dir_name"
  archive_path="$OUTPUT_DIR/${package_dir_name}.tar.gz"
  prefix_dir="$TEMP_ROOT/$target-prefix"

  rm -rf "$package_dir" "$prefix_dir"
  mkdir -p "$package_dir"

  printf '==> Building %s (%s)\n' "$target" "$OPTIMIZE"
  zig build \
    --prefix "$prefix_dir" \
    -Dtarget="$target" \
    -Doptimize="$OPTIMIZE" \
    --build-file "$ROOT_DIR/build.zig" \
    --cache-dir "$TEMP_ROOT/$target-cache" \
    --global-cache-dir "$TEMP_ROOT/global-cache"

  built_binary="$prefix_dir/bin/$BINARY_NAME"
  [[ -f "$built_binary" ]] || die "built binary not found for $target: $built_binary"

  install -m 755 "$built_binary" "$package_dir/$BINARY_NAME"

  if [[ "$NO_ARCHIVE" -eq 0 ]]; then
    rm -f "$archive_path"
    tar -C "$OUTPUT_DIR" -czf "$archive_path" "$package_dir_name"
    printf '    archive: %s\n' "$archive_path"
  fi

  printf '    package: %s\n' "$package_dir"
done

printf 'Done.\n'
