#!/bin/sh
# Tests the app in a disposable macOS VM. Everything it needs is in scripts/vm, see scripts/vm/README.md.
#   scripts/vm-test.sh setup | doctor | run | functional | open | prepare, --help for the options
set -e

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
exec python3 "$ROOT/scripts/vm/vmtest.py" "$@"
