#!/bin/sh
# Tests the app in a disposable macOS VM with the shared runner of macOS Hub:
#   scripts/vm-test.sh setup | doctor | run [--candidate PATH] | functional [--candidate PATH] | open [--candidate PATH]
# MACOS_HUB names the checkout of the hub when it is in another place.
set -e

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
HUB=${MACOS_HUB:-$HOME/work/github/ihororlovskyi/macos-aiassist}

if [ ! -f "$HUB/vm/vmtest.py" ]; then
  cat >&2 <<EOF
Not started: no VM runner of macOS Hub in $HUB.
1. Clone it (a private repository, the account needs access):
   git clone git@github.com:ihororlovskyi/macos-aiassist.git "$HUB"
   or name an existing checkout: export MACOS_HUB=<path>
2. Run: scripts/vm-test.sh setup
Nothing was replaced by a default, and no password is needed at any step.
EOF
  exit 2
fi
exec python3 "$HUB/vm/vmtest.py" --app minimon --repo "$ROOT" "$@"
