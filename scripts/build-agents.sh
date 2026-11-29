#!/bin/bash
# Builds fleetbar-agent for every platform FleetBar installs it on and puts
# them in DIR, named by platform (fleetbar-agent-darwin-arm64,
# fleetbar-agent-linux-x86_64, fleetbar-agent-linux-aarch64). Without DIR
# they go next to the release binary, where an unbundled FleetBar (and
# --bench) looks for them. Usage: scripts/build-agents.sh [DIR]
#
# The Linux agents are static (musl) binaries from the Static Linux SDK,
# which needs the swift.org toolchain of the same version (Xcode's cannot
# use it), installed for this user only:
#   installer -pkg swift-6.4.3-RELEASE-osx.pkg -target CurrentUserHomeDirectory
#   ~/Library/Developer/Toolchains/swift-6.4.3-RELEASE.xctoolchain/usr/bin/swift sdk install \
#     https://download.swift.org/swift-6.4.3-release/static-sdk/swift-6.4.3-RELEASE/swift-6.4.3-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz \
#     --checksum 529e6982974de78793c8348c1459105a772f54b464a51edf074e5b9c4bfe7c73
# The native build system is used for them: SwiftBuild links the
# macOS-only dependencies (MachineStatus, Foundation, ICU) into the Linux
# binary as well, 57 MB instead of 12.
set -euo pipefail

cd "$(dirname "$0")/.."

out="${1:-$(swift build -c release --show-bin-path)/agents}"
mkdir -p "$out"

swift build -c release --product fleetbar-agent
cp "$(swift build -c release --show-bin-path)/fleetbar-agent" "$out/fleetbar-agent-darwin-arm64"

toolchain="${FLEETBAR_LINUX_TOOLCHAIN:-$HOME/Library/Developer/Toolchains/swift-6.4.3-RELEASE.xctoolchain}"
if [ ! -x "$toolchain/usr/bin/swift" ]; then
    echo "build-agents: no swift.org toolchain at $toolchain; the Linux agents are left out" >&2
else
    for arch in x86_64 aarch64; do
        "$toolchain/usr/bin/swift" build -c release --build-system native \
            --swift-sdk "$arch-swift-linux-musl" --product fleetbar-agent \
            --scratch-path .build/linux -Xswiftc -gnone -Xlinker --strip-all 2>&1 \
            | grep -v "'--build-system native' has been deprecated" || true
        cp ".build/linux/$arch-swift-linux-musl/release/fleetbar-agent" "$out/fleetbar-agent-linux-$arch"
    done
fi

# The Mac's agent must say the version this FleetBar expects.
expected="$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' Sources/FleetBarAgentKit/AgentProtocol.swift)"
"$out/fleetbar-agent-darwin-arm64" version | grep -q "\"version\":\"$expected\"" \
    || { echo "build-agents: the Mac agent does not report $expected" >&2; exit 1; }

ls -l "$out"/fleetbar-agent-*
