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
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.6/ios_system.xcframework.zip",
            checksum: "e521898ed95337c893d864ec9fe02961de95fc786af5b83d49c73003999955cf"
        ),
        .binaryTarget(
            name: "awk",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.6/awk.xcframework.zip",
            checksum: "e3ca66d15104b37345e3c587fa00abf760962bf9192024bcdf376c6d98b1a61c"
        ),
        .binaryTarget(
            name: "files",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.6/files.xcframework.zip",
            checksum: "c48184b685e74da1d4e0e0a832b17d9213e3be01553976f2bb06de0268a026f5"
        ),
        .binaryTarget(
            name: "shell",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.6/shell.xcframework.zip",
            checksum: "972355582ee8d396b8a8993f7128b150105b268077184cd7ab691690a5a653c1"
        ),
        .binaryTarget(
            name: "text",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.6/text.xcframework.zip",
            checksum: "fed4a1f53dbbc5693787f05e5532a636ccfac42d8ab490771e7b34ff314e3be3"
        ),
    ]
)
