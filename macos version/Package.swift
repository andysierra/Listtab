// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ListTab",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "ListTab", path: "Sources/ListTab",
            // SkyLight (privado): _SLPSSetFrontProcessWithOptions / SLPSPostEventRecordTo para
            // saltar a ventanas de otros Spaces.
            linkerSettings: [.unsafeFlags(["-F/System/Library/PrivateFrameworks", "-framework", "SkyLight"])]
        )
    ]
)
