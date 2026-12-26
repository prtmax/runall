#!/usr/bin/env bash
set -euo pipefail
source scripts/lib/common.sh
source scripts/lib/ios_signing.sh

work="$(mktemp -d)"
trap 'find "$work" -depth -delete' EXIT
app="$work/Payload/Runner.app"
mkdir -p "$app/Frameworks"
plutil -create xml1 "$app/Info.plist"
plutil -insert CFBundleExecutable -string Runner "$app/Info.plist"
echo 'print("SwiftSupport")' > "$work/main.swift"
xcrun --sdk iphoneos swiftc -target arm64-apple-ios16.0 "$work/main.swift" -o "$app/Runner"
compiler="$(xcrun --find swiftc)"
stage_ios_swift_library "${compiler%/bin/swiftc}/lib" libswiftCore.dylib "$app/Runner" "$app/Frameworks/libswiftCore.dylib"
prepare_ios_swift_support "$work" "$app"
package_ios_app "$work" "$app" "$work/Runner.ipa"
unzip -Z1 "$work/Runner.ipa" > "$work/entries"
grep '^Payload/Runner.app/Frameworks/libswift.*\.dylib$' "$work/entries" | cut -d/ -f4 | sort > "$work/embedded"
grep '^SwiftSupport/iphoneos/libswift.*\.dylib$' "$work/entries" | cut -d/ -f3 | sort > "$work/support"
diff -u "$work/embedded" "$work/support"
