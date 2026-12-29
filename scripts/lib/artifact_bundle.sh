resolve_artifact_file_name() {
  local spec="$1" target="$2" fallback="$3" resolved
  resolved="$(jq -r --arg target "$target" '
    def sanitize_segment($lowercase; $max_len):
      if type != "string" then ""
      else
        (if $lowercase then ascii_downcase else . end)
        | gsub("[^A-Za-z0-9._-]+"; "-")
        | gsub("\\.{2,}"; ".")
        | gsub("-{2,}"; "-")
        | sub("^[._-]+"; "")
        | sub("[._-]+$"; "")
        | if length > $max_len then .[0:$max_len] | sub("[._-]+$"; "") else . end
      end;

    (.buildInput.app.versionName | sanitize_segment(false; 64)) as $version |
    (255 - 4 - 1 - ($target | length) - 1 - ($version | length)) as $max_code |
    (if $max_code > 0 then
      ([ .appCode, .appKey, .buildInput.app.appCode ]
        | map(sanitize_segment(true; $max_code))
        | map(select(length > 0))
        | first // "")
    else "" end) as $code |
    if ($code | length) > 0 and ($version | length) > 0 then
      "\($code)-\($version).\($target)"
    else
      ""
    end
  ' "$spec")"
  if [[ -n "$resolved" ]]; then
    printf '%s' "$resolved"
  else
    printf '%s' "$fallback"
  fi
}

create_artifact_bundle() {
  local artifact="$1" name="$2" target="$3" directory="$4"
  local receipt="$artifact.sign.json" staging="$directory/package"
  local source_commit
  source_commit="$(cat "$(dirname "$SPEC")/source-commit")" || return 1
  [[ "$source_commit" =~ ^[0-9a-f]{40}$ ]] || return 1
  require_cmd zip
  if [[ ! "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ || "$name" == *..* || ${#name} -gt 251 || -L "$artifact" || ! -f "$receipt" || -L "$receipt" ]]; then
    log "unsafe package name or missing regular signed package/receipt"
    return 1
  fi
  mkdir "$staging"
  cp -- "$artifact" "$staging/$name"
  jq -es --arg name "$name" --arg target "$target" --arg run "$BUILD_RUN_ID" \
    --arg sourceCommit "$source_commit" \
    --argjson size "$(wc -c < "$staging/$name")" --arg digest "$(sha256_file "$staging/$name")" '
    select(length == 1) | .[0] |
    select(.target == $target and .buildRunId == $run and ($run | test("^[1-9][0-9]*$")) and
      .byteSize == $size and $size > 0 and .sha256 == $digest and
      (.certSha256 | test("^[0-9a-f]{64}$")) and (.createdAt | fromdate) and
      ([.packageName, .versionName] | all(type == "string" and length > 0)) and
      (.versionCode | type == "number" and . == floor)) |
    {schemaVersion: 1, platform: (if $target == "ipa" then "ios" else "android" end),
     packageName, versionName, buildNumber: (.versionCode | tostring), buildRunId, createdAt, sourceCommit: $sourceCommit,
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
