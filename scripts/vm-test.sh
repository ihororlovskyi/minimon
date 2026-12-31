#!/bin/sh
# Tests the app in a disposable macOS VM. Everything it needs is in scripts/vm, see scripts/vm/README.md.
#   scripts/vm-test.sh setup | doctor | run | functional | open | prepare, --help for the options
#   scripts/vm-test.sh shared status | join | smoke | remove: one VM with several apps, for quick tests
set -e

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
if [ "${1:-}" = shared ]; then
  shift
  exec python3 "$ROOT/scripts/vm/shared.py" "$@"
fi
exec python3 "$ROOT/scripts/vm/vmtest.py" "$@"
