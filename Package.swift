// swift-tools-version:5.10
//
// OsmoSim: 在 Mac 上伪装一台 DJI 相机(DUML 第三方 Wi-Fi 预览链路), 给手机上的真 App 做断连、异常与暴力测试。
// 手动测试用界面上的故障按钮; 自动测试用本机控制口(HTTP)或界面里的场景脚本。
//
import PackageDescription

let package = Package(
    name: "OsmoSim",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "OsmoSim", targets: ["OsmoSim"]),
    ],
    targets: [
        .target(
            name: "OsmoSimCore",
            path: "Sources/OsmoSimCore"
        ),
        .executableTarget(
            name: "OsmoSim",
            dependencies: ["OsmoSimCore"],
            path: "Sources/OsmoSim"
        ),
        .testTarget(
            name: "OsmoSimCoreTests",
            dependencies: ["OsmoSimCore"],
            path: "Tests/OsmoSimCoreTests"
        ),
    ]
)
