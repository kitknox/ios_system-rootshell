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
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.7/ios_system.xcframework.zip",
            checksum: "cee42c76e2eadf4fe5bfccda70947d3c87422a09fdf61f41dc66effad44a4575"
        ),
        .binaryTarget(
            name: "awk",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.7/awk.xcframework.zip",
            checksum: "0cf5ea059d4c95a99e2d34f1671faf73dad1951c101d16376241ba238996a25a"
        ),
        .binaryTarget(
            name: "files",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.7/files.xcframework.zip",
            checksum: "5d5838a1af2b94e0c4e4f72cdeac3cfc3ef8a5cb637bc81c8020c8e76dee9f29"
        ),
        .binaryTarget(
            name: "shell",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.7/shell.xcframework.zip",
            checksum: "3d31ff8f33d1d8a1753f5f9c23d45a58dbfeb438daf788debbc592cf2f36c45d"
        ),
        .binaryTarget(
            name: "text",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.7/text.xcframework.zip",
            checksum: "96300b2e3439cd27008923a6c5db01cae1724c19a5c9e768aa6dca2a574c3ab9"
        ),
    ]
)
