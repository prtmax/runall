#!/usr/bin/env bash
# JSON requests from Runall's finalize job. Source after common.sh.

refresh_finalize_credential() {
  local run_id="$1" credential_file
  if [[ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" || -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ||
        -z "${COSMOS_BUILD_AUTH_EXCHANGE_URL:-}" ]]; then
    log "fresh finalize OIDC exchange is unavailable"
    return 1
  fi

  credential_file="$(mktemp)" || return 1
  # Always request a new GitHub assertion when refreshing. The exchange script
  # masks the returned credential before writing it to the temporary file.
  if ! COSMOS_BUILD_OIDC_TOKEN='' "${ROOT_DIR}/scripts/exchange-build-credential" \
    --stage finalize --run-id "$run_id" --out "$credential_file"; then
    rm -f -- "$credential_file"
    return 1
  fi
  COSMOS_BUILD_CREDENTIAL="$(<"$credential_file")"
  rm -f -- "$credential_file"
  [[ -n "$COSMOS_BUILD_CREDENTIAL" ]]
}

finalize_post_json() {
  local run_id="$1" url="$2" body="$3" out="$4"
  shift 4
  local status attempt
  if [[ -z "${COSMOS_BUILD_CREDENTIAL:-}" ]]; then
    refresh_finalize_credential "$run_id" || return 1
  fi
  for attempt in 1 2; do
    if ! status="$(curl --disable "${PLATFORM_CURL_ARGS[@]}" "$@" --silent \
      --write-out '%{response_code}' --request POST \
      -H "Authorization: Bearer ${COSMOS_BUILD_CREDENTIAL}" \
      -H 'Content-Type: application/json' --data-binary "$body" \
      --output "$out" "$url")"; then
      log "finalize request failed in transport (HTTP ${status:-000})"
      return 1
    fi
    case "$status" in
      2[0-9][0-9]) return 0 ;;
      401)
        if [[ "$attempt" == 1 ]] && refresh_finalize_credential "$run_id"; then
          continue
        fi
        ;;
    esac
    log "finalize request rejected (HTTP ${status:-000})"
    return 1
  done
}
