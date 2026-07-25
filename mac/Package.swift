// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RmMirror",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "RmMirror",
            resources: [
                // The armv7 agent binary, pushed to the tablet's tmpfs at
                // connect time. Built by ../build.sh before this target.
                .copy("Resources/rm-agent")
            ]
        )
    ]
)
