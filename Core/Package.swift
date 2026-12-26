// swift-tools-version:5.9
import PackageDescription

// 平台中立的传输与协议层。只允许依赖 Foundation / swift-crypto / Citadel（SSH）
// 一类在 Linux 上可编译的库：这里的单测在 ubuntu runner 上跑（1x 分钟），
// macOS runner 用于 iOS 模拟器单测与出包。
let package = Package(
    name: "DshClientCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "DshClientCore", targets: ["DshClientCore"]),
        .executable(name: "dsh-probe", targets: ["dsh-probe"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
        .package(url: "https://github.com/orlandos-nl/Citadel.git", exact: "0.12.1"),
        // 与 Citadel 同一个 fork，用于 direct-tcpip 通道类型（本地转发）。
        .package(url: "https://github.com/Wellz26/swift-nio-ssh.git", exact: "0.3.7"),
    ],
    targets: [
        .target(name: "DshClientCore", dependencies: [
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "Citadel", package: "Citadel"),
            .product(name: "NIOSSH", package: "swift-nio-ssh"),
        ]),
        .executableTarget(name: "dsh-probe", dependencies: ["DshClientCore"]),
        .testTarget(name: "DshClientCoreTests", dependencies: ["DshClientCore"]),
    ]
)
