#!/bin/bash
# Links `fleetbar`, the CLI agents use to decide where to run work, into
# ~/.local/bin (or $FLEETBAR_BIN_DIR). It is the app's own binary: started
# as `fleetbar` it never starts the menu bar app, and it reads the running
# app's snapshot over its socket. Usage: scripts/install-cli.sh [APP]
set -euo pipefail

cd "$(dirname "$0")/.."

app="${1:-$PWD/build/FleetBar.app}"
binary="$app/Contents/MacOS/FleetBar"
bin="${FLEETBAR_BIN_DIR:-$HOME/.local/bin}"
if [ ! -x "$binary" ]; then
    echo "install-cli: no $binary; run scripts/make-app.sh first" >&2
    exit 1
fi
mkdir -p "$bin"
ln -sfn "$binary" "$bin/fleetbar"
echo "$bin/fleetbar -> $binary"
case ":$PATH:" in
    *":$bin:"*) ;;
    *) echo "install-cli: $bin is not on PATH" >&2 ;;
esac
