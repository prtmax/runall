#!/usr/bin/env bash
# Runall's multipart wire contract. Source after finalize_http.sh.

multipart_threshold=$((32 * 1024 * 1024))
multipart_part_size=$((16 * 1024 * 1024))
multipart_parallelism=6
multipart_workers=()
multipart_abort_body=''

wait_for_multipart_workers() {
  local pid failed=0
  for pid in "${multipart_workers[@]}"; do
    wait "$pid" || failed=1
  done
  multipart_workers=()
  return "$failed"
}

abort_multipart_upload() {
  if [[ -n "$multipart_abort_body" ]]; then
    wait_for_multipart_workers || true
    if ! finalize_post_json "$BUILD_RUN_ID" "$multipart_url/abort" \
      "$multipart_abort_body" "$workdir/abort.json" --max-time 10 --retry 1 --retry-max-time 15; then
      log "multipart abort failed for target=$TARGET"
    fi
  fi
}

multipart_put_part() {
  local part="$1" upload_id="$2" size="$3" deadline="$4"
  local bytes=$((size - (part - 1) * multipart_part_size))
  if (( bytes > multipart_part_size )); then bytes="$multipart_part_size"; fi
  local slice="$workdir/part-$part.bin" headers="$workdir/part-$part.headers"
  local grant="$workdir/part-$part.json" response="$workdir/part-$part.etag"
  local request attempt url status etag rc limit delay
  local etag_pattern='^([a-fA-F0-9]{32}|"[a-fA-F0-9]{32}")$'

  dd if="$ARTIFACT" of="$slice" bs="$multipart_part_size" skip="$((part - 1))" count=1 2>/dev/null || return 1
  [[ "$(wc -c < "$slice" | tr -d ' ')" == "$bytes" ]] || return 1
  request="$(jq -cn --arg uploadId "$upload_id" --argjson partNumber "$part" '{uploadId: $uploadId, partNumber: $partNumber}')" || return 1

  for attempt in 1 2 3 4; do
    (( SECONDS < deadline )) || break
    # Renew this part's URL on each attempt. The upload ID and other parts stay intact.
    if ! finalize_post_json "$BUILD_RUN_ID" "$multipart_url/parts" "$request" "$grant" \
      --retry 1 --retry-max-time 15; then
      log "could not authorize multipart part=$part"
      return 1
    fi
    run_dart_tool multipart-part-grant "$grant" "$upload_id" "$part" "$bytes" || return 1
    url="$(jq -er '.url' "$grant")" || return 1
    limit=$((deadline - SECONDS))
    (( limit > 0 )) || break
    if (( limit > 180 )); then limit=180; fi

    rc=0
    status="$(curl --disable --silent --http1.1 --proto '=https' \
      --connect-timeout 5 --max-time "$limit" --speed-limit 1024 --speed-time 15 \
      --header 'Expect:' --header 'Content-Type: application/octet-stream' \
      --header "Content-Length: $bytes" --upload-file "$slice" \
      --dump-header "$headers" --output /dev/null --write-out '%{response_code}' "$url")" || rc=$?
    if [[ "$rc" == 0 && "$status" == 2[0-9][0-9] ]]; then
      etag="$(awk '
        /^HTTP\// { etag = "" }
        tolower($1) ~ /^etag:/ {
          sub(/^[^:]+:[[:space:]]*/, "")
          sub(/[[:space:]]+$/, "")
          etag = $0
        }
        END { print etag }
      ' "$headers")"
      if [[ ! "$etag" =~ $etag_pattern ]]; then
        log "multipart part=$part returned an invalid ETag"
        return 1
      fi
      jq -cn --argjson partNumber "$part" --arg etag "$etag" '{partNumber: $partNumber, etag: $etag}' > "$response" || return 1
      rm -f -- "$slice"
      return 0
    fi

    log "multipart part=$part attempt=$attempt failed (curl=$rc HTTP ${status:-000})"
    # OSS can reply 403 to an expired URL. Re-sign the same part within the retry cap.
    if [[ "$attempt" == 4 ]]; then break; fi
    if [[ "$rc" == 0 ]]; then
      case "$status" in
        403|408|429|5[0-9][0-9]) ;;
        *) break ;;
      esac
    else
      case "$rc" in
        6|7|18|28|35|52|55|56|92) ;;
        *) break ;;
      esac
    fi
    delay=$((1 << (attempt - 1)))
    (( SECONDS + delay < deadline )) || break
    sleep "$delay.$((RANDOM % 10))"
  done
  return 1
}

upload_multipart_artifact() {
  local size="$1" request="$2" grant="$workdir/multipart.json"
  local upload_id count part status complete_body
  # Leave time in the 30-minute finalize job for both Android artifacts,
  # completion, abort, and the result callback.
  local deadline=$((SECONDS + 900))
  local -a etags=()

  finalize_post_json "$BUILD_RUN_ID" "$authorize_url/multipart" "$request" "$grant" \
    --retry 1 --retry-max-time 20 || return 1

  status="$(jq -er '.status' "$grant")" || return 1
  if [[ "$status" == authorized ]]; then
    # Keep the session available to cleanup even if the rest of the grant is malformed.
    multipart_abort_body="$(jq -ce '
      .uploadId | select(type == "string" and length > 0 and length <= 1024) | {uploadId: .}
    ' "$grant")" || return 1
  fi
  run_dart_tool multipart-upload-grant "$grant" "$TARGET" "$FILE_NAME" "$CONTENT_TYPE" "$size" "$sha256" || return 1
  if [[ "$status" != authorized ]]; then
    log "artifact target=$TARGET already reached status=$status"
    return 0
  fi
  upload_id="$(jq -er '.uploadId' "$grant")" || return 1
  count="$(jq -er '.partCount' "$grant")" || return 1

  for ((part = 1; part <= count; part++)); do
    multipart_put_part "$part" "$upload_id" "$size" "$deadline" &
    multipart_workers+=("$!")
    etags+=("$workdir/part-$part.etag")
    if (( ${#multipart_workers[@]} == multipart_parallelism || part == count )); then
      wait_for_multipart_workers || return 1
    fi
  done
  complete_body="$(jq -cs --argjson request "$request" --arg uploadId "$upload_id" \
    '$request + {uploadId: $uploadId, parts: .}' "${etags[@]}")" || return 1
  # An ambiguous response can be retried with the same manifest. Mercury
  # can recover an object that OSS assembled before the response was lost.
  if ! finalize_post_json "$BUILD_RUN_ID" "$multipart_url/complete" "$complete_body" "$workdir/complete.json" \
    --max-time 60 --retry 1 --retry-max-time 65; then
    jq -e '.status == 422 and (.errors | length > 0) and all(.errors[];
      .reason == "unexpected property" and (.path | test("^body[.](target|fileName|contentType|byteSize|sha256)$")))' \
      "$workdir/complete.json" >/dev/null || return 1
    log "retrying with Mercury session-only multipart completion schema"
    complete_body="$(jq -c '{uploadId, parts}' <<< "$complete_body")" || return 1
    finalize_post_json "$BUILD_RUN_ID" "$multipart_url/complete" "$complete_body" "$workdir/complete.json" \
      --max-time 60 --retry 1 --retry-max-time 65 || return 1
  fi
  multipart_abort_body=''
}
