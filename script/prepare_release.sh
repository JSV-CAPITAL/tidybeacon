#!/bin/bash
# The local candidate workflow never launches the app or contacts GitHub.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
export GIT_OPTIONAL_LOCKS=0 LC_ALL=C
case "$#:${1:-}" in
  0:|2:--reuse) ;;
  *) echo "Usage: $0 [--reuse /absolute/path/to/active/run]" >&2; exit 2 ;;
esac
exec python3 -IB script/release.py "$@"
