// swift-tools-version: 6.0

import Foundation
import PackageDescription

// 自动探测本地三端合一 LibSignalFfi.xcframework 与 libsignal 源码；
// 云端 CI 未预编 Vendor 或显式设置 EASYCHAT_FORCE_PURE_SWIFT=1 时平滑降级纯 Swift 构建。
let packageRoot = Context.packageDirectory
let vendorDir = URL(fileURLWithPath: packageRoot)
    .deletingLastPathComponent()
    .appendingPathComponent("Vendor")
let xcframeworkPath = vendorDir.appendingPathComponent("LibSignalFfi.xcframework").path
let libsignalSrcPath = vendorDir.appendingPathComponent("libsignal").path
let forcePureSwift = Context.environment["EASYCHAT_FORCE_PURE_SWIFT"] == "1"
let requireLibSignal = Context.environment["EASYCHAT_REQUIRE_LIBSIGNAL"] == "1"
let hasLocalLibSignal = FileManager.default.fileExists(atPath: xcframeworkPath)
    && FileManager.default.fileExists(atPath: libsignalSrcPath + "/Package.swift")
if requireLibSignal && (!hasLocalLibSignal || forcePureSwift) {
    fatalError("EASYCHAT_REQUIRE_LIBSIGNAL=1 requires local Vendor/libsignal and Vendor/LibSignalFfi.xcframework without EASYCHAT_FORCE_PURE_SWIFT")
}
let useLocalLibSignal = !forcePureSwift && hasLocalLibSignal

var packageDeps: [Package.Dependency] = []
var cryptoTargetDeps: [Target.Dependency] = ["EasyChatDomain"]
var binaryTargets: [Target] = []

if useLocalLibSignal {
    packageDeps.append(.package(path: "../Vendor/libsignal"))
    cryptoTargetDeps.append(.product(name: "LibSignalClient", package: "libsignal"))
    cryptoTargetDeps.append("LibSignalFfi")
    binaryTargets.append(.binaryTarget(name: "LibSignalFfi", path: "../Vendor/LibSignalFfi.xcframework"))
}

let package = Package(
    name: "EasyChatCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "EasyChatDomain", targets: ["EasyChatDomain"]),
        .library(name: "EasyChatCrypto", targets: ["EasyChatCrypto"]),
        .library(name: "EasyChatStorage", targets: ["EasyChatStorage"]),
        .library(name: "EasyChatTransport", targets: ["EasyChatTransport"]),
    ],
    dependencies: packageDeps,
    targets: [
        .target(
            name: "EasyChatDomain",
            path: "Sources/EasyChatDomain"
        ),
        .target(
            name: "EasyChatCrypto",
            dependencies: cryptoTargetDeps,
            path: "Sources/EasyChatCrypto"
        ),
        .target(
            name: "EasyChatStorage",
            dependencies: ["EasyChatDomain"],
            path: "Sources/EasyChatStorage"
        ),
        .target(
            name: "EasyChatTransport",
            dependencies: ["EasyChatDomain", "EasyChatCrypto", "EasyChatStorage"],
            path: "Sources/EasyChatTransport"
        ),
        .testTarget(
            name: "EasyChatDomainTests",
            dependencies: ["EasyChatDomain"],
            path: "Tests/EasyChatDomainTests"
        ),
        .testTarget(
            name: "EasyChatCryptoTests",
            dependencies: ["EasyChatCrypto", "EasyChatDomain"],
            path: "Tests/EasyChatCryptoTests"
        ),
        .testTarget(
            name: "EasyChatTransportTests",
            dependencies: ["EasyChatTransport", "EasyChatCrypto", "EasyChatStorage", "EasyChatDomain"],
            path: "Tests/EasyChatTransportTests"
        ),
    ] + binaryTargets
)
