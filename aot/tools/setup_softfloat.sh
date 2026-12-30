#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SF_DIR="${ROOT_DIR}/third_party/softfloat-3e"
ARCH="${1:-all}"

mkdir -p "${ROOT_DIR}/third_party"
if [ ! -d "${SF_DIR}" ]; then
    git clone --depth 1 https://github.com/ucb-bar/berkeley-softfloat-3.git "${SF_DIR}"
fi

build_x86_64() {
    make -C "${SF_DIR}/build/Linux-x86_64-GCC" -j"$(nproc)" SPECIALIZE_TYPE=8086-SSE
}

build_aarch64() {
    local dst="${SF_DIR}/build/Linux-AArch64-GCC"
    if [ ! -d "${dst}" ]; then
        cp -r "${SF_DIR}/build/Linux-x86_64-GCC" "${dst}"
        sed -i 's/^  gcc -c/  aarch64-linux-gnu-gcc -c/; s/^MAKELIB = ar/MAKELIB = aarch64-linux-gnu-ar/' "${dst}/Makefile"
        make -C "${dst}" clean
    fi
    make -C "${dst}" -j"$(nproc)" SPECIALIZE_TYPE=8086-SSE
}

case "${ARCH}" in
    x86_64)  build_x86_64 ;;
    aarch64) build_aarch64 ;;
    all)
        build_x86_64
        if command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
            build_aarch64
        fi
        ;;
    *)
        echo "Usage: $0 [x86_64|aarch64|all]" >&2
        exit 1
        ;;
esac
