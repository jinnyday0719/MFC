// swift-tools-version: 6.0

import PackageDescription
import Foundation

let helperBuild = ProcessInfo.processInfo.environment["BUILD_NUMBER"] ?? "0"

let package = Package(
    name: "MFC",
    platforms: [
        .macOS("27.0")
    ],
    products: [
        .library(name: "MFCCore", targets: ["FanCtlCore"]),
        .executable(name: "mfc", targets: ["FanCtlMenuBar"]),
        .executable(name: "mfc-helper", targets: ["FanCtlHelper"])
    ],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0")],
    targets: [
        .target(
            name: "FanCtlPrivilegeBridge",
            linkerSettings: [.linkedFramework("Security"), .linkedFramework("ServiceManagement")]
        ),
        .target(
            name: "FanCtlSMCWrite",
            cSettings: [.define("FCTL_HELPER_VERSION", to: "\"\(helperBuild)\"")],
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("Security")]
        ),
        .target(
            name: "FanCtlCore",
            linkerSettings: [
                .linkedFramework("IOKit")
            ]
        ),
        .target(
            name: "FanCtlHelperXPC"
        ),
        .executableTarget(
            name: "FanCtlMenuBar",
            dependencies: ["FanCtlCore", "FanCtlHelperXPC", "FanCtlPrivilegeBridge", .product(name: "Sparkle", package: "Sparkle")],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("IOKit"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .executableTarget(
            name: "FanCtlHelper",
            dependencies: ["FanCtlSMCWrite"],
            linkerSettings: [
                .linkedFramework("Security")
            ]
        ),
        .testTarget(
            name: "MFCCoreTests",
            dependencies: ["FanCtlCore"],
            path: "Tests/MFCCoreTests"
        ),
        .testTarget(
            name: "FanCtlHelperXPCTests",
            dependencies: ["FanCtlHelperXPC", "FanCtlSMCWrite"]
        ),
        .testTarget(
            name: "FanCtlMenuBarTests",
            dependencies: ["FanCtlMenuBar"]
        )
    ]
)
