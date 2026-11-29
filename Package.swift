// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "FleetBar",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "FleetBar", targets: ["FleetBar"]),
    ],
    dependencies: [
        .package(path: "Vendor/Rayon/Foundation/MachineStatus"),
    ],
    targets: [
        .target(
            name: "FleetBarCore",
            dependencies: [
                .product(name: "MachineStatus", package: "MachineStatus"),
            ]
        ),
        .executableTarget(
            name: "FleetBar",
            dependencies: ["FleetBarCore"]
        ),
        // The app's views, which need a window and the main thread.
        .testTarget(
            name: "FleetBarTests",
            dependencies: ["FleetBar", "FleetBarCore"]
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
