// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "DevelopFilm",
    platforms: [.macOS("27.0")],
    targets: [
        .target(name: "CDFCore"),
        .executableTarget(
            name: "DevelopFilm",
            dependencies: ["CDFCore"],
            exclude: ["Shaders"], // 由 scripts/build.sh 编译成 default.metallib
            linkerSettings: [
                .unsafeFlags(["-L../core/target/release", "-ldfcore"]),
                .linkedLibrary("sqlite3"),
            ]
        ),
        .target(name: "TestHarness", path: "Tests/TestHarness"),
        .testTarget(name: "DevelopFilmTests", dependencies: ["DevelopFilm", "CDFCore", "TestHarness"]),
        .testTarget(name: "DevelopFilmBench", dependencies: ["DevelopFilm", "TestHarness"]),
    ],
    swiftLanguageModes: [.v5]
)
