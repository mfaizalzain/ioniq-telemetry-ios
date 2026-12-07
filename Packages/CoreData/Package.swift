// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CorePersistence",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CorePersistence", targets: ["CorePersistence"])
    ],
    dependencies: [
        .package(path: "../CoreDomain")
    ],
    targets: [
        .target(
            name: "CorePersistence",
            dependencies: ["CoreDomain"],
            path: "Sources/CoreData",
            linkerSettings: [.linkedFramework("MapKit")]
        ),
        .testTarget(
            name: "CoreDataTests",
            dependencies: ["CorePersistence"],
            path: "Tests/CoreDataTests",
            // The golden backup fixture is byte-identical to the copy in the Android
            // repo's core-data test resources; both suites decode it so the shared
            // format cannot drift on one platform without a test failing.
            resources: [.copy("Fixtures")]
        )
    ]
)
