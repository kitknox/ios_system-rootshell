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
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.3/ios_system.xcframework.zip",
            checksum: "6f3c45a69a5a876d91cf1d046a02623e553ea59bb633351df41e6860d933a1c3"
        ),
        .binaryTarget(
            name: "awk",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.3/awk.xcframework.zip",
            checksum: "8cb7d7441b63cc781876337ab475ac4877c3534483a28d8d30683146269831e8"
        ),
        .binaryTarget(
            name: "files",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.3/files.xcframework.zip",
            checksum: "784441a70d73bf6b0891c34bff8b13b8942d5639855a9ae9ffc3b5cd9abd5264"
        ),
        .binaryTarget(
            name: "shell",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.3/shell.xcframework.zip",
            checksum: "2660f5340b8809e32ef4258fcb1aa66afec5d4678cc8b5dbd39c994e32643de9"
        ),
        .binaryTarget(
            name: "text",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.3/text.xcframework.zip",
            checksum: "12efca1adf42d537094a2316920e098a3ade4928ce2bd0d25abe5495f3996151"
        ),
    ]
)
