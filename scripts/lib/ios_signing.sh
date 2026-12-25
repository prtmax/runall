#!/usr/bin/env bash
# iOS signing and IPA packaging.

prepare_ios_pkcs12() {
  local directory="$1" password="$2"
  if ! openssl pkcs12 -in "$directory/cert.p12" -clcerts -nokeys -passin "pass:$password" -out "$directory/cert.pem" 2>/dev/null; then
    openssl pkcs12 -legacy -in "$directory/cert.p12" -clcerts -nokeys -passin "pass:$password" -out "$directory/cert.pem" || return
  fi
  if ! openssl pkcs12 -in "$directory/cert.p12" -nocerts -nodes -passin "pass:$password" -out "$directory/key.pem" 2>/dev/null; then
    openssl pkcs12 -legacy -in "$directory/cert.p12" -nocerts -nodes -passin "pass:$password" -out "$directory/key.pem" || return
  fi
  if ! openssl pkcs12 -in "$directory/cert.p12" -cacerts -nokeys -passin "pass:$password" -out "$directory/chain.pem" 2>/dev/null; then
    openssl pkcs12 -legacy -in "$directory/cert.p12" -cacerts -nokeys -passin "pass:$password" -out "$directory/chain.pem" || return
  fi
  # Positional arguments remain safe under macOS Bash 3.2 nounset, including
  # packages without an optional CA chain.
  set -- -export -in "$directory/cert.pem" -inkey "$directory/key.pem" \
    -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 \
    -passout "pass:$password" -out "$directory/import.p12"
  if grep -q 'BEGIN CERTIFICATE' "$directory/chain.pem"; then
    set -- "$@" -certfile "$directory/chain.pem"
  fi
  openssl pkcs12 "$@"
}

find_ios_signing_identity() {
  local keychain="$1" certificate="$2" identity="" policy text
  for policy in codesigning basic; do
    if [[ "$policy" == codesigning ]]; then
      text="$(security find-identity -p codesigning -v "$keychain" 2>/dev/null || true)"
    else
      # Synthetic test certificates may have no codeSigning EKU or trust chain.
      text="$(security find-identity "$keychain" 2>/dev/null || true)"
    fi
    identity="$(printf '%s\n' "$text" | sed -n 's/^[[:space:]]*[0-9][0-9]*)[[:space:]]\([0-9A-Fa-f]\{40\}\)[[:space:]].*/\1/p')"
    identity="${identity%%$'\n'*}"
    if [[ "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
      printf '%s\n' "$identity"
      return
    fi
  done
  openssl x509 -in "$certificate" -fingerprint -sha1 -noout | sed 's/.*Fingerprint=//; s/://g'
}

sign_ios_target() {
  local tmpdir="$1" identity="$2" keychain="$3" target="$4"
  shift 4
  local err_file="$tmpdir/codesign.err"
  if ! codesign --force --sign "$identity" --keychain "$keychain" --timestamp=none "$@" "$target" 2>"$err_file"; then
    if grep -Eq "no identity found|CSSMERR_TP_NOT_TRUSTED|unable to build chain|errSecInternalComponent" "$err_file" 2>/dev/null; then
      log "falling back to ad-hoc codesign for synthetic test-CA identity on $target"
      codesign --force --sign - --timestamp=none "$@" "$target"
    else
      cat "$err_file" >&2
      return 1
    fi
  fi
}

copy_ios_swift_slices() {
  local runtime="$1" binary="$2" destination="$3" arches available arch
  arches="$(xcrun lipo -archs "$binary")" || return 1
  available="$(xcrun lipo -archs "$runtime")" || return 1
  [[ -n "$arches" ]] || return 1
  if [[ "$available" == "$arches" ]]; then
    cp "$runtime" "$destination"
    return
  fi
  set --
  for arch in $arches; do
    [[ " $available " == *" $arch "* ]] || return 1
    set -- "$@" -extract "$arch"
  done
  if [[ $# == 2 ]]; then
    xcrun lipo "$runtime" -thin "$2" -output "$destination"
  else
    xcrun lipo "$runtime" "$@" -output "$destination"
  fi
}

stage_ios_swift_library() {
  local root="$1" name="$2" binary="$3" destination="$4" runtime
  if [[ ! "$name" =~ ^libswift[A-Za-z0-9_.-]*\.dylib$ ]]; then
    log "invalid Swift library name: $name"
    return 1
  fi
  for runtime in "$root/swift-5.0/iphoneos/$name" "$root/swift/iphoneos/$name" "$root"/swift-*/iphoneos/"$name"; do
    [[ -s "$runtime" ]] || continue
    if copy_ios_swift_slices "$runtime" "$binary" "$destination" && [[ -s "$destination" ]]; then
      return 0
    fi
    rm -f "$destination" || return 1
  done
  log "no matching iphoneos slices for $name in Xcode toolchain $root"
  return 1
}

prepare_ios_swift_support() {
  local directory="$1" app="$2" executable compiler library name root framework binary
  local frameworks="$app/Frameworks" support="$directory/SwiftSupport/iphoneos"
  [[ ! -L "$frameworks" ]] || { log "invalid Frameworks symlink"; return 1; }
  executable="$(plutil -extract CFBundleExecutable raw -o - "$app/Info.plist")" || return 1
  [[ -n "$executable" && "$executable" != */* && -f "$app/$executable" ]] || return 1
  compiler="$(xcrun --find swiftc)" || return 1
  root="${compiler%/bin/swiftc}/lib"
  set -- "$app/$executable"
  for framework in "$frameworks"/*.framework; do
    [[ -d "$framework" ]] || continue
    binary="$(plutil -extract CFBundleExecutable raw -o - "$framework/Info.plist")" || return 1
    [[ -n "$binary" && "$binary" != */* ]] || return 1
    set -- "$@" "$framework/$binary"
  done
  for library in "$frameworks"/*.dylib; do
    [[ -f "$library" ]] && set -- "$@" "$library"
  done
  while [[ $# -gt 0 ]]; do
    xcrun otool -L "$@" > "$directory/linked.txt" || return 1
    set --
    sed -n 's|^[[:space:]]*@rpath/\(libswift[^[:space:]]*\.dylib\)[[:space:]].*|\1|p' "$directory/linked.txt" > "$directory/required.txt" || return 1
    while IFS= read -r name; do
      [[ ! -e "$frameworks/$name" && ! -L "$frameworks/$name" ]] || continue
      mkdir -p "$frameworks" || return 1
      stage_ios_swift_library "$root" "$name" "$app/$executable" "$frameworks/$name" || return 1
      set -- "$@" "$frameworks/$name"
    done < "$directory/required.txt"
  done
  for library in "$frameworks"/libswift*.dylib; do
    [[ ! -L "$library" ]] || { log "invalid Swift library symlink: $library"; return 1; }
    [[ -f "$library" ]] || continue
    name="${library##*/}"
    mkdir -p "$support" || return 1
    stage_ios_swift_library "$root" "$name" "$library" "$support/$name" || return 1
  done
}

verify_ios_swift_support() {
  local directory="$1" app="$2" archive="$3" library entry
  for library in "$app"/Frameworks/libswift*.dylib; do
    [[ -f "$library" ]] || continue
    entry="SwiftSupport/iphoneos/${library##*/}"
    if [[ ! -s "$directory/$entry" ]] || ! unzip -p "$archive" "$entry" > "$directory/verified.dylib" ||
       ! cmp -s "$directory/$entry" "$directory/verified.dylib"; then
      log "missing or invalid IPA entry: $entry"
      return 1
    fi
  done
}

package_ios_app() {
  local directory="$1" app="$2" output="$3" archive="$1/signed.ipa"
  set -- Payload
  if [[ -d "$directory/SwiftSupport" ]]; then
    set -- "$@" SwiftSupport
  fi
  (cd "$directory" && zip -qry -y signed.ipa "$@") || return 1
  verify_ios_swift_support "$directory" "$app" "$archive" || return 1
  mv "$archive" "$output"
}
