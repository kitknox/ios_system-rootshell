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
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.8/ios_system.xcframework.zip",
            checksum: "41996823ca765200237e51e689824878c54be0bf4028c3d5d80f44e4af2fd7a6"
        ),
        .binaryTarget(
            name: "awk",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.8/awk.xcframework.zip",
            checksum: "f53f601154ce50b956580c4d3807a78bb45faf797b3552eb0eda900667d5abcf"
        ),
        .binaryTarget(
            name: "files",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.8/files.xcframework.zip",
            checksum: "6aa9b139a5ec2bc08a98bb0c6d4cfd61791f0cb6fcc6e725465e6b03b37e4459"
        ),
        .binaryTarget(
            name: "shell",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.8/shell.xcframework.zip",
            checksum: "2f8a37e83501117cf85518e54de9f9f8eb02e46ced1b8f21643abee905ccfc6a"
        ),
        .binaryTarget(
            name: "text",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.8/text.xcframework.zip",
            checksum: "7ec1146a427ef3cb4f333d1077c0d40a03d04f0ba31e9509109118d503685b24"
        ),
    ]
)
