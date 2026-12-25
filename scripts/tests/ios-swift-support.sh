#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT_DIR/scripts/lib/common.sh"
source "$ROOT_DIR/scripts/lib/ios_signing.sh"
work="$(mktemp -d)"
trap 'find "$work" -depth -delete' EXIT
toolchain="$work/Xcode Default/usr"
legacy="$toolchain/lib/swift-5.0/iphoneos"
modern="$toolchain/lib/swift/iphoneos"
swift62="$toolchain/lib/swift-6.2/iphoneos"
mkdir -p "$legacy" "$modern" "$swift62"

plutil() {
  cat "$6"
}

xcrun() {
  case "$1 $2" in
    '--find swiftc') printf '%s/bin/swiftc\n' "$toolchain" ;;
    'otool -L') shift 2; sed -n '/^[[:space:]]/p' "$@" ;;
    'lipo -archs') head -1 "$3" ;;
    'lipo '*)
      [[ "$3" == -thin && "$4" == arm64 && "$5" == -output ]] || return 1
      sed '1s/.*/arm64/' "$2" > "$6"
      ;;
    *) return 1 ;;
  esac
}

expect_failure() {
  if "$@" 2> "$work/error"; then
    log "unexpected success: $*"
    exit 1
  fi
}

fixture() {
  directory="$work/$1"
  app="$directory/Payload/$1.app"
  libs="$app/Frameworks"
  ipa="$directory/$1.ipa"
  mkdir -p "$libs"
  echo Main > "$app/Info.plist"
  printf 'arm64\n\t/usr/lib/swift/libswiftCore.dylib (system)\n' > "$app/Main"
}

fixture Runner
printf 'arm64\nresigned\n' > "$libs/libswiftCore.dylib"
expect_failure prepare_ios_swift_support "$directory" "$app"
grep -q libswiftCore "$work/error"
echo x86_64 > "$legacy/libswiftCore.dylib"
expect_failure prepare_ios_swift_support "$directory" "$app"
printf 'arm64 arm64e\noriginal\n' > "$modern/libswiftCore.dylib"
echo arm64 > "$libs/libswiftUI.dylib"
printf 'arm64\nUI\n' > "$legacy/libswiftUI.dylib"
prepare_ios_swift_support "$directory" "$app"
package_ios_app "$directory" "$app" "$ipa"
support=SwiftSupport/iphoneos
[[ "$(unzip -p "$ipa" "$support/libswiftCore.dylib")" == $'arm64\noriginal' ]]
[[ "$(unzip -p "$ipa" "$support/libswiftUI.dylib")" == $'arm64\nUI' ]]
[[ "$(unzip -p "$ipa" Payload/Runner.app/Frameworks/libswiftCore.dylib)" == $'arm64\nresigned' ]]
zip -qd "$ipa" "$support/libswiftUI.dylib"
expect_failure verify_ios_swift_support "$directory" "$app" "$ipa"
(cd "$directory" && zip -qry missing.ipa Payload)
expect_failure verify_ios_swift_support "$directory" "$app" "$directory/missing.ipa"
: > "$directory/$support/libswiftCore.dylib"
expect_failure package_ios_app "$directory" "$app" "$directory/invalid.ipa"
[[ ! -e "$directory/invalid.ipa" ]]

fixture Swan
mkdir "$libs/Plugin.framework"
echo Plugin > "$libs/Plugin.framework/Info.plist"
printf 'arm64\n\t@rpath/libswiftPlugin.dylib (linked)\n\t@rpath/libswiftCompatibilitySpan.dylib (linked)\n' > "$libs/Plugin.framework/Plugin"
expect_failure prepare_ios_swift_support "$directory" "$app"
printf 'arm64\n\t@rpath/libswiftUI.dylib (linked)\n' > "$modern/libswiftPlugin.dylib"
printf 'arm64 arm64e\nspan-62\n' > "$swift62/libswiftCompatibilitySpan.dylib"
prepare_ios_swift_support "$directory" "$app"
package_ios_app "$directory" "$app" "$ipa"
for name in libswiftPlugin.dylib libswiftUI.dylib libswiftCompatibilitySpan.dylib; do
  unzip -p "$ipa" "Payload/Swan.app/Frameworks/$name" | cmp - "$libs/$name"
  unzip -p "$ipa" "$support/$name" | cmp - "$libs/$name"
done

fixture Plain
prepare_ios_swift_support "$directory" "$app"
package_ios_app "$directory" "$app" "$ipa"
unzip -tq "$ipa"
if unzip -Z1 "$ipa" | grep '^SwiftSupport/'; then exit 1; fi
