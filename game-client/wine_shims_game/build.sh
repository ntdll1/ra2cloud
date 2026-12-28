#!/bin/bash
# Build the empty-stub Wine builtin binkw64.dll (32-bit PE Wine builtin DLL) used by the game-side prefix.
# Output: i386-windows/binkw64.dll  (contains the "Wine builtin DLL" DOS stub marker)
# Requires the patched Wine 10.0 at /opt/wine-10.0 (or set WINE_PREFIX) and mingw-w64 (i686-w64-mingw32-gcc).
set -euo pipefail
cd "$(dirname "$0")"
WINE_PREFIX=${WINE_PREFIX:-/opt/wine-10.0}
WINEGCC=${WINEGCC:-$WINE_PREFIX/bin/winegcc}
WINEBUILD=${WINEBUILD:-$WINE_PREFIX/bin/winebuild}
mkdir -p i386-windows
"$WINEGCC" -b i686-w64-mingw32 -Wall -Wextra -shared binkw64_shim.c binkw64.spec -o i386-windows/binkw64.dll
"$WINEBUILD" --builtin i386-windows/binkw64.dll
rm -f i386-windows/binkw64.dll.so
ls -la i386-windows/binkw64.dll
file i386-windows/binkw64.dll
