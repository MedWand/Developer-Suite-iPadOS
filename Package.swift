// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MedWandSDK",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "MedWandSDK", targets: ["MedWandSDKGlue"])
    ],
    dependencies: [],
    targets: [
        .binaryTarget(name: "MedWandSDKBinary", path: "Frameworks/MedWandSDK.xcframework"),
        .target(
            name: "MedWandSDKGlue",
            dependencies: ["MedWandSDKBinary"],
            path: "Sources/MedWandSDKGlue"
        )
    ]
)
