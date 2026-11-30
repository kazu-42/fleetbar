#!/bin/bash
# Builds FleetBar in release mode and assembles build/FleetBar.app, with the
# servers' agents and the fleetbar skill in its Resources, the fleetbar CLI in its Helpers, and an
# ad-hoc signature. Usage: scripts/make-app.sh
set -euo pipefail

cd "$(dirname "$0")/.."

swift build -c release --product FleetBar
swift build -c release --product fleetbar-cli
products="$(swift build -c release --show-bin-path)"

app=build/FleetBar.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers"
cp "$products/FleetBar" "$app/Contents/MacOS/FleetBar"
# The agents' CLI without the UI frameworks (scripts/install-cli.sh links it).
cp "$products/fleetbar-cli" "$app/Contents/Helpers/fleetbar"
cp Support/Info.plist "$app/Contents/Info.plist"
# The servers' agents, which FleetBar installs over ssh (see build-agents.sh).
scripts/build-agents.sh "$app/Contents/Resources/agents"
# The fleetbar skill, which FleetBar copies into the servers' skill folders.
mkdir -p "$app/Contents/Resources/skills"
cp -R skills/fleetbar "$app/Contents/Resources/skills/fleetbar"
plutil -lint "$app/Contents/Info.plist" >/dev/null

codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"

echo "$app"
