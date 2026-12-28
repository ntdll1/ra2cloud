#!/usr/bin/env bash
# Build RA2AOT.xcframework for ios-arm64 and ios-arm64-simulator.
# Must run on macOS with Xcode. Does not generate lifted sources.
set -euo pipefail

if ! command -v xcrun >/dev/null 2>&1; then
    echo "error: xcrun not found. Run this script on macOS with Xcode installed." >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IPAD_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ROOT_DIR="$(cd "${IPAD_DIR}/.." && pwd)"

LIFTED_SRC="${RA2_LIFTED_DIR:-/workspace/ra2-build/lifted}"
OUT_DIR="${RA2_XCFRAMEWORK_OUT:-${IPAD_DIR}/app/build-apple}"
DEPLOYMENT_TARGET="${RA2_IOS_DEPLOYMENT_TARGET:-16.0}"
JOBS="${RA2_BUILD_JOBS:-2}"
SF_DIR="${ROOT_DIR}/third_party/softfloat-3e"

if [ ! -d "${LIFTED_SRC}" ]; then
    echo "error: lifted source directory not found: ${LIFTED_SRC}" >&2
    echo "Set RA2_LIFTED_DIR to the directory containing shard_*.c and dispatch_table.c." >&2
    exit 1
fi

shopt -s nullglob
LIFTED_FILES=("${LIFTED_SRC}"/shard_*.c)
if [ -f "${LIFTED_SRC}/dispatch_table.c" ]; then
    LIFTED_FILES+=("${LIFTED_SRC}/dispatch_table.c")
fi
shopt -u nullglob
if [ "${#LIFTED_FILES[@]}" -eq 0 ]; then
    echo "error: no shard_*.c or dispatch_table.c in ${LIFTED_SRC}" >&2
    exit 1
fi

mkdir -p "${ROOT_DIR}/third_party"
if [ ! -d "${SF_DIR}" ]; then
    git clone --depth 1 https://github.com/ucb-bar/berkeley-softfloat-3.git "${SF_DIR}"
fi

prepare_softfloat_dir() {
    local name="$1"
    local dst="${SF_DIR}/build/${name}"
    if [ ! -d "${dst}" ]; then
        cp -R "${SF_DIR}/build/Linux-x86_64-GCC" "${dst}"
        # BSD sed requires a backup suffix for -i.
        sed -i '' $'s/\r$//' "${dst}/Makefile"
    fi
}

prepare_softfloat_dir "Apple-ios-arm64"
prepare_softfloat_dir "Apple-ios-arm64-simulator"

build_slice() {
    local slice="$1"
    local sdk="$2"
    local target="$3"
    local sf_name="$4"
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
        dispatch.c x87_fpu.c win32_shim.c com_hle.c blowfish.c
        guest_threads.c ra2_log.c ra2_bridge_client.c
    )
    # loader.c owns main() and is intentionally excluded.
    # lifted_stub.c is only for builds without lifted shards.
    # ra2_ctx_ucontext.c is the Linux backend; Apple uses the assembly backend.
    if [ -f "${ROOT_DIR}/runtime/ra2_aot.c" ]; then
        rt_srcs+=(ra2_aot.c)
    fi
    for src in "${rt_srcs[@]}"; do
        base="${src%.c}"
        "${cc}" "${common[@]}" -c "${ROOT_DIR}/runtime/${src}" -o "${slice_dir}/obj/rt_${base}.o"
        rt_objs+=("${slice_dir}/obj/rt_${base}.o")
    done
    "${cc}" "${common[@]}" -c "${ROOT_DIR}/runtime/ra2_ctx_aarch64.S" -o "${slice_dir}/obj/rt_ra2_ctx_aarch64.o"
    rt_objs+=("${slice_dir}/obj/rt_ra2_ctx_aarch64.o")
    "${ar}" rcs "${slice_dir}/libra2_runtime.a" "${rt_objs[@]}"

    echo "==> ${slice}: SoftFloat"
    local sf_build="${SF_DIR}/build/${sf_name}"
    make -C "${sf_build}" -j"${JOBS}" SPECIALIZE_TYPE=8086-SSE \
        COMPILE_C="${cc} -target ${target} -isysroot ${sdk_path} -c -Werror-implicit-function-declaration -DSOFTFLOAT_FAST_INT64 -DSOFTFLOAT_ROUND_ODD -DINLINE_LEVEL=5 -DSOFTFLOAT_FAST_DIV32TO16 -DSOFTFLOAT_FAST_DIV64TO32 -I. -I../../source/8086-SSE -I../../source/include -O2 -o \$@"
    cp "${sf_build}/softfloat.a" "${slice_dir}/softfloat.a"

    echo "==> ${slice}: lifted"
    printf '%s\n' "${LIFTED_FILES[@]}" | xargs -P "${JOBS}" -I{} bash -c '
        f="$1"
        b="$(basename "$f" .c)"
        out="$2"
        shift 2
        "$@" -c "$f" -o "${out}/${b}.o"
    ' _ {} "${slice_dir}/lifted" "${cc}" "${common[@]}" -Wno-unused-label -Wno-unused-variable
    "${ar}" rcs "${slice_dir}/libra2_lifted.a" "${slice_dir}"/lifted/*.o

    echo "==> ${slice}: combine"
    "${libtool}" -static -o "${slice_dir}/libra2_aot.a" \
        "${slice_dir}/libra2_ipad_hal.a" \
        "${slice_dir}/libra2_runtime.a" \
        "${slice_dir}/softfloat.a" \
        "${slice_dir}/libra2_lifted.a"
}

build_slice "ios-arm64" "iphoneos" "arm64-apple-ios${DEPLOYMENT_TARGET}" "Apple-ios-arm64"
build_slice "ios-arm64-simulator" "iphonesimulator" "arm64-apple-ios${DEPLOYMENT_TARGET}-simulator" "Apple-ios-arm64-simulator"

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
