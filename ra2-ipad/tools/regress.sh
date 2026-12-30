#!/usr/bin/env bash
# Configurable 0-OOS regression. See --help for usage.
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
exec python3 -B "$here/regress.py" "$@"
