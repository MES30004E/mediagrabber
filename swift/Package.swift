// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MorganBackendClient",
    platforms: [.macOS(.v12)],
    products: [
        .library(name: "MorganBackendClient", targets: ["MorganBackendClient"]),
        .executable(name: "MediaGrabber", targets: ["MediaGrabber"])
    ],
    targets: [
        .target(name: "MorganBackendClient"),
        .target(name: "MediaGrabberPOSIX"),
        .executableTarget(name: "MediaGrabber", dependencies: ["MorganBackendClient", "MediaGrabberPOSIX"]),
        .testTarget(name: "MediaGrabberTests", dependencies: ["MediaGrabber"]),
        .testTarget(name: "MorganBackendClientTests", dependencies: ["MorganBackendClient"],
                    resources: [.copy("Fixtures")])
    ]
)
