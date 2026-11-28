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
        .testTarget(
            name: "FleetBarCoreTests",
            dependencies: [
                "FleetBarCore",
                .product(name: "MachineStatus", package: "MachineStatus"),
            ]
        ),
    ]
)
