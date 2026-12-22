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
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.9/ios_system.xcframework.zip",
            checksum: "f1db966c3eca7ec836ce6cd7d051366c9cfccf886f4881fa8d266e82f7d2b25d"
        ),
        .binaryTarget(
            name: "awk",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.9/awk.xcframework.zip",
            checksum: "efbb8f4d7afae11742b97208e5dfec048f07f99b5a00ae9be879e86794f6698e"
        ),
        .binaryTarget(
            name: "files",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.9/files.xcframework.zip",
            checksum: "9b9336e58d0713e9b4ff73b57cc35314709843558383f1a1afd8b2106d67e0f4"
        ),
        .binaryTarget(
            name: "shell",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.9/shell.xcframework.zip",
            checksum: "2c6132b82742b6aa2492cf3b8e8dc8ee2c0a7379e270fe9f11e49f963a210a51"
        ),
        .binaryTarget(
            name: "text",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.9/text.xcframework.zip",
            checksum: "b7a4daea6e3d7c92e3b80a045301702e3df0b7e2b66fbe574063dd2808bf04c8"
        ),
    ]
)
