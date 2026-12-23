// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "KeepPasswordCore",
    platforms: [.iOS(.v26), .macOS(.v15)],
    products: [.library(name: "KeepPasswordCore", targets: ["KeepPasswordCore"])],
    targets: [
        .target(
            name: "CArgon2",
            exclude: ["LICENSE", "UPSTREAM.md"],
            cSettings: [.define("ARGON2_NO_THREADS")]
        ),
        .target(
            name: "KeepPasswordCore",
            dependencies: ["CArgon2"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(name: "KeepPasswordCoreTests", dependencies: ["KeepPasswordCore"],
                    resources: [.copy("Fixtures")])
    ]
)
