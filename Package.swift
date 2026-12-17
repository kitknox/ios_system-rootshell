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
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.4/ios_system.xcframework.zip",
            checksum: "37a60ee6a4d11e364798890fbfa5465703a5e5ebac1989f1c72709cba61385ac"
        ),
        .binaryTarget(
            name: "awk",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.4/awk.xcframework.zip",
            checksum: "b5526a274e9939a62a7ebebd959eb48038c00c6e510ffc14ada0eb14b5ff6acb"
        ),
        .binaryTarget(
            name: "files",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.4/files.xcframework.zip",
            checksum: "998690dc56ea0dbb6f5a16ffd6c87553677b292e1682fc9183a740270383aedc"
        ),
        .binaryTarget(
            name: "shell",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.4/shell.xcframework.zip",
            checksum: "69971573c0016501a51d55a3c22cd1f54042d9f8fa8d903ac5d0e8f621f7d21d"
        ),
        .binaryTarget(
            name: "text",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.4/text.xcframework.zip",
            checksum: "fab27a698f6877092046b7c1b7fea7fa6a207a266b84c84efba37ffb06bd9ea4"
        ),
    ]
)
