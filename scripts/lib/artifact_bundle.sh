create_artifact_bundle() {
  local artifact="$1" name="$2" target="$3" directory="$4"
  local receipt="$artifact.sign.json" staging="$directory/package"
  require_cmd zip
  if [[ ! "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ || "$name" == *..* || -L "$artifact" || ! -f "$receipt" || -L "$receipt" ]]; then
    log "unsafe package name or missing regular signed package/receipt"
    return 1
  fi
  mkdir "$staging"
  cp -- "$artifact" "$staging/$name"
  jq -es --arg name "$name" --arg target "$target" --arg run "$BUILD_RUN_ID" \
    --argjson size "$(wc -c < "$staging/$name")" --arg digest "$(sha256_file "$staging/$name")" '
    select(length == 1) | .[0] |
    select(.target == $target and .buildRunId == $run and ($run | test("^[1-9][0-9]*$")) and
      .byteSize == $size and $size > 0 and .sha256 == $digest and
      (.certSha256 | test("^[0-9a-f]{64}$")) and (.createdAt | fromdate) and
      ([.packageName, .versionName] | all(type == "string" and length > 0)) and
      (.versionCode | type == "number" and . == floor)) |
    {schemaVersion: 1, platform: (if $target == "ipa" then "ios" else "android" end),
     packageName, versionName, buildNumber: (.versionCode | tostring), buildRunId, createdAt,
     artifacts: [{target, path: $name, fileName: $name,
       contentType: (if $target == "apk" then "application/vnd.android.package-archive" else "application/octet-stream" end),
       byteSize, sha256, signing: {certSha256}}]}
  ' "$receipt" > "$staging/manifest.yml" || { log "signed package receipt mismatch"; return 1; }
  (
    cd "$staging"
    export TZ=UTC
    chmod 644 manifest.yml "$name"
    touch -t 200001010000 manifest.yml "$name"
    zip -q -0 -X ../bundle.zip manifest.yml "$name"
  )
}
