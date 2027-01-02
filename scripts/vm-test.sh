#!/bin/sh
# Tests the app in a macOS VM that it shares with other apps. Everything it needs is in scripts/vm, see scripts/vm/README.md.
#   scripts/vm-test.sh setup | doctor | status | run | functional | open | prepare, --help for the options
set -e

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
exec python3 "$ROOT/scripts/vm/vmtest.py" "$@"
