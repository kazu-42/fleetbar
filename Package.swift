// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "FleetBar",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "FleetBar", targets: ["FleetBar"]),
        // FleetBar's reader on a server: Linux (built with the Static Linux
        // SDK, see scripts/build-agents.sh) or macOS.
        .executable(name: "fleetbar-agent", targets: ["FleetBarAgent"]),
        // What agents run to decide where to place work (docs/agents.md),
        // as Contents/Helpers/fleetbar in the app. Not "fleetbar" here: on
        // a case-insensitive disk that is the app's own "FleetBar".
        .executable(name: "fleetbar-cli", targets: ["FleetBarCLI"]),
    ],
    dependencies: [
        .package(path: "Vendor/Rayon/Foundation/MachineStatus"),
    ],
    targets: [
        // The agent's protocol and its Linux reader: no dependency, so it
        // builds for Linux as well as for the Mac.
        .target(name: "FleetBarAgentKit"),
        .target(
            name: "FleetBarCore",
            dependencies: [
                "FleetBarAgentKit",
                .product(name: "MachineStatus", package: "MachineStatus"),
            ]
        ),
        .executableTarget(
            name: "FleetBarAgent",
            dependencies: [
                "FleetBarAgentKit",
                // A Mac's agent reads it as This Mac is read.
                .target(name: "FleetBarCore", condition: .when(platforms: [.macOS])),
            ]
        ),
        .executableTarget(
            name: "FleetBar",
            dependencies: ["FleetBarCore"]
        ),
        // `fleetbar` (status, pick, hosts, doctor) without the UI frameworks.
        .executableTarget(
            name: "FleetBarCLI",
            dependencies: ["FleetBarCore"]
        ),
        // The app's views, which need a window and the main thread.
        .testTarget(
            name: "FleetBarTests",
            dependencies: ["FleetBar", "FleetBarCore"]
        ),
        .testTarget(
            name: "FleetBarAgentKitTests",
            dependencies: ["FleetBarAgentKit"]
        ),
        .testTarget(
            name: "FleetBarCoreTests",
            dependencies: [
                "FleetBarCore",
                .product(name: "MachineStatus", package: "MachineStatus"),
            ]
        ),
    ]
)
