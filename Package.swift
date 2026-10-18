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
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.2/ios_system.xcframework.zip",
            checksum: "2e31c397754d50cdaaa96040c98ce054eee7cbf4c4621a49baeb530631b308e2"
        ),
        .binaryTarget(
            name: "awk",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.2/awk.xcframework.zip",
            checksum: "132bb22156ba06d302b260ce9579fac6ae9283524290a3b2a17fab4a345e7a7f"
        ),
        .binaryTarget(
            name: "files",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.2/files.xcframework.zip",
            checksum: "c4dbc0d1a16f72eac9f3aa30fd2ae287129e71d715a8ea356705f064759acf59"
        ),
        .binaryTarget(
            name: "shell",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.2/shell.xcframework.zip",
            checksum: "a5356a834d670984cc12c1870314a2df5e7e57e7d28b8c5fb30632bbc9d78f84"
        ),
        .binaryTarget(
            name: "text",
            url: "https://github.com/kitknox/ios_system-rootshell/releases/download/v0.1.2/text.xcframework.zip",
            checksum: "c3ac2058b62fb0236d313569edc55de1933eddb2d6df4c53252cb59500f98f82"
        ),
    ]
)
