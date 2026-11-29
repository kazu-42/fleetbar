#!/bin/bash
# Builds FleetBar in release mode and assembles build/FleetBar.app, with the
# servers' agents in its Resources, and an ad-hoc signature. Usage: scripts/make-app.sh
set -euo pipefail

cd "$(dirname "$0")/.."

swift build -c release --product FleetBar
binary="$(swift build -c release --show-bin-path)/FleetBar"

app=build/FleetBar.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/FleetBar"
cp Support/Info.plist "$app/Contents/Info.plist"
# The servers' agents, which FleetBar installs over ssh (see build-agents.sh).
scripts/build-agents.sh "$app/Contents/Resources/agents"
plutil -lint "$app/Contents/Info.plist" >/dev/null

codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"

echo "$app"
