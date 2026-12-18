// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "ios_system",
    platforms: [
        .iOS(.v18),
        .macCatalyst(.v18),
        .visionOS(.v26),
    ],
    products: [
        .library(
            name: "ios_system",
            targets: ["ios_system", "awk", "files", "shell", "text"]
        ),
    ],
    targets: [
        .binaryTarget(
            name: "ios_system",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.5/ios_system.xcframework.zip",
            checksum: "fab12498c64d2e8063b51e879228c6d9eeb0469efae2bb58548492db4acd275d"
        ),
        .binaryTarget(
            name: "awk",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.5/awk.xcframework.zip",
            checksum: "e40e5df22e3dce49d12d7e9c1f9c9f2ad0c873b39f81e81d2447531a71ce27eb"
        ),
        .binaryTarget(
            name: "files",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.5/files.xcframework.zip",
            checksum: "e7184fc6fa0154cfa6f2f0bf950d5e064c1810914f69378d77749a0be7bb44e5"
        ),
        .binaryTarget(
            name: "shell",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.5/shell.xcframework.zip",
            checksum: "6d8b11be90c9c04bffb95100f0e318cb23f442755055ea3882b1f349a0e5f016"
        ),
        .binaryTarget(
            name: "text",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.5/text.xcframework.zip",
            checksum: "0d43c83ddb1fb7089e2ac692e7dfa3bc735d4a2551c289baa0c16f44b5e4f549"
        ),
    ]
)
