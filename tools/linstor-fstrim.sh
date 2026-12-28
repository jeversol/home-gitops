#!/usr/bin/env bash
set -Eeuo pipefail

# Keep manual and scheduled trims on the same safety checks.
exec bash "$(dirname "$0")/../infrastructure/piraeus/linstor-fstrim.sh" "$@"
