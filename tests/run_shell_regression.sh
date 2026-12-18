#!/bin/bash
set -euo pipefail
# Run from the ios_system checkout. Set IOS_SHELL_STRESS=1 for the 20k-file race.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
products="$work/build/Build/Products/Debug-maccatalyst"
for scheme in ios_system files awk shell text; do
    xcodebuild -quiet -project ios_system.xcodeproj -scheme "$scheme" \
        -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath "$work/build" \
        CODE_SIGNING_ALLOWED=NO build > "$work/$scheme.log" || { tail -50 "$work/$scheme.log"; exit 1; }
done
sdk=$(xcrun --sdk macosx --show-sdk-path)
xcrun clang -target "$(uname -m)-apple-ios18.0-macabi" -isysroot "$sdk" \
    -iframework "$sdk/System/iOSSupport/System/Library/Frameworks" \
    -F "$products" -Wl,-rpath,"$products" -framework Foundation -framework ios_system \
    -fobjc-arc tests/shell_regression.m -o "$work/test"
cp Resources/commandDictionary.plist "$work/"
DYLD_FRAMEWORK_PATH="$products" "$work/test" "$work" 2>"$work/test.log" || {
    tail -60 "$work/test.log"
    exit 1
}
