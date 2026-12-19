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
        .systemLibrary(name: "MediaGrabberSQLite"),
        .executableTarget(name: "MediaGrabber", dependencies: ["MorganBackendClient", "MediaGrabberPOSIX", "MediaGrabberSQLite"]),
        .testTarget(name: "MediaGrabberTests", dependencies: ["MediaGrabber", "MediaGrabberSQLite"]),
        .testTarget(name: "MorganBackendClientTests", dependencies: ["MorganBackendClient"],
                    resources: [.copy("Fixtures")])
    ]
)
