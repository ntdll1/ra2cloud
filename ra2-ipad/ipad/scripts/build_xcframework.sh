#!/usr/bin/env bash
# Build RA2AOT.xcframework for ios-arm64 and ios-arm64-simulator.
# Must run on macOS with Xcode. Does not generate lifted sources.
#
#   RA2_LIFTED_DIR      root directory; aarch64/ C sources if present, otherwise shared root C sources
#   RA2_BAKED_DIR       baked images; validated only, never embedded in the app
#   RA2_SOFTFLOAT_SRC   SoftFloat 3e source root
#   RA2_XCFRAMEWORK_OUT output directory
#   RA2_BUILD_JOBS      parallel jobs (default 2)
#   RA2_USE_LIFTED_STUB set to 1 to compile runtime/lifted_stub.c instead of lifted shards
#                       (skips RA2_LIFTED_DIR and RA2_BAKED_DIR requirements)
set -euo pipefail

if ! command -v xcrun >/dev/null 2>&1; then
    echo "error: xcrun not found. Run this script on macOS with Xcode installed." >&2
    exit 1
fi

die() { echo "error: $*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IPAD_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ROOT_DIR="$(cd "${IPAD_DIR}/.." && pwd)"

USE_LIFTED_STUB="${RA2_USE_LIFTED_STUB:-0}"
OUT_DIR="${RA2_XCFRAMEWORK_OUT:-${IPAD_DIR}/app/build-apple}"
DEPLOYMENT_TARGET="${RA2_IOS_DEPLOYMENT_TARGET:-16.0}"
JOBS="${RA2_BUILD_JOBS:-2}"
SF_DIR="${RA2_SOFTFLOAT_SRC:-${ROOT_DIR}/third_party/softfloat-3e}"

case "$JOBS" in
    ''|*[!0-9]*|0) die "RA2_BUILD_JOBS must be a positive integer: $JOBS" ;;
esac

if [ "${USE_LIFTED_STUB}" = "1" ]; then
    [ -s "${ROOT_DIR}/runtime/lifted_stub.c" ] || die "missing runtime/lifted_stub.c"
    LIFTED_FILES=("${ROOT_DIR}/runtime/lifted_stub.c")
    echo "Using runtime/lifted_stub.c (RA2_USE_LIFTED_STUB=1; skipping lifted shards and baked validation)" >&2
else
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

    [ -d "${LIFTED_SRC}" ] || die "lifted source directory not found: ${LIFTED_SRC}. Set RA2_LIFTED_DIR to the directory containing shard_*.c and dispatch_table.c."
    LIFTED_SRC="$(cd "${LIFTED_SRC}" && pwd)"

    shopt -s nullglob
    LIFTED_FILES=("${LIFTED_SRC}"/shard_*.c)
    shopt -u nullglob
    [ "${#LIFTED_FILES[@]}" -gt 0 ] || die "no shard_*.c in ${LIFTED_SRC}"
    [ -s "${LIFTED_SRC}/dispatch_table.c" ] || die "missing or empty dispatch_table.c in ${LIFTED_SRC}"
    LIFTED_FILES+=("${LIFTED_SRC}/dispatch_table.c")

    # Baked images are imported separately into the iPad's Documents/RA2.
    if [ -n "${RA2_BAKED_DIR:-}" ] || [ -d "${BAKED_SRC}" ]; then
        for f in gamemd_baked.bin htesport_baked.bin manifest.json; do
            [ -s "${BAKED_SRC}/$f" ] || die "missing or empty baked file: ${BAKED_SRC}/$f"
        done
        BAKED_SRC="$(cd "${BAKED_SRC}" && pwd)"
        echo "Baked images: ${BAKED_SRC} (not embedded; import separately through Files)"
    else
        echo "warning: baked directory ${BAKED_SRC} not found; baked images must be imported separately" >&2
    fi
fi

if [ ! -d "${SF_DIR}" ]; then
    [ -z "${RA2_SOFTFLOAT_SRC:-}" ] || die "SoftFloat 3e source directory not found: ${SF_DIR}"
    mkdir -p "${ROOT_DIR}/third_party"
    git clone --depth 1 https://github.com/ucb-bar/berkeley-softfloat-3.git "${SF_DIR}"
fi
SF_DIR="$(cd "${SF_DIR}" && pwd)"
SF_TEMPLATE="${SF_DIR}/build/Linux-x86_64-GCC"
[ -f "${SF_DIR}/source/include/softfloat.h" ] || die "SoftFloat headers not found in ${SF_DIR}"
[ -f "${SF_TEMPLATE}/Makefile" ] || die "SoftFloat Makefile not found in ${SF_TEMPLATE}"
[ -f "${SF_TEMPLATE}/platform.h" ] || die "SoftFloat platform.h not found in ${SF_TEMPLATE}"

mkdir -p "${OUT_DIR}"
OUT_DIR="$(cd "${OUT_DIR}" && pwd)"

# SoftFloat recipes pass through make and a shell.
check_recipe_text() {
    case "$1" in
        *'"'*|*'$'*|*[[:space:]]*) die "unsupported character or whitespace in SoftFloat build path: $1" ;;
    esac
}
check_recipe_text "$SF_DIR"

prepare_softfloat_dir() {
    local dst="$1"
    rm -rf "${dst}"
    mkdir -p "${dst}"
    # Copy only the build template, never host objects or host archives.
    tr -d '\r' < "${SF_TEMPLATE}/Makefile" > "${dst}/Makefile"
    cp "${SF_TEMPLATE}/platform.h" "${dst}/platform.h"
}

# Check architecture and OS platform of every object in a static archive.
verify_archive() {
    local archive="$1"
    local platform="$2"
    local lipo_out build_out members expected
    [ -s "$archive" ] || die "missing or empty archive: $archive"

    lipo_out="$(xcrun lipo -info "$archive")" || die "lipo failed: $archive"
    case "$lipo_out" in
        "Non-fat file: "*" is architecture: arm64") ;;
        *) die "$archive: expected only arm64; lipo reported: $lipo_out" ;;
    esac

    # Xcode 16+ vtool rejects .a archives; otool -l inspects every Mach-O member directly.
    # Mach-O PLATFORM_IOS = 2, PLATFORM_IOSSIMULATOR = 7 (otool prints either number or name).
    local want_num=""
    case "$platform" in
        IOS)          want_num="2" ;;
        IOSSIMULATOR) want_num="7" ;;
        *)            die "unsupported platform: $platform" ;;
    esac

    build_out="$(xcrun otool -l "$archive")" || die "otool failed: $archive"
    members="$(xcrun ar -t "$archive")" || die "ar failed: $archive"
    expected="$(printf '%s\n' "$members" | awk 'NF && $1 !~ /^__\.SYMDEF/ { n++ } END { print n+0 }')"

    printf '%s\n' "$build_out" | awk -v want="$platform" -v want_num="$want_num" -v archive="$archive" -v expected="$expected" '
        $1 == "cmd" {
            in_bv = ($2 == "LC_BUILD_VERSION")
            if ($2 ~ /^LC_VERSION_MIN_/) legacy++
        }
        in_bv && $1 == "platform" {
            count++
            got = toupper($2)
            if (got != want && got != want_num) {
                printf "error: %s: expected platform %s (%s), found %s\n", archive, want, want_num, $2 > "/dev/stderr"
                bad = 1
            }
            in_bv = 0
        }
        END {
            if (expected == 0 || count != expected || legacy > 0) {
                printf "error: %s: %d objects, %d LC_BUILD_VERSION platforms\n", archive, expected, count > "/dev/stderr"
                bad = 1
            }
            exit bad ? 1 : 0
        }' || die "archive verification failed: $archive"
    echo "Verified $archive: arm64 $platform"
}

build_slice() {
    local slice="$1"
    local sdk="$2"
    local target="$3"
    local platform="$4"
    local slice_dir="${OUT_DIR}/${slice}"
    local sdk_path cc ar libtool
    sdk_path="$(xcrun --sdk "${sdk}" --show-sdk-path)"
    cc="$(xcrun --sdk "${sdk}" --find clang)"
    ar="$(xcrun --sdk "${sdk}" --find ar)"
    libtool="$(xcrun --sdk "${sdk}" --find libtool)"

    rm -rf "${slice_dir}"
    mkdir -p "${slice_dir}/obj" "${slice_dir}/lifted"

    local common=(
        -target "${target}"
        -isysroot "${sdk_path}"
        -std=c11 -O2
        -DRA2_CTX_ASM
        -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN
        -I "${ROOT_DIR}/runtime"
        -I "${IPAD_DIR}"
        -I "${SF_DIR}/source/include"
    )

    echo "==> ${slice}: HAL"
    local hal_objs=()
    local src base
    for src in ra2_hal.c ra2_hal_video.c ra2_hal_audio.c ra2_hal_input.c; do
        base="${src%.c}"
        "${cc}" "${common[@]}" -c "${IPAD_DIR}/${src}" -o "${slice_dir}/obj/hal_${base}.o"
        hal_objs+=("${slice_dir}/obj/hal_${base}.o")
    done
    "${ar}" rcs "${slice_dir}/libra2_ipad_hal.a" "${hal_objs[@]}"

    echo "==> ${slice}: runtime"
    local rt_objs=()
    local rt_srcs=(
        dispatch.c x87_fpu.c win32_shim.c win32_dialog.c com_hle.c blowfish.c
        guest_threads.c ra2_log.c ra2_bridge_client.c
    )
    # loader.c owns main() and is intentionally excluded.
    # lifted_stub.c is only for builds without lifted shards.
    # ra2_ctx_ucontext.c is the Linux backend; Apple uses the assembly backend.
    # Formal library entry and the user_dir/game_dir overlay it depends on.
    [ -f "${ROOT_DIR}/runtime/ra2_aot.c" ] || die "missing runtime/ra2_aot.c"
    [ -f "${ROOT_DIR}/runtime/ra2_fs.c" ] || die "missing runtime/ra2_fs.c"
    rt_srcs+=(ra2_aot.c ra2_fs.c)
    for src in "${rt_srcs[@]}"; do
        base="${src%.c}"
        "${cc}" "${common[@]}" -c "${ROOT_DIR}/runtime/${src}" -o "${slice_dir}/obj/rt_${base}.o"
        rt_objs+=("${slice_dir}/obj/rt_${base}.o")
    done
    "${cc}" "${common[@]}" -c "${ROOT_DIR}/runtime/ra2_ctx_aarch64.S" -o "${slice_dir}/obj/rt_ra2_ctx_aarch64.o"
    rt_objs+=("${slice_dir}/obj/rt_ra2_ctx_aarch64.o")
    "${ar}" rcs "${slice_dir}/libra2_runtime.a" "${rt_objs[@]}"

    echo "==> ${slice}: SoftFloat"
    local sf_build="${slice_dir}/softfloat"
    prepare_softfloat_dir "${sf_build}"
    check_recipe_text "$cc"
    check_recipe_text "$ar"
    check_recipe_text "$sdk_path"
    # 8086-SSE selects the guest x86 SSE floating-point semantics.
    # The code is portable C; no x86 instruction-set flags are used.
    local sf_opts="-DSOFTFLOAT_ROUND_ODD -DINLINE_LEVEL=5 -DSOFTFLOAT_FAST_DIV32TO16 -DSOFTFLOAT_FAST_DIV64TO32"
    local sf_cflags="-target ${target} -isysroot \"${sdk_path}\" -c -Werror-implicit-function-declaration -DSOFTFLOAT_FAST_INT64 -DLITTLEENDIAN ${sf_opts} -I. -I\"${SF_DIR}/source/8086-SSE\" -I\"${SF_DIR}/source/include\" -O2"
    local sf_make=(
        "SOURCE_DIR=${SF_DIR}/source"
        "SPECIALIZE_TYPE=8086-SSE"
        "SOFTFLOAT_OPTS=${sf_opts}"
        "CC=${cc}"
        "AR=${ar}"
        "CFLAGS="
        "CPPFLAGS="
        "LDFLAGS="
        "COMPILE_C=\"${cc}\" ${sf_cflags} -o \$@"
        "MAKELIB=\"${ar}\" crs \$@"
    )
    echo "SoftFloat make -C ${sf_build}"
    echo "  CC=${cc}"
    echo "  AR=${ar}"
    echo "  effective CFLAGS=${sf_cflags}"

    env -u MAKEFLAGS -u MFLAGS -u MAKEOVERRIDES -u MAKEFILES \
        make -C "${sf_build}" -j"${JOBS}" "${sf_make[@]}" softfloat.a
    cp "${sf_build}/softfloat.a" "${slice_dir}/softfloat.a"
    rm -rf "${sf_build}"

    echo "==> ${slice}: lifted"
    # shellcheck disable=SC2016 # The inner shell expands these arguments.
    printf '%s\n' "${LIFTED_FILES[@]}" | xargs -P "${JOBS}" -I{} bash -c '
        f="$1"
        b="$(basename "$f" .c)"
        out="$2"
        shift 2
        "$@" -c "$f" -o "${out}/${b}.o"
    ' _ {} "${slice_dir}/lifted" "${cc}" "${common[@]}" -Wno-unused-label -Wno-unused-variable -Wno-parentheses-equality
    "${ar}" rcs "${slice_dir}/libra2_lifted.a" "${slice_dir}"/lifted/*.o

    echo "==> ${slice}: verify component archives"
    local archive
    for archive in "${slice_dir}/libra2_ipad_hal.a" "${slice_dir}/libra2_runtime.a" "${slice_dir}/softfloat.a" "${slice_dir}/libra2_lifted.a"; do
        verify_archive "$archive" "$platform"
    done

    echo "==> ${slice}: combine"
    "${libtool}" -static -o "${slice_dir}/libra2_aot.a" \
        "${slice_dir}/libra2_ipad_hal.a" \
        "${slice_dir}/libra2_runtime.a" \
        "${slice_dir}/softfloat.a" \
        "${slice_dir}/libra2_lifted.a"
    verify_archive "${slice_dir}/libra2_aot.a" "$platform"
}

rm -rf "${OUT_DIR}/RA2AOT.xcframework"
build_slice "ios-arm64" "iphoneos" "arm64-apple-ios${DEPLOYMENT_TARGET}" "IOS"
build_slice "ios-arm64-simulator" "iphonesimulator" "arm64-apple-ios${DEPLOYMENT_TARGET}-simulator" "IOSSIMULATOR"

HEADERS_DIR="${OUT_DIR}/headers"
rm -rf "${HEADERS_DIR}"
mkdir -p "${HEADERS_DIR}"
cp "${IPAD_DIR}"/ra2_hal.h "${IPAD_DIR}"/ra2_hal_video.h "${IPAD_DIR}"/ra2_hal_audio.h "${IPAD_DIR}"/ra2_hal_input.h "${HEADERS_DIR}/"
cp "${ROOT_DIR}/runtime/ra2_aot.h" "${ROOT_DIR}/runtime/ra2_bridge_client.h" "${ROOT_DIR}/runtime/ra2_ctx.h" "${HEADERS_DIR}/"

rm -rf "${OUT_DIR}/RA2AOT.xcframework"
xcodebuild -create-xcframework \
    -library "${OUT_DIR}/ios-arm64/libra2_aot.a" -headers "${HEADERS_DIR}" \
    -library "${OUT_DIR}/ios-arm64-simulator/libra2_aot.a" -headers "${HEADERS_DIR}" \
    -output "${OUT_DIR}/RA2AOT.xcframework"

echo "Wrote ${OUT_DIR}/RA2AOT.xcframework"
