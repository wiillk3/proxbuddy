#!/bin/bash
# Adapt the Iceman pyscripts tree for in-process CPython on iOS.
#
#   scripts/install_ios_pyscripts.sh <pyscripts-dir>
#
# Called by build_pm3_ios.sh right after it copies pyscripts/ from the Iceman
# clone. Safe to run again on an already-patched tree.
#
# 1. Installs patches/pyscripts/pm3_resources_ios.py.
# 2. Appends a hook to pm3_resources.py so that, on iOS only, find_tool() and
#    subprocess.run() run the helper tools in-process (see that module).
# 3. findbits.py: os._exit() -> sys.exit() (defense in depth; cmdscript.c
#    also maps os._exit to SystemExit).
set -euo pipefail

DEST="${1:?usage: $0 <pyscripts-dir>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SHIM="$ROOT/patches/pyscripts/pm3_resources_ios.py"
MARKER="# ProxBuddy iOS hook"

[ -d "$DEST" ] || { echo "ERROR: $DEST is not a directory" >&2; exit 1; }

echo "==> Installing iOS Python shim into $DEST..."
cp "$SHIM" "$DEST/pm3_resources_ios.py"

RES="$DEST/pm3_resources.py"
if [ ! -f "$RES" ]; then
    echo "ERROR: $RES not found — upstream layout changed; the iOS tool shim cannot hook in." >&2
    exit 1
fi
if ! grep -qF "$MARKER" "$RES"; then
    cat >> "$RES" <<EOF

$MARKER: helper tools run in-process (no fork/exec on iOS).
import sys as _pb_sys
if _pb_sys.platform == "ios":
    from pm3_resources_ios import find_tool, install as _pb_install
    _pb_install()
EOF
    echo "    Hooked pm3_resources.py"
fi

FINDBITS="$DEST/findbits.py"
if [ -f "$FINDBITS" ] && grep -q 'os._exit(True)' "$FINDBITS"; then
    echo "    Patching findbits.py os._exit -> sys.exit"
    sed -i.bak 's/os\._exit(True)/sys.exit(1)/' "$FINDBITS"
    rm -f "$FINDBITS.bak"
fi
