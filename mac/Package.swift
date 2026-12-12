// swift-tools-version: 6.0
// FIPS VNC for Mac (MVP). Build core first: (cd ../core && cargo build --release)
import PackageDescription

let package = Package(
    name: "FipsVNC",
    platforms: [.macOS(.v14)],
    dependencies: [
        // MIT. Upstream is archived; pinned to its last commit.
        .package(url: "https://github.com/royalapplications/royalvnc.git", revision: "090b96eddeee183e9fec293c5cd881d302a4349d"),
    ],
    targets: [
        .target(
            name: "CFipsVNC",
            linkerSettings: [
                .unsafeFlags(["-L../core/target/release"]),
                .linkedLibrary("fipsvnc"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreBluetooth"),
            ]
        ),
        .executableTarget(
            name: "FipsVNC",
            dependencies: ["CFipsVNC", .product(name: "RoyalVNCKit", package: "royalvnc")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
