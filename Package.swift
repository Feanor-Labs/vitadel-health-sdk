// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "VitadelHealth",
    platforms: [
        .iOS(.v16),
    ],
    products: [
        .library(name: "VitadelHealth", targets: ["VitadelHealth"]),
    ],
    targets: [
        .target(
            name: "VitadelHealth",
            resources: [.process("PrivacyInfo.xcprivacy")]
        ),
        .testTarget(
            name: "VitadelHealthTests",
            dependencies: ["VitadelHealth"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
