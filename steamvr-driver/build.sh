#!/usr/bin/env bash
set -euo pipefail

driver_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$driver_dir/.."
exec zig build drivers -Doptimize=safe --prefix "$driver_dir/build" --prefix-lib-dir . "$@"
