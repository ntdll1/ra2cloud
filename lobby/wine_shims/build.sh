#!/bin/bash
# Build the lobby-side Wine builtin htesport.dll (32-bit PE Wine builtin DLL) with Redis AUTH support.
# Output: i386-windows/htesport.dll  (contains the "Wine builtin DLL" DOS stub marker)
# Requires the patched Wine 10.0 at /opt/wine-10.0 (or set WINE_PREFIX) and mingw-w64 (i686-w64-mingw32-gcc).
set -euo pipefail
cd "$(dirname "$0")"
WINE_PREFIX=${WINE_PREFIX:-/opt/wine-10.0}
WINEGCC=${WINEGCC:-$WINE_PREFIX/bin/winegcc}
WINEBUILD=${WINEBUILD:-$WINE_PREFIX/bin/winebuild}
mkdir -p i386-windows
"$WINEGCC" -b i686-w64-mingw32 -Wall -Wextra -shared htesport_shim.c htesport.spec -o i386-windows/htesport.dll -lws2_32
"$WINEBUILD" --builtin i386-windows/htesport.dll
rm -f i386-windows/htesport.dll.so
ls -la i386-windows/htesport.dll
file i386-windows/htesport.dll
