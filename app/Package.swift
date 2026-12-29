// swift-tools-version: 6.2
import PackageDescription

// 用绝对路径: Xcode 链接时的当前目录不一定是本文件夹
let core = Context.packageDirectory + "/../core/target/release"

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
                .unsafeFlags(["-L\(core)", "-ldfcore"]),
                .linkedLibrary("sqlite3"),
            ]
        ),
        .testTarget(name: "DevelopFilmTests", dependencies: ["DevelopFilm", "CDFCore"]),
    ],
    swiftLanguageModes: [.v5]
)
