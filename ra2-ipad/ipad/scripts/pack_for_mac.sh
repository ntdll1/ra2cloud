#!/usr/bin/env bash
# Package lifted shards, baked images and SoftFloat sources for a Mac build.
# The archive contains game-derived data: keep it outside every Git repository.
#
# Environment:
#   RA2_LIFTED_DIR      root directory; aarch64/ C sources if present, otherwise shared root C sources
#   RA2_BAKED_DIR       default /workspace/ra2-build/baked
#   RA2_SOFTFLOAT_SRC   default /workspace/ra2-build/softfloat-3e (shared), else ra2-ipad/third_party/softfloat-3e
#   RA2_MAC_BUNDLE_DIR  default /workspace/ra2-build/mac-bundle
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

if [ "$#" -gt 0 ]; then
    case "$1" in
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) die "unknown argument: $1 (configure with environment variables)" ;;
    esac
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IPAD_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ROOT_DIR="$(cd "${IPAD_DIR}/.." && pwd)"
REPO_DIR="$(cd "${ROOT_DIR}/.." && pwd)"

command -v python3 >/dev/null 2>&1 || die "python3 is required to resolve paths and validate the baked manifest"

LIFTED_ROOT="${RA2_LIFTED_DIR:-/workspace/ra2-build/lifted}"
# Prefer architecture-specific aarch64 C sources when present.
# ra2-aot normally generates one shared set of C sources in the root and stores
# only compiled aarch64 objects and libraries in aarch64/.
LIFTED_SRC="${LIFTED_ROOT%/}/aarch64"
shopt -s nullglob
LIFTED_ARM_C=("${LIFTED_SRC}"/shard_*.c)
shopt -u nullglob
if [ "${#LIFTED_ARM_C[@]}" -eq 0 ] && [ ! -e "${LIFTED_SRC}/dispatch_table.c" ]; then
    LIFTED_SRC="${LIFTED_ROOT%/}"
    echo "Using shared lifted C sources from ${LIFTED_SRC} (no C sources in aarch64/)" >&2
else
    echo "Using aarch64 lifted C sources from ${LIFTED_SRC}" >&2
fi
BAKED_SRC="${RA2_BAKED_DIR:-/workspace/ra2-build/baked}"
if [ -n "${RA2_SOFTFLOAT_SRC:-}" ]; then
    SF_SRC="${RA2_SOFTFLOAT_SRC}"
elif [ -d /workspace/ra2-build/softfloat-3e/source ]; then
    SF_SRC=/workspace/ra2-build/softfloat-3e
else
    SF_SRC="${ROOT_DIR}/third_party/softfloat-3e"
fi
OUT_DIR="${RA2_MAC_BUNDLE_DIR:-/workspace/ra2-build/mac-bundle}"

[ -d "${LIFTED_SRC}" ] || die "lifted source directory not found: ${LIFTED_SRC}"
shopt -s nullglob
SHARDS=("${LIFTED_SRC}"/shard_*.c)
shopt -u nullglob
[ "${#SHARDS[@]}" -gt 0 ] || die "no lifted shards (shard_*.c) in ${LIFTED_SRC}; wait until the lift finishes"
[ -s "${LIFTED_SRC}/dispatch_table.c" ] || die "missing or empty dispatch_table.c in ${LIFTED_SRC}; wait until the lift finishes"
for f in "${SHARDS[@]}"; do
    if [ ! -f "$f" ] || [ ! -s "$f" ]; then die "missing or empty lifted shard: $f"; fi
done

[ -d "${BAKED_SRC}" ] || die "baked directory not found: ${BAKED_SRC}"
for f in gamemd_baked.bin htesport_baked.bin manifest.json; do
    { [ -f "${BAKED_SRC}/$f" ] && [ -s "${BAKED_SRC}/$f" ]; } || die "missing or empty baked file: ${BAKED_SRC}/$f"
done

# shellcheck disable=SC2015 # die always exits.
[ -f "${SF_SRC}/source/include/softfloat.h" ] &&
    [ -f "${SF_SRC}/build/Linux-x86_64-GCC/Makefile" ] &&
    [ -f "${SF_SRC}/build/Linux-x86_64-GCC/platform.h" ] ||
    die "SoftFloat 3e sources not found in ${SF_SRC}; set RA2_SOFTFLOAT_SRC"

# Resolve symlinks even when the output directory does not exist yet.
OUT_DIR="$(python3 - "${OUT_DIR}" "${REPO_DIR}" "${LIFTED_ROOT}" "${BAKED_SRC}" "${SF_SRC}" <<'PY'
import os, sys
out = os.path.realpath(sys.argv[1])
repo = os.path.realpath(sys.argv[2])

def inside(path, parent):
    return path == parent or path.startswith(parent.rstrip(os.sep) + os.sep)

def fail(msg):
    print("error: " + msg, file=sys.stderr)
    sys.exit(1)

if inside(out, repo):
    fail("refusing to write game-derived data inside the repository: " + out)
p = out
while True:
    if os.path.exists(os.path.join(p, ".git")):
        fail("refusing to write game-derived data inside a Git working tree: " + out)
    parent = os.path.dirname(p)
    if parent == p:
        break
    p = parent
for src in sys.argv[3:]:
    s = os.path.realpath(src)
    if inside(out, s):
        fail("output directory is inside an input directory: " + out)
print(out)
PY
)"

verify_baked() {
    python3 - "$1" <<'PY'
import hashlib, json, os, sys
d = sys.argv[1]
try:
    with open(os.path.join(d, "manifest.json"), encoding="utf-8") as f:
        modules = json.load(f)["modules"]
    expected = {"gamemd-spawn.exe": "gamemd_baked.bin", "HTEsport.dll": "htesport_baked.bin"}
    for name, filename in expected.items():
        m = modules.get(name)
        if not isinstance(m, dict) or m.get("file") != filename:
            raise ValueError("manifest entry mismatch for " + name)
        h = hashlib.sha256()
        path = os.path.join(d, filename)
        with open(path, "rb") as f:
            for chunk in iter(lambda: f.read(1024 * 1024), b""):
                h.update(chunk)
        if h.hexdigest() != m.get("sha256") or os.path.getsize(path) != m.get("size_of_image"):
            raise ValueError("baked file does not match manifest: " + filename)
except Exception as e:
    print("error: invalid baked data in " + d + ": " + str(e), file=sys.stderr)
    sys.exit(1)
PY
}


verify_baked "$BAKED_SRC"

mkdir -p "$OUT_DIR"
STAGE="$(mktemp -d "$OUT_DIR/.pack.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
BUNDLE="$STAGE/ra2-mac-bundle"
mkdir -p "$BUNDLE/lifted/aarch64" "$BUNDLE/baked" "$BUNDLE/softfloat-3e/build/Linux-x86_64-GCC"

# Only source files at the top level; skip per-architecture build directories.
shopt -s nullglob
for f in "$LIFTED_SRC"/shard_*.c "$LIFTED_SRC"/dispatch_table.c "$LIFTED_SRC"/*.h; do
    [ -f "$f" ] || die "not a regular file: $f"
    cp "$f" "$BUNDLE/lifted/aarch64/"
done
shopt -u nullglob

for f in gamemd_baked.bin htesport_baked.bin manifest.json; do
    cp "$BAKED_SRC/$f" "$BUNDLE/baked/$f"
done
verify_baked "$BUNDLE/baked"

cp -R "$SF_SRC/source" "$BUNDLE/softfloat-3e/source"
for f in COPYING.txt README.md README.txt README.html; do
    if [ -f "$SF_SRC/$f" ]; then cp "$SF_SRC/$f" "$BUNDLE/softfloat-3e/"; fi
done
# SoftFloat build template only. Never package Linux object files or archives.
cp "$SF_SRC/build/Linux-x86_64-GCC/Makefile" "$SF_SRC/build/Linux-x86_64-GCC/platform.h" \
    "$BUNDLE/softfloat-3e/build/Linux-x86_64-GCC/"

if command -v sha256sum >/dev/null 2>&1; then
    HASH_CMD=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then
    HASH_CMD=(shasum -a 256)
else
    die "sha256sum or shasum is required"
fi

(
    cd "$BUNDLE"
    if [ -n "$(find . -type l -print)" ]; then
        die "symbolic links are not supported in the Mac bundle"
    fi
    LC_ALL=C find . -type f | LC_ALL=C sort | while IFS= read -r f; do
        "${HASH_CMD[@]}" "${f#./}"
    done > "$STAGE/SHA256SUMS"
    cp "$STAGE/SHA256SUMS" "$BUNDLE/SHA256SUMS"
    "${HASH_CMD[@]}" -c SHA256SUMS >/dev/null
)

NAME=ra2-mac-bundle.tar
tar -cf "$STAGE/$NAME" -C "$STAGE" ra2-mac-bundle
(
    cd "$STAGE"
    "${HASH_CMD[@]}" "$NAME" > "$NAME.sha256"
)
mv -f "$STAGE/$NAME" "$OUT_DIR/$NAME"
mv -f "$STAGE/$NAME.sha256" "$OUT_DIR/$NAME.sha256"

echo "Wrote $OUT_DIR/$NAME"
echo "Wrote $OUT_DIR/$NAME.sha256"
echo "Contains game-derived data. Do not commit or redistribute."
