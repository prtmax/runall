#!/usr/bin/env bash
# Shared helpers for runall executor scripts. No secrets are logged.
set -euo pipefail

# Keep Platform requests on HTTP/1.1 across public reverse proxies. Short
# per-attempt deadlines reconnect quickly after silent cross-border packet loss.
# Curl retries transient transport/HTTP failures, never authentication rejection.
PLATFORM_CURL_ARGS=(--http1.1 --connect-timeout 5 --max-time 10
  --retry 6 --retry-delay 1 --retry-max-time 80 --retry-connrefused
  --write-out '%{stderr}[runall] HTTP status=%{response_code} remote=%{remote_ip} version=%{http_version} connect=%{time_connect}s tls=%{time_appconnect}s total=%{time_total}s\n')

log() {
  printf '[runall] %s\n' "$*" >&2
}

require_cmd() {
  local c="$1"
  command -v "$c" >/dev/null 2>&1 || {
    log "missing required command: $c"
    exit 1
  }
}

json_get() {
  local file="$1" expr="$2"
  jq -r "$expr" "$file"
}

assert_non_empty() {
  local name="$1" value="$2"
  if [[ -z "${value// }" ]]; then
    log "required value empty: $name"
    exit 1
  fi
}

source_origin_url() {
  local repository="$1" slug=""
  if [[ "$repository" == "prtmax/orion" ]]; then
    slug="prtmax/orion"
  elif [[ "$repository" =~ ^https://github\.com/prtmax/orion(\.git)?$ ]]; then
    slug="prtmax/orion"
  else
    log "build source repository is not the trusted prtmax/orion authority"
    exit 1
  fi
  printf 'https://github.com/%s.git' "$slug"
}

read_source_ref() {
  local file="$1" ref
  require_cmd jq
  ref="$(jq -r '
    (.buildInput.source.ref // "") as $ref |
    if ($ref | type) == "string" and ($ref | gsub("^\\s+|\\s+$"; "") | length) > 0 then
      ($ref | gsub("^\\s+|\\s+$"; ""))
    else
      (.buildInput.source.commit // "") as $commit |
      if ($commit | type) == "string" and ($commit | gsub("^\\s+|\\s+$"; "") | length) > 0 and ($commit | test("^0+$") | not) then
        ($commit | gsub("^\\s+|\\s+$"; ""))
      else
        "latest"
      end
    end
  ' "$file")"
  if [[ -z "${ref// }" || "$ref" == -* || "$ref" =~ [[:space:]] ]]; then
    log "buildInput.source.ref must be a valid Git reference"
    exit 1
  fi
  printf '%s' "$ref"
}

read_orion_commit() {
  read_source_ref "$1"
}

verify_lock_digest_if_present() {
  local spec_file="$1" workspace="$2" explicit_ref expected_lock actual_lock
  explicit_ref="$(json_get "$spec_file" '.buildInput.source.ref // empty')"
  if [[ -n "${explicit_ref// }" ]]; then
    return 0
  fi
  expected_lock="$(json_get "$spec_file" '.buildInput.source.lockDigest // empty')"
  if [[ -z "${expected_lock// }" || "$expected_lock" =~ ^0+$ ]]; then
    return 0
  fi
  actual_lock="$(sha256_file "${workspace}/pubspec.lock")"
  if [[ "$actual_lock" != "$expected_lock" ]]; then
    log "Orion pubspec.lock digest mismatch"
    exit 1
  fi
}

# Print the Flutter app directory for a checked-out source tree.
resolve_release_app_dir() {
  local workspace="$1" source_commit="${2:-}" orion_commit="${3:-}" head
  head="$(git -C "$workspace" rev-parse HEAD)"
  if [[ "$source_commit" =~ ^[0-9a-f]{40}$ && ! "$source_commit" =~ ^0+$ && "$head" != "$source_commit" ]]; then
    log "workspace source commit mismatch"
    exit 1
  fi
  if [[ -f "$workspace/tools/rigel_build/bin/assemble.dart" ]]; then
    if [[ "$source_commit" =~ ^[0-9a-f]{40}$ && "$orion_commit" =~ ^[0-9a-f]{40}$ && "$source_commit" != "$orion_commit" ]]; then
      log "direct Orion checkout must match buildInput.source.commit"
      exit 1
    fi
    printf '%s\n' "$workspace/apps/rigel"
    return 0
  fi
  log "source is not an Orion checkout with the native app assembler"
  exit 1
}

sha256_file() {
  local path="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$path" | awk '{print $1}'
  else
    shasum -a 256 "$path" | awk '{print $1}'
  fi
}

compute_spec_hash() {
  local spec_file="$1"
  local common_dir
  common_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  require_cmd node
  node "${common_dir}/native_digest.js" spec "$spec_file" | tr -d '\n'
}

verify_spec_hash_field() {
  local spec_file="$1"
  local declared computed
  declared="$(json_get "$spec_file" '.specDigest')"
  computed="$(compute_spec_hash "$spec_file")"
  if [[ "$declared" != "$computed" ]]; then
    log "specDigest does not match immutable native build facts"
    exit 1
  fi
}

validate_build_spec_document() {
  local spec_file="$1" expected_run_id="${2:-}"

  require_cmd jq
  if ! jq -e '
    .schemaVersion == "cosmos.native-build.v1" or
    .schemaVersion == "cosmos.native-build.v2" or
    .schemaVersion == "cosmos.native-build.v3" or
    .schemaVersion == "cosmos.native-build.v4"
  ' "$spec_file" >/dev/null; then
    log "unsupported native build schemaVersion"
    return 1
  fi
  jq -e '.status == "ready"' "$spec_file" >/dev/null
  jq -r '.specDigest' "$spec_file" | grep -Eq '^[0-9a-f]{64}$'
  jq -r '.inputDigest' "$spec_file" | grep -Eq '^[0-9a-f]{64}$'
  jq -e '.buildInput.schemaVersion == .schemaVersion' "$spec_file" >/dev/null
  jq -e '
    if .schemaVersion == "cosmos.native-build.v1" then
      (.buildInput | has("appearance") | not)
    else
      .buildInput.appearance as $appearance |
      $appearance.version == "app-appearance.v1" and
      ($appearance.styles | type == "array" and length > 0) and
      ($appearance.defaultStyleKey | type == "string" and length > 0) and
      ([$appearance.styles[].styleKey] | length == (unique | length)) and
      any($appearance.styles[]; .styleKey == $appearance.defaultStyleKey) and
      all($appearance.styles[];
        . as $style |
        (.styleKey | type == "string" and length > 0) and
        (.features | type == "array" and length > 0) and
        (.themes | type == "array" and length > 0) and
        (.defaultThemeRef | type == "string" and length > 0) and
        any($style.themes[]; .themeRef == $style.defaultThemeRef))
    end
  ' "$spec_file" >/dev/null
  if ! jq -e '
    .schemaVersion != "cosmos.native-build.v3" or (.buildInput.homeSeed | type == "object")
  ' "$spec_file" >/dev/null; then
    log "v3 native build spec requires a homeSeed object"
    return 1
  fi
  jq -e '(.buildInput.source.flutterVersion // "") | type == "string"' "$spec_file" >/dev/null
  source_origin_url "$(json_get "$spec_file" '.buildInput.source.repository')" >/dev/null
  jq -e '(.buildInput.source.ref // "") | type == "string"' "$spec_file" >/dev/null
  jq -e '(.buildInput.source.commit // "") | type == "string"' "$spec_file" >/dev/null
  jq -e '(.buildInput.source.lockDigest // "") | type == "string" and (length == 0 or test("^[0-9a-f]{64}$"))' "$spec_file" >/dev/null
  jq -e '.tenantId == .buildInput.tenantId and .appId == .buildInput.appId and ((.catalogId // "") == (.buildInput.source.catalogId // ""))' "$spec_file" >/dev/null
  read_source_ref "$spec_file" >/dev/null
  jq -r '.platform' "$spec_file" | grep -Eq '^(android|ios)$'

  local platform
  platform="$(json_get "$spec_file" '.platform')"
  if [[ "$platform" == "android" ]]; then
    jq -e '(.targets | length) > 0 and all(.targets[]; . == "apk" or . == "aab")' "$spec_file" >/dev/null
  else
    jq -e '.targets == ["ipa"]' "$spec_file" >/dev/null
  fi

  if [[ -n "$expected_run_id" ]]; then
    local rid
    rid="$(json_get "$spec_file" '.buildRunId // empty')"
    if [[ -n "$rid" && "$rid" != "$expected_run_id" ]]; then
      log "build spec buildRunId mismatch"
      exit 1
    fi
  fi

  if [[ "$(json_get "$spec_file" '.schemaVersion')" == cosmos.native-build.v4 ]]; then
    run_dart_tool validate-v4 "$spec_file" || return 1
  elif jq -e '.buildInput | has("offlineDatasets")' "$spec_file" >/dev/null; then
    log "offlineDatasets requires native build v4"
    return 1
  fi

  verify_spec_hash_field "$spec_file"
  local common_dir input_digest
  common_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  input_digest="$(node "${common_dir}/native_digest.js" input "$spec_file" | tr -d '\n')"
  [[ "$input_digest" == "$(json_get "$spec_file" '.inputDigest')" ]] || {
    log "inputDigest does not match buildInput"
    exit 1
  }
}

normalize_sha256() {
  local raw="${1#sha256:}"
  raw="${raw//:/}"
  raw="${raw// /}"
  raw="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"
  if [[ ! "$raw" =~ ^[0-9a-f]{64}$ ]]; then
    log "value is not a SHA-256 digest"
    exit 1
  fi
  printf '%s' "$raw"
}

# Frozen specs store the package version on buildInput.app, and versionCode is a
# JSON number. A string, null, or config.ios copy is not a signing input.
read_app_version_code() {
  local file="$1" code
  require_cmd jq
  if ! code="$(jq -er 'if (.buildInput.app.versionCode|type)=="number" then .buildInput.app.versionCode else empty end' "$file")"; then
    log "buildInput.app.versionCode must be a JSON number"
    exit 1
  fi
  if [[ ! "$code" =~ ^[0-9]+$ ]]; then
    log "buildInput.app.versionCode must be an integer"
    exit 1
  fi
  printf '%s' "$code"
}

require_sign_receipt_fields() {
  local package_name="$1" version_name="$2" version_code="$3" cert="$4"
  assert_non_empty "sign package" "$package_name"
  assert_non_empty "sign versionName" "$version_name"
  if [[ ! "$version_code" =~ ^[0-9]+$ ]]; then
    log "refusing sign receipt without an integer versionCode"
    exit 1
  fi
  normalize_sha256 "$cert" >/dev/null
}

# A signed file without an accepted receipt is not a successful output.
discard_unreported_output() {
  local reported="$1" output="$2" input="${3:-}"
  if [[ "$reported" == 1 || -z "$output" || ! -f "$output" ]]; then
    return 0
  fi
  if [[ -n "$input" && "$output" == "$input" ]]; then
    log "refusing to remove signed output that aliases the input"
    return 0
  fi
  rm -f -- "$output"
}

# Record the signed file with the sign-stage credential. Finalize upload is
# authorized only when this exact size and digest were stored.
report_sign_result() {
  local target="$1" package_name="$2" version_name="$3" version_code="$4" cert="$5" artifact="$6"
  require_sign_receipt_fields "$package_name" "$version_name" "$version_code" "$cert"
  assert_non_empty "COSMOS_BUILD_CALLBACK_URL" "${COSMOS_BUILD_CALLBACK_URL:-}"
  assert_non_empty "COSMOS_BUILD_CREDENTIAL" "${COSMOS_BUILD_CREDENTIAL:-}"
  assert_non_empty "BUILD_RUN_ID" "${BUILD_RUN_ID:-}"
  [[ -f "$artifact" ]] || { log "signed artifact missing"; exit 1; }
  local cert_hex size digest receipt
  cert_hex="$(normalize_sha256 "$cert")"
  size="$(wc -c <"$artifact" | tr -d ' ')"
  digest="$(sha256_file "$artifact")"
  require_cmd curl
  require_cmd jq
  receipt="$(jq -n \
      --arg target "$target" \
      --arg packageName "$package_name" \
      --arg versionName "$version_name" \
      --argjson versionCode "$version_code" \
      --arg certSha256 "$cert_hex" \
      --argjson byteSize "$size" \
      --arg sha256 "$digest" \
      '{target: $target, packageName: $packageName, versionName: $versionName, versionCode: $versionCode, certSha256: $certSha256, byteSize: $byteSize, sha256: $sha256}')"
  curl "${PLATFORM_CURL_ARGS[@]}" --fail -sS -X POST \
    -H "Authorization: Bearer ${COSMOS_BUILD_CREDENTIAL}" \
    -H 'Content-Type: application/json' \
    --data-binary "$receipt" \
    "${COSMOS_BUILD_CALLBACK_URL%/}/build-runs/${BUILD_RUN_ID}/sign-results" >/dev/null
  jq --arg buildRunId "$BUILD_RUN_ID" '. + {buildRunId: $buildRunId, createdAt: now | todate}' \
    <<< "$receipt" > "$artifact.sign.json"
}

# Only execute the executor-owned package, never a source-provided signing tool.
run_dart_tool() {
  local executor_root
  executor_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  require_cmd dart
  dart run "${executor_root}/tools/cosmos_executor/bin/executor.dart" "$@"
}

ensure_android_build_tools_path() {
  local sdk_root="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/usr/local/lib/android/sdk}}"
  if [[ -d "${sdk_root}/build-tools" ]]; then
    local latest_bt
    latest_bt="$(find "${sdk_root}/build-tools" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
    if [[ -n "${latest_bt}" ]]; then
      case ":${PATH}:" in
        *":${latest_bt}:"*) ;;
        *) export PATH="${latest_bt}:${PATH}" ;;
      esac
      if [[ -n "${GITHUB_PATH:-}" && -w "${GITHUB_PATH}" ]]; then
        if ! grep -qxF "${latest_bt}" "${GITHUB_PATH}" 2>/dev/null; then
          printf '%s\n' "${latest_bt}" >>"${GITHUB_PATH}"
        fi
      fi
    fi
  fi
}
ensure_android_build_tools_path

apply_resolved_cosmos_base_url() {
  if [[ -n "${COSMOS_BUILD_RESOLVED_BASE_URL:-}" ]]; then
    local base="${COSMOS_BUILD_RESOLVED_BASE_URL%/}"
    export COSMOS_BUILD_AUTH_EXCHANGE_URL="${base}/build-auth/exchange"
    export COSMOS_BUILD_SPEC_URL="${base}/build-runs"
    export COSMOS_BUILD_CALLBACK_URL="${base}"
    export COSMOS_BUILD_SIGN_MATERIAL_URL="${base}"
    export COSMOS_BUILD_ARTIFACT_UPLOAD_URL="${base}"
  fi
}
apply_resolved_cosmos_base_url
