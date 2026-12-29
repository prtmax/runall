#!/usr/bin/env bash
# Offline contract tests for the native Flutter executor.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${ROOT_DIR}/scripts/lib/common.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/runall-native-contract-XXXXXX")"
trap 'rm -rf "$work"' EXIT

fixture="${ROOT_DIR}/scripts/tests/fixtures/android-apk-spec.json"
input_digest="$(node "${ROOT_DIR}/scripts/lib/native_digest.js" input "$fixture")"
jq --arg digest "$input_digest" '.inputDigest = $digest' "$fixture" > "$work/input.json"
spec_digest="$(node "${ROOT_DIR}/scripts/lib/native_digest.js" spec "$work/input.json")"
jq --arg digest "$spec_digest" '.specDigest = $digest' "$work/input.json" > "$work/spec.json"

BUILD_SPEC_FILE="$work/spec.json" "${ROOT_DIR}/scripts/load-build-spec" --output "$work/out.json" --run-id 900

log "contract: versioned multi-style appearance envelope"
jq '
  .schemaVersion = "cosmos.native-build.v2" |
  .buildInput.schemaVersion = "cosmos.native-build.v2" |
  .buildInput.appearance = {
    version: "app-appearance.v1", defaultStyleKey: "MELLOW",
    styles: [{styleKey: "MELLOW", name: "Mellow", defaultThemeRef: "1",
      features: .buildInput.features,
      themes: [.buildInput.themes[0] + {themeRef: "1", revision: 1}]}]
  }
' "$work/spec.json" > "$work/appearance-raw.json"
bind_spec_digests() {
  local source="$1" destination="$2" input_digest spec_digest
  input_digest="$(node "${ROOT_DIR}/scripts/lib/native_digest.js" input "$source")"
  jq --arg digest "$input_digest" '.inputDigest=$digest' "$source" > "$work/rebound-input.json"
  spec_digest="$(node "${ROOT_DIR}/scripts/lib/native_digest.js" spec "$work/rebound-input.json")"
  jq --arg digest "$spec_digest" '.specDigest=$digest' "$work/rebound-input.json" > "$destination"
}
bind_spec_digests "$work/appearance-raw.json" "$work/appearance.json"
BUILD_SPEC_FILE="$work/appearance.json" "${ROOT_DIR}/scripts/load-build-spec" --output "$work/appearance-out.json" --run-id 900
for invalid_appearance in \
  '.buildInput.schemaVersion="cosmos.native-build.v1"' \
  '.schemaVersion="cosmos.native-build.v1" | .buildInput.schemaVersion="cosmos.native-build.v1"' \
  'del(.buildInput.appearance)' \
  '.buildInput.appearance.defaultStyleKey="BREEZE"' \
  '.buildInput.appearance.styles[0].defaultThemeRef="missing"' \
  '.buildInput.appearance.styles += .buildInput.appearance.styles'; do
  jq "$invalid_appearance" "$work/appearance.json" > "$work/invalid-appearance-raw.json"
  bind_spec_digests "$work/invalid-appearance-raw.json" "$work/invalid-appearance.json"
  if BUILD_SPEC_FILE="$work/invalid-appearance.json" "${ROOT_DIR}/scripts/load-build-spec" --output "$work/rejected.json" 2>/dev/null; then
    log "invalid appearance envelope was accepted: $invalid_appearance"
    exit 1
  fi
done

jq '.buildInput.app.displayName = "tampered"' "$work/spec.json" > "$work/tampered.json"
if BUILD_SPEC_FILE="$work/tampered.json" "${ROOT_DIR}/scripts/load-build-spec" --output "$work/out.json" 2>/dev/null; then
  log "tampered native build input was accepted"
  exit 1
fi

jq '.targets = ["ipa"]' "$work/spec.json" > "$work/tampered.json"
if BUILD_SPEC_FILE="$work/tampered.json" "${ROOT_DIR}/scripts/load-build-spec" --output "$work/out.json" 2>/dev/null; then
  log "invalid Android targets were accepted"
  exit 1
fi

log "contract: Cosmos canonical build vectors and frozen HOME seeds"
# Vendored verbatim from cosmos@7d5c06711767819381920d2db8a72cfff4b80dc8:
# fornax/dalim/fixtures/native/canonical-vectors.json
vectors="${ROOT_DIR}/scripts/tests/fixtures/canonical-vectors.json"
for kind in build build-v2 build-v3 build-v3-unconfigured; do
  spec="$work/$kind.json"
  jq -e --arg kind "$kind" '
    .[] | select(.kind == $kind) |
    .spec + {
      status: "ready",
      schemaVersion: .normalized.schemaVersion,
      tenantId: .normalized.tenantId,
      appId: .normalized.appId,
      catalogId: .normalized.source.catalogId,
      buildInput: .normalized,
      inputDigest: .digest
    }
  ' "$vectors" > "$spec"
  actual="$(node "${ROOT_DIR}/scripts/lib/native_digest.js" input "$spec")"
  [[ "$actual" == "$(json_get "$spec" '.inputDigest')" ]] || { log "RFC 8785 $kind input digest mismatch"; exit 1; }
  if [[ "$kind" == build-v3* ]]; then
    BUILD_SPEC_FILE="$spec" "${ROOT_DIR}/scripts/load-build-spec" --output "$work/$kind-loaded.json"
    cmp "$spec" "$work/$kind-loaded.json"
  fi
done

expect_spec_rejected() {
  local spec="$1" diagnostic="$2"
  if BUILD_SPEC_FILE="$spec" "${ROOT_DIR}/scripts/load-build-spec" --output "$work/rejected.json" 2>"$work/rejected.log"; then
    log "invalid native build spec was accepted: $spec"
    exit 1
  fi
  grep -Fq "$diagnostic" "$work/rejected.log"
}

jq '.schemaVersion = "cosmos.native-build.v99" | .buildInput.schemaVersion = .schemaVersion' \
  "$work/build-v3.json" > "$work/unknown-raw.json"
bind_spec_digests "$work/unknown-raw.json" "$work/unknown.json"
expect_spec_rejected "$work/unknown.json" "unsupported native build schemaVersion"

jq 'del(.buildInput.homeSeed)' "$work/build-v3.json" > "$work/no-seed-raw.json"
bind_spec_digests "$work/no-seed-raw.json" "$work/no-seed.json"
expect_spec_rejected "$work/no-seed.json" "v3 native build spec requires a homeSeed object"

jq '.buildInput.homeSeed.items[0].label = "tampered"' "$work/build-v3.json" > "$work/tampered-seed.json"
expect_spec_rejected "$work/tampered-seed.json" "specDigest does not match immutable native build facts"
jq --arg digest "$(compute_spec_hash "$work/tampered-seed.json")" '.specDigest = $digest' \
  "$work/tampered-seed.json" > "$work/tampered-seed-rehashed.json"
expect_spec_rejected "$work/tampered-seed-rehashed.json" "inputDigest does not match buildInput"

log "contract: load the Dalim v4 golden spec and reject rebound invalid manifests"
cp "${ROOT_DIR}/scripts/tests/fixtures/build-v4.json" "$work/build-v4.json"
BUILD_SPEC_FILE="$work/build-v4.json" "${ROOT_DIR}/scripts/load-build-spec" --output "$work/build-v4-loaded.json"
cmp "$work/build-v4.json" "$work/build-v4-loaded.json"

jq '.buildInput.offlineDatasets[0].scope.tenantId = "999"' "$work/build-v4.json" > "$work/wrong-scope.json"
bind_spec_digests "$work/wrong-scope.json" "$work/rebound.json"
expect_spec_rejected "$work/rebound.json" "scope"
jq '.buildInput.offlineDatasets[1].payloadJson += " "' "$work/build-v4.json" > "$work/wrong-payload.json"
bind_spec_digests "$work/wrong-payload.json" "$work/rebound.json"
expect_spec_rejected "$work/rebound.json" "sha256"
for spec in "$work/spec.json" "$work/appearance.json" "$work/build-v3.json"; do
  jq '.buildInput.offlineDatasets = null' "$spec" > "$work/legacy-mixed.json"
  bind_spec_digests "$work/legacy-mixed.json" "$work/rebound.json"
  expect_spec_rejected "$work/rebound.json" "offlineDatasets requires native build v4"
done

log "contract: v3 and v4 specs reach the release assembler unchanged"
check_release_handoff() (
  local kind="$1"
  source "${ROOT_DIR}/scripts/lib/build_release.sh"
  SPEC="$work/$kind-loaded.json"
  WORKSPACE="$work/release-workspace-$kind"
  APP_DIR="$WORKSPACE/apps/rigel"
  RUNALL_RESOURCE_INDEX="$work/empty-resources.json"
  printf '{}\n' > "$RUNALL_RESOURCE_INDEX"
  mkdir -p "$WORKSPACE/tools/rigel_build"

  mock_assembler_dart() {
    if [[ "$*" == "pub get --enforce-lockfile" ]]; then
      return 0
    fi
    [[ "$1" == run && "$2" == "$WORKSPACE/tools/rigel_build/bin/assemble.dart" ]]
    cmp "$work/$kind.json" "$3"
    jq -e '. == {}' "$5" >/dev/null
    mkdir -p "$4/overlay"
    printf 'assembled\n' > "$4/overlay/assembly"
    jq '{platform} + .buildInput.app' "$3" > "$4/build-settings.json"
    jq '. as $spec | .buildInput.environment | {
      APP_ENV: .name, MERCURY_BASE_URL: .mercuryBaseUrl, RUNTIME_BASE_URL: .runtimeBaseUrl,
      RUNTIME_APP_BINDING: $spec.appId, RELEASE_CHANNEL: .releaseChannel
    }' "$3" > "$4/dart-defines.json"
  }

  RUNALL_DART=mock_assembler_dart
  generate_frozen_release "$work/release-output-$kind/generated"
  [[ "$FROZEN_APPLICATION_ID" == "$(json_get "$SPEC" '.buildInput.app.applicationId')" ]]
  cmp "$work/release-output-$kind/generated/overlay/assembly" "$APP_DIR/assembly"
)
check_release_handoff build-v3
check_release_handoff build-v4

printf '{"buildInput":{"tokens":{"one":1e-7,"large":1e30,"astral":"😀","bmp":"�"}}}\n' > "$work/jcs.json"
number_digest="$(node "${ROOT_DIR}/scripts/lib/native_digest.js" input "$work/jcs.json")"
expected_number_digest="$(printf '%s' '{"tokens":{"astral":"😀","bmp":"�","large":1e+30,"one":1e-7}}' | sha256sum | awk '{print $1}')"
[[ "$number_digest" == "$expected_number_digest" ]] || { log "JCS number or UTF-16 ordering drifted"; exit 1; }

log "contract: build source is pinned to reviewed Orion authority"
[[ "$(source_origin_url prtmax/orion)" == "https://github.com/prtmax/orion.git" ]]
[[ "$(source_origin_url https://github.com/prtmax/orion.git)" == "https://github.com/prtmax/orion.git" ]]
if (source_origin_url prtmax/unreviewed) >/dev/null 2>&1; then
  log "untrusted source repository was accepted"
  exit 1
fi
jq '.buildInput.source.repository = "attacker/orion"' "$work/spec.json" > "$work/untrusted.json"
if BUILD_SPEC_FILE="$work/untrusted.json" "${ROOT_DIR}/scripts/load-build-spec" --output "$work/out.json" 2>/dev/null; then
  log "build spec selected an arbitrary executable repository"
  exit 1
fi
log "contract: checkout supports source.ref (latest, main, tag, and commit fallback) without mandatory lockDigest"
mkdir -p "$work/git-bin"
printf 'packages: {}\n' > "$work/mock-lock"
cat > "$work/git-bin/git" <<'MOCKGIT'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${MOCK_GIT_LOG:?}"
if [[ "$1" == "-c" ]]; then shift 2; fi
if [[ "$1" == "init" ]]; then mkdir -p "$2/.git"; exit 0; fi
if [[ "$1" == "clone" && "$2" == "--mirror" ]]; then mkdir -p "$4"; exit 0; fi
if [[ "$1" == "-C" ]]; then
  root="$2"; shift 2
  case "$1 $2" in
    "remote get-url") printf 'https://github.com/prtmax/orion.git\n'; exit 0 ;;
    "ls-remote --exit-code")
      [[ "$5" == "refs/tags/${MOCK_LATEST_TAG:-}" ]] || exit 2
      exit 0
      ;;
    "checkout --detach")
      mkdir -p "$root/tools/rigel_build/bin" "$root/apps/rigel"
      printf 'assembler\n' > "$root/tools/rigel_build/bin/assemble.dart"
      cp "${MOCK_LOCK:?}" "$root/pubspec.lock"
      printf 'dependencies:\n  psdk:\n    git: https://github.com/prtmax/psdk.git\n' > "$root/pubspec.yaml"
      exit 0
      ;;
    "rev-parse HEAD") printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'; exit 0 ;;
  esac
  exit 0
fi
exit 0
MOCKGIT
chmod +x "$work/git-bin/git"

# 1. latest ref with tag available and empty lockDigest/commit
jq '.buildInput.source.ref="latest" | del(.buildInput.source.commit) | del(.buildInput.source.lockDigest)' "$work/spec.json" > "$work/ref-latest-raw.json"
bind_spec_digests "$work/ref-latest-raw.json" "$work/ref-latest-spec.json"
: > "$work/git.log"
MOCK_LATEST_TAG="v1.0.0" MOCK_LOCK="$work/mock-lock" MOCK_GIT_LOG="$work/git.log" PATH="$work/git-bin:$PATH" \
  COSMOS_BUILD_REPOSITORY_TOKEN=secret-token "${ROOT_DIR}/scripts/checkout-source" \
  --spec "$work/ref-latest-spec.json" --workspace "$work/latest-tag-source"
grep -q 'fetch --no-tags --force origin -- refs/tags/v1.0.0' "$work/git.log"
grep -q 'checkout --detach FETCH_HEAD' "$work/git.log"
grep -q "clone --mirror https://github.com/prtmax/psdk.git $work/latest-tag-source/.git/runall-mirrors/psdk.git" "$work/git.log"
[[ -d "$work/latest-tag-source/.git/runall-mirrors/psdk.git" ]]
if grep -q 'secret-token@' "$work/git.log"; then
  log "repository token was embedded in the remote URL"
  exit 1
fi

# 2. latest ref fallback to origin/main when repository has no tags
: > "$work/git.log"
MOCK_LATEST_TAG="" MOCK_LOCK="$work/mock-lock" MOCK_GIT_LOG="$work/git.log" PATH="$work/git-bin:$PATH" \
  "${ROOT_DIR}/scripts/checkout-source" \
  --spec "$work/ref-latest-spec.json" --workspace "$work/latest-main-source"
grep -q 'refs/heads/main:refs/remotes/origin/main' "$work/git.log"
grep -q 'checkout --detach refs/remotes/origin/main' "$work/git.log"

# 3. main ref and specific tag ref
jq '.buildInput.source.ref="main" | del(.buildInput.source.commit) | del(.buildInput.source.lockDigest)' "$work/spec.json" > "$work/ref-main-raw.json"
bind_spec_digests "$work/ref-main-raw.json" "$work/ref-main-spec.json"
: > "$work/git.log"
MOCK_LOCK="$work/mock-lock" MOCK_GIT_LOG="$work/git.log" PATH="$work/git-bin:$PATH" \
  "${ROOT_DIR}/scripts/checkout-source" --spec "$work/ref-main-spec.json" --workspace "$work/main-source"
grep -q 'checkout --detach refs/remotes/origin/main' "$work/git.log"

"${ROOT_DIR}/scripts/tests/private-git-mirrors.sh" "$work/ref-main-spec.json"

jq '.buildInput.source.ref="v1.0.0" | del(.buildInput.source.commit) | del(.buildInput.source.lockDigest)' "$work/spec.json" > "$work/ref-tag-raw.json"
bind_spec_digests "$work/ref-tag-raw.json" "$work/ref-tag-spec.json"
: > "$work/git.log"
MOCK_LOCK="$work/mock-lock" MOCK_GIT_LOG="$work/git.log" PATH="$work/git-bin:$PATH" \
  "${ROOT_DIR}/scripts/checkout-source" --spec "$work/ref-tag-spec.json" --workspace "$work/tag-source"
grep -q 'fetch --no-tags --force origin -- v1.0.0' "$work/git.log"
grep -q 'checkout --detach FETCH_HEAD' "$work/git.log"

(
  export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.test
  export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
  git init -q -b main "$work/orion"
  git -C "$work/orion" commit -qm release --allow-empty
  release_sha="$(git -C "$work/orion" rev-parse HEAD)"
  git -C "$work/orion" tag -a v1.0.0 -m release
  git -C "$work/orion" tag docs/archive
  git -C "$work/orion" branch release/test
  git -C "$work/orion" commit -qm newer --allow-empty
  main_sha="$(git -C "$work/orion" rev-parse HEAD)"
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$work/orion.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/prtmax/orion.git
  check_resolution() {
    jq --arg ref "$1" --arg version "$2" '.buildInput.source.ref=$ref | .buildInput.app.versionName=$version' "$work/ref-latest-raw.json" > "$work/resolve.json"
    bind_spec_digests "$work/resolve.json" "$work/resolve-spec.json"
    "$ROOT_DIR/scripts/checkout-source" --spec "$work/resolve-spec.json" --workspace "$work/resolve-$4" --resolve-only
    [[ "$(cat "$work/resolve-$4/.git/runall-resolved-sha")" == "$3" ]]
  }
  check_resolution latest 1.0.0 "$release_sha" exact
  check_resolution latest v1.0.0 "$release_sha" prefixed
  check_resolution latest 1.0.1 "$main_sha" missing
  check_resolution release/test 1.0.1 "$release_sha" branch
  check_resolution v1.0.0 1.0.1 "$release_sha" tag
  check_resolution "${release_sha:0:8}" 1.0.1 "$release_sha" short
  check_resolution "$release_sha" 1.0.1 "$release_sha" full
)

# 3b. explicit source.ref with embedded provenance commit and a different valid nonzero lockDigest succeeds
jq '.buildInput.source.ref="v1.0.0" | .buildInput.source.commit="1111111111111111111111111111111111111111" | .buildInput.source.lockDigest="dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"' "$work/spec.json" > "$work/ref-provenance-raw.json"
bind_spec_digests "$work/ref-provenance-raw.json" "$work/ref-provenance-spec.json"
: > "$work/git.log"
MOCK_LOCK="$work/mock-lock" MOCK_GIT_LOG="$work/git.log" PATH="$work/git-bin:$PATH" \
  "${ROOT_DIR}/scripts/checkout-source" --spec "$work/ref-provenance-spec.json" --workspace "$work/ref-provenance-source"
grep -q 'checkout --detach FETCH_HEAD' "$work/git.log"

# 3c. legacy commit-only spec still enforces nonzero lockDigest
if MOCK_LOCK="$work/mock-lock" MOCK_GIT_LOG="$work/git.log" PATH="$work/git-bin:$PATH" \
  "${ROOT_DIR}/scripts/checkout-source" --spec "$work/spec.json" --workspace "$work/legacy-bad-lock" >/dev/null 2>&1; then
  log "legacy commit-only spec with mismatched lockDigest was accepted"
  exit 1
fi

# 4. ensure-flutter prefers workspace .fvmrc over empty or mismatched buildInput.source.flutterVersion
mkdir -p "$work/flutter-ws" "$work/flutter-bin"
printf '{"flutter":"3.41.2"}\n' > "$work/flutter-ws/.fvmrc"
cat > "$work/flutter-bin/flutter" <<'MOCKFLUTTER'
#!/usr/bin/env bash
printf 'Flutter 3.41.2 • channel stable\n'
MOCKFLUTTER
cat > "$work/flutter-bin/dart" <<'MOCKDART'
#!/usr/bin/env bash
printf 'Dart SDK version: 3.11.0\n'
MOCKDART
chmod +x "$work/flutter-bin/flutter" "$work/flutter-bin/dart"
jq '.buildInput.source.ref="latest" | .buildInput.source.flutterVersion="" | del(.buildInput.source.commit) | del(.buildInput.source.lockDigest)' "$work/spec.json" > "$work/flutter-raw.json"
bind_spec_digests "$work/flutter-raw.json" "$work/flutter-spec.json"
RUNALL_FLUTTER="$work/flutter-bin/flutter" RUNALL_DART="$work/flutter-bin/dart" \
  "${ROOT_DIR}/scripts/ensure-flutter" --spec "$work/flutter-spec.json" --workspace "$work/flutter-ws" --env-file "$work/flutter.env"

mkdir -p "$work/fvm-home" "$work/no-fvm-bin"
ln -sf "$(command -v jq)" "$work/no-fvm-bin/jq"
ln -sf "$(command -v node)" "$work/no-fvm-bin/node"
cat > "$work/fvm-install.sh" <<'EOF'
#!/usr/bin/env bash
printf '\nInstalling FVM...\nDone!\n\n'
mkdir -p "${HOME}/.local/bin"
cat > "${HOME}/.local/bin/fvm" <<'MOCKFVM'
#!/usr/bin/env bash
printf '\nDownloading Flutter SDK 3.41.2...\n\nExtracting...\n'
target_dir="${FVM_CACHE_PATH:-${HOME}/fvm}/versions/3.41.2/bin"
mkdir -p "${target_dir}"
cp "${MOCK_FLUTTER_SRC_DIR}/flutter" "${target_dir}/flutter"
cp "${MOCK_FLUTTER_SRC_DIR}/dart" "${target_dir}/dart"
chmod +x "${target_dir}/flutter" "${target_dir}/dart"
MOCKFVM
chmod +x "${HOME}/.local/bin/fvm"
EOF
chmod +x "$work/fvm-install.sh"
MOCK_FLUTTER_SRC_DIR="$work/flutter-bin" HOME="$work/fvm-home" PATH="$work/no-fvm-bin:/usr/bin:/bin" RUNALL_FVM_INSTALL_SCRIPT="$work/fvm-install.sh" \
  "${ROOT_DIR}/scripts/ensure-flutter" --spec "$work/flutter-spec.json" --workspace "$work/flutter-ws" --env-file "$work/fvm-noisy.env"
grep -q "fvm/versions/3.41.2/bin/flutter" "$work/fvm-noisy.env"
grep -q "fvm/versions/3.41.2/bin/dart" "$work/fvm-noisy.env"

# Warm Flutter SDK cache hit skips FVM installation completely
cat > "$work/fvm-install-fail.sh" <<'EOF'
#!/usr/bin/env bash
echo "should not install fvm on warm Flutter SDK cache hit" >&2
exit 99
EOF
chmod +x "$work/fvm-install-fail.sh"
HOME="$work/fvm-home" PATH="$work/no-fvm-bin:/usr/bin:/bin" RUNALL_FVM_INSTALL_SCRIPT="$work/fvm-install-fail.sh" \
  "${ROOT_DIR}/scripts/ensure-flutter" --spec "$work/flutter-spec.json" --workspace "$work/flutter-ws" --env-file "$work/fvm-cached.env"
grep -q "fvm/versions/3.41.2/bin/flutter" "$work/fvm-cached.env"
grep -q "fvm/versions/3.41.2/bin/dart" "$work/fvm-cached.env"

log "contract: OIDC exchange sends run-bound token and persists only stage credential"
node "${ROOT_DIR}/scripts/tests/oidc-exchange-retry.test.cjs"
bash "${ROOT_DIR}/scripts/tests/ios-signing-compatibility.sh"
bash "${ROOT_DIR}/scripts/tests/ios-swift-support.sh"
mock_bin="$work/mock-bin"
mkdir -p "$mock_bin"
cat > "$mock_bin/curl" <<'MOCK'
#!/usr/bin/env bash
for ((i=1; i<=$#; i++)); do
  if [[ "${!i}" == "--output" ]]; then
    next=$((i+1)); exec > "${!next}"
  fi
done
while [[ $# -gt 0 ]]; do
  if [[ "$1" == "--data-binary" ]]; then
    printf '%s\n' "$2" > "${MOCK_PAYLOAD:?}"
    printf '{"accessToken":"stage-token"}\n'
    exit 0
  fi
  shift
done
exit 1
MOCK
chmod +x "$mock_bin/curl"
MOCK_PAYLOAD="$work/exchange.json" COSMOS_BUILD_AUTH_EXCHANGE_URL=https://api.example.test/exchange \
  COSMOS_BUILD_OIDC_TOKEN=github-oidc BUILD_RUN_ID=900 PATH="$mock_bin:$PATH" \
  "${ROOT_DIR}/scripts/exchange-build-credential" --run-id 900 --output-env "$work/stage.env"
jq -e '.runId == "900" and .githubOidcToken == "github-oidc"' "$work/exchange.json" >/dev/null
grep -qx 'COSMOS_BUILD_CREDENTIAL=stage-token' "$work/stage.env"
if grep -q 'github-oidc' "$work/stage.env"; then
  log "OIDC token leaked to the job environment"
  exit 1
fi

cat > "$mock_bin/curl" <<'MOCK'
#!/usr/bin/env bash
for ((i=1; i<=$#; i++)); do
  if [[ "${!i}" == "--output" ]]; then
    next=$((i+1)); exec > "${!next}"
  fi
done
url="${@: -1}"
if [[ "$url" == "${MOCK_FAIL_EXCHANGE_URL:-}" ]]; then
  exit 22
fi
for ((i=1; i<=$#; i++)); do
  if [[ "${!i}" == "--data-binary" ]]; then
    next=$((i+1))
    printf '%s\n' "${!next}" > "${MOCK_PAYLOAD:?}"
    printf '{"accessToken":"fallback-token"}\n'
    exit 0
  fi
done
exit 1
MOCK
chmod +x "$mock_bin/curl"
: > "$work/no-fallback.env"
if MOCK_PAYLOAD="$work/exchange-fallback.json" \
  MOCK_FAIL_EXCHANGE_URL="https://mercury-stg.iprtapp.com/api/v1/runtime/internal/build-auth/exchange" \
  COSMOS_BUILD_AUTH_EXCHANGE_URL="https://mercury-stg.iprtapp.com/api/v1/runtime/internal/build-auth/exchange" \
  COSMOS_BUILD_OIDC_TOKEN=github-oidc BUILD_RUN_ID=901 PATH="$mock_bin:$PATH" \
  "${ROOT_DIR}/scripts/exchange-build-credential" --run-id 901 --output-env "$work/no-fallback.env" >/dev/null 2>&1; then
  echo "expected OIDC exchange to fail fast without fallback" >&2
  exit 1
fi
[[ ! -s "$work/no-fallback.env" ]]

(
  export COSMOS_BUILD_AUTH_EXCHANGE_URL="https://mercury-stg.iprtapp.com/api/v1/runtime/internal/build-auth/exchange"
  export COSMOS_BUILD_SPEC_URL="https://mercury-stg.iprtapp.com/api/v1/runtime/internal/build-runs"
  export COSMOS_BUILD_CALLBACK_URL="https://mercury-stg.iprtapp.com/api/v1/runtime/internal"
  export COSMOS_BUILD_SIGN_MATERIAL_URL="https://mercury-stg.iprtapp.com/api/v1/runtime/internal"
  export COSMOS_BUILD_ARTIFACT_UPLOAD_URL="https://mercury-stg.iprtapp.com/api/v1/runtime/internal"
  export COSMOS_BUILD_RESOLVED_BASE_URL="https://p8018.birch.iprtapp.com/api/v1/runtime/internal/"
  source "${ROOT_DIR}/scripts/lib/common.sh"
  [[ "${COSMOS_BUILD_AUTH_EXCHANGE_URL}" == "https://p8018.birch.iprtapp.com/api/v1/runtime/internal/build-auth/exchange" ]]
  [[ "${COSMOS_BUILD_SPEC_URL}" == "https://p8018.birch.iprtapp.com/api/v1/runtime/internal/build-runs" ]]
  [[ "${COSMOS_BUILD_CALLBACK_URL}" == "https://p8018.birch.iprtapp.com/api/v1/runtime/internal" ]]
  [[ "${COSMOS_BUILD_SIGN_MATERIAL_URL}" == "https://p8018.birch.iprtapp.com/api/v1/runtime/internal" ]]
  [[ "${COSMOS_BUILD_ARTIFACT_UPLOAD_URL}" == "https://p8018.birch.iprtapp.com/api/v1/runtime/internal" ]]
)

log "contract: callback remains run-bound"
cat > "$mock_bin/curl" <<'MOCK'
#!/usr/bin/env bash
for ((i=1; i<=$#; i++)); do
  if [[ "${!i}" == "--output" ]]; then
    next=$((i+1)); exec > "${!next}"
  fi
done
joined="$*"
data=""
prev=""
for arg in "$@"; do
  if [[ "$prev" == "--data-binary" ]]; then data="$arg"; fi
  prev="$arg"
done
if [[ "$joined" == *"/events"* ]]; then
  printf '%s\n' "$data" > "${MOCK_EVENT_PAYLOAD:?}"
  exit 0
fi
if [[ "$joined" == *"/sign-results"* ]]; then
  printf '{}\n'
  exit 0
fi

exit 1
MOCK
chmod +x "$mock_bin/curl"
MOCK_EVENT_PAYLOAD="$work/event.json" PATH="$mock_bin:$PATH" COSMOS_BUILD_CALLBACK_URL=https://api.example.test/internal \
  COSMOS_BUILD_CREDENTIAL=stage-token BUILD_RUN_ID=900 GITHUB_RUN_ID=123 GITHUB_RUN_ATTEMPT=2 \
  GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=prtmax/runall \
  "${ROOT_DIR}/scripts/report-result" --status running --phase prepare --run-id 900
jq -e '.status=="running" and .phase=="prepare" and .externalRunId=="123"' "$work/event.json" >/dev/null
log "contract: frozen packaging response is exact, bounded, and digest verified"
mkdir -p "$work/packaging"
printf 'png-bytes' > "$work/packaging/icon.png"
resource_digest="$(sha256_file "$work/packaging/icon.png")"
jq --arg digest "$resource_digest" '.buildInput.resources = [{kind:"app_icon",key:"app_icon",ref:"app-studio/icon/1",digest:$digest,contentType:"image/png"}]' "$work/spec.json" > "$work/resource-raw.json"
resource_input="$(node "${ROOT_DIR}/scripts/lib/native_digest.js" input "$work/resource-raw.json")"
jq --arg digest "$resource_input" '.inputDigest=$digest' "$work/resource-raw.json" > "$work/resource-input.json"
resource_spec="$(node "${ROOT_DIR}/scripts/lib/native_digest.js" spec "$work/resource-input.json")"
jq --arg digest "$resource_spec" '.specDigest=$digest' "$work/resource-input.json" > "$work/resource-spec.json"
base64 -w0 "$work/packaging/icon.png" > "$work/packaging/icon.base64"
jq -n --arg digest "$resource_digest" --rawfile content "$work/packaging/icon.base64" '[{ref:"app-studio/icon/1",digest:$digest,contentType:"image/png",contentBase64:$content}]' > "$work/packaging/response.json"
COSMOS_BUILD_PACKAGING_RESOURCES_FILE="$work/packaging/response.json" \
  "${ROOT_DIR}/scripts/fetch-packaging-resources" --spec "$work/resource-spec.json" --output "$work/packaging/output"
"${ROOT_DIR}/scripts/stage-frozen-resources" --spec "$work/resource-spec.json" \
  --index "$work/packaging/output/index.json" --output "$work/packaging/staged"
printf 'tampered' > "$work/packaging/tampered.bin"
base64 -w0 "$work/packaging/tampered.bin" > "$work/packaging/tampered.base64"
jq --rawfile content "$work/packaging/tampered.base64" '.[0].contentBase64=$content' "$work/packaging/response.json" > "$work/packaging/bad.json"
if COSMOS_BUILD_PACKAGING_RESOURCES_FILE="$work/packaging/bad.json" \
  "${ROOT_DIR}/scripts/fetch-packaging-resources" --spec "$work/resource-spec.json" --output "$work/packaging/rejected" >/dev/null 2>&1; then
  log "packaging bytes with a mismatched digest were accepted"
  exit 1
fi
jq '.[0].password="secret"' "$work/packaging/response.json" > "$work/packaging/extra.json"
if COSMOS_BUILD_PACKAGING_RESOURCES_FILE="$work/packaging/extra.json" \
  "${ROOT_DIR}/scripts/fetch-packaging-resources" --spec "$work/resource-spec.json" --output "$work/packaging/extra-output" >/dev/null 2>&1; then
  log "unexpected packaging response field was accepted"
  exit 1
fi

log "contract: signing identity comes from immutable native input"
[[ "$(read_app_version_code "$work/spec.json")" == 1 ]]
jq '.buildInput.app.versionCode="1"' "$work/spec.json" > "$work/string-version.json"
if (read_app_version_code "$work/string-version.json") >/dev/null 2>&1; then
  log "string versionCode was accepted for signing"
  exit 1
fi
if (require_sign_receipt_fields com.example.native 1.0.0 1 invalid) >/dev/null 2>&1; then
  log "invalid signing certificate digest was accepted"
  exit 1
fi
for script in sign-android sign-aab sign-ios; do
  grep -q '\.buildInput\.app' "${ROOT_DIR}/scripts/$script"
  grep -q 'report_sign_result' "${ROOT_DIR}/scripts/$script"
done

mkdir -p "$work/sign-bin"
cat > "$work/sign-bin/zipalign" <<'MOCK'
#!/usr/bin/env bash
cp "${@: -2:1}" "${@: -1}"
MOCK
cat > "$work/sign-bin/aapt" <<'MOCK'
#!/usr/bin/env bash
printf "package: name='com.example.native' versionCode='1' versionName='1.0.0'\n"
MOCK
cat > "$work/sign-bin/apksigner" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == "sign" ]]; then
  out_file=""
  key_pass_arg=""
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--out" ]]; then
      out_file="$2"
    elif [[ "$1" == "--key-pass" ]]; then
      key_pass_arg="$2"
    fi
    shift
  done
  if [[ -n "${MOCK_REQUIRE_KEY_PASS:-}" && "$key_pass_arg" != "${MOCK_REQUIRE_KEY_PASS}" ]]; then
    exit 2
  fi
  if [[ -n "$out_file" ]]; then
    printf "signed-apk" > "$out_file"
    exit 0
  fi
  exit 1
fi
if [[ "$1" == "verify" && "$2" == "--print-certs" ]]; then
  printf "%s\n" "${MOCK_APKSIGNER_CERT_LINE}"
  exit 0
fi
exit 0
MOCK
chmod +x "$work/sign-bin/zipalign" "$work/sign-bin/aapt" "$work/sign-bin/apksigner"
printf "unsigned-apk" > "$work/unsigned.apk"
printf "dummy-ks" > "$work/dummy.jks"
cert_hex="eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
for cert_line in \
  "Signer #1 certificate SHA-256 digest: ${cert_hex}" \
  "V3.0 Signer: certificate SHA-256 digest: ${cert_hex}"; do
  MOCK_APKSIGNER_CERT_LINE="$cert_line" \
    MOCK_EVENT_PAYLOAD="$work/sign-event.json" \
    PATH="$work/sign-bin:$mock_bin:$PATH" \
    COSMOS_BUILD_CALLBACK_URL=https://api.example.test/internal \
    COSMOS_BUILD_CREDENTIAL=sign-token \
    BUILD_RUN_ID=900 \
    MOCK_REQUIRE_KEY_PASS="pass:pass" \
    ANDROID_KEYSTORE_PATH="$work/dummy.jks" \
    ANDROID_KEYSTORE_PASSWORD="pass" \
    ANDROID_KEY_PASSWORD="wrong-distinct-key-pass" \
    ANDROID_KEY_ALIAS="upload" \
    "${ROOT_DIR}/scripts/sign-android" \
      --spec "$work/spec.json" \
      --input "$work/unsigned.apk" \
      --output "$work/signed.apk" \
      --expected-fingerprint "$cert_hex"
done

cat > "$work/sign-bin/jarsigner" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == "-verify" ]]; then
  exit 0
fi
exit 0
MOCK
cat > "$work/sign-bin/keytool" <<'MOCK'
#!/usr/bin/env bash
printf "  SHA256: %s\n" "${MOCK_KEYTOOL_CERT_HEX}"
MOCK
chmod +x "$work/sign-bin/jarsigner" "$work/sign-bin/keytool"
mkdir -p "$work/aab-tree/base/manifest"
printf '<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="com.example.native" android:versionCode="1" android:versionName="1.0.0"/>' > "$work/aab-tree/base/manifest/AndroidManifest.xml"
(cd "$work/aab-tree" && zip -qry "$work/unsigned.aab" base)
MOCK_KEYTOOL_CERT_HEX="$cert_hex"   PATH="$work/sign-bin:$mock_bin:$PATH"   COSMOS_BUILD_CALLBACK_URL=https://api.example.test/internal   COSMOS_BUILD_CREDENTIAL=sign-token   BUILD_RUN_ID=900   ANDROID_KEYSTORE_PATH="$work/dummy.jks"   ANDROID_KEYSTORE_PASSWORD="pass"   ANDROID_KEY_PASSWORD="pass"   ANDROID_KEY_ALIAS="upload"   "${ROOT_DIR}/scripts/sign-aab"     --spec "$work/spec.json"     --input "$work/unsigned.aab"     --output "$work/signed.aab"     --expected-fingerprint "$cert_hex"

log "contract: compile stages remain uncredentialed and signing/finalize stay isolated"
(cd "${ROOT_DIR}/tools/cosmos_executor" && dart test test/workflow_test.dart test/chunk_prepare_test.dart test/workflow_yaml_test.dart)
if grep -q 'COSMOS_BUILD_REPOSITORY_TOKEN\|COSMOS_BUILD_CREDENTIAL\|id-token' "${ROOT_DIR}/scripts/build-android" "${ROOT_DIR}/scripts/build-ios"; then
  log "compile script references a privileged credential"
  exit 1
fi
if ! grep -q -- '--target-platform android-arm,android-arm64' "${ROOT_DIR}/scripts/build-android"; then
  log "build-android must restrict release builds to ARM ABIs (android-arm,android-arm64)"
  exit 1
fi
if ! grep -q 'CODE_SIGN_ENTITLEMENTS' "${ROOT_DIR}/scripts/build-ios"; then
  log "build-ios must strip CODE_SIGN_ENTITLEMENTS before unsigned --no-codesign Xcode builds"
  exit 1
fi

if rg -n 'cosmos\.release-build\.v1|generate_release_build|bundled\.json' \
  "${ROOT_DIR}/scripts" "${ROOT_DIR}/.github" "${ROOT_DIR}/README.md" \
  -g '!run-contract-tests.sh'; then
  log "legacy Release Build protocol remains in active executor paths"
  exit 1
fi


log "contract: signed artifact filename resolution, sanitization, and legacy fallback"
(
  # shellcheck source=scripts/lib/artifact_bundle.sh
  source "${ROOT_DIR}/scripts/lib/artifact_bundle.sh"
  jq '.appCode = "vividprint" | .buildInput.app.versionName = "0.0.2"' "$work/spec.json" > "$work/appcode-spec.json"
  [[ "$(resolve_artifact_file_name "$work/appcode-spec.json" apk app-release.apk)" == "vividprint-0.0.2.apk" ]]
  [[ "$(resolve_artifact_file_name "$work/appcode-spec.json" aab app-release.aab)" == "vividprint-0.0.2.aab" ]]
  [[ "$(resolve_artifact_file_name "$work/appcode-spec.json" ipa Runner.ipa)" == "vividprint-0.0.2.ipa" ]]

  jq '.appCode = " ../Vivid Print..Pro/ " | .buildInput.app.versionName = "1.2.3+45"' "$work/spec.json" > "$work/sanitized-spec.json"
  [[ "$(resolve_artifact_file_name "$work/sanitized-spec.json" apk app-release.apk)" == "vivid-print.pro-1.2.3-45.apk" ]]

  jq '.appKey = "Label_Studio" | .buildInput.app.versionName = "2.1.0"' "$work/spec.json" > "$work/appkey-spec.json"
  [[ "$(resolve_artifact_file_name "$work/appkey-spec.json" aab app-release.aab)" == "label_studio-2.1.0.aab" ]]

  jq '.buildInput.app.appCode = "StudioOne" | .buildInput.app.versionName = "3.0.0"' "$work/spec.json" > "$work/nested-appcode-spec.json"
  [[ "$(resolve_artifact_file_name "$work/nested-appcode-spec.json" ipa Runner.ipa)" == "studioone-3.0.0.ipa" ]]

  # Legacy fallback when appCode or versionName is absent or unsanitizable
  [[ "$(resolve_artifact_file_name "$work/spec.json" apk app-release.apk)" == "app-release.apk" ]]
  [[ "$(resolve_artifact_file_name "$work/spec.json" aab app-release.aab)" == "app-release.aab" ]]
  [[ "$(resolve_artifact_file_name "$work/spec.json" ipa Runner.ipa)" == "Runner.ipa" ]]
  jq '.appCode = "vividprint" | .buildInput.app.versionName = ""' "$work/spec.json" > "$work/no-version-spec.json"
  [[ "$(resolve_artifact_file_name "$work/no-version-spec.json" apk app-release.apk)" == "app-release.apk" ]]
  jq '.appCode = "打印!!!" | .buildInput.app.versionName = "0.0.2"' "$work/spec.json" > "$work/unicode-appcode-spec.json"
  [[ "$(resolve_artifact_file_name "$work/unicode-appcode-spec.json" apk app-release.apk)" == "app-release.apk" ]]

  # Length bound guarantees {fileName}.zip <= 255 characters
  long_code="$(printf 'x%.0s' {1..280})"
  jq --arg code "$long_code" '.appCode = $code | .buildInput.app.versionName = "0.0.2"' "$work/spec.json" > "$work/long-appcode-spec.json"
  bounded_name="$(resolve_artifact_file_name "$work/long-appcode-spec.json" apk app-release.apk)"
  [[ "${#bounded_name}" -le 251 ]]
  [[ "$bounded_name" == *-0.0.2.apk ]]
  [[ "$bounded_name" != *..* ]]
)

mkdir -p "$work/android-sdk/build-tools/34.0.0" "$work/android-sdk/build-tools/35.0.1"
: > "$work/github_path"
ANDROID_HOME="$work/android-sdk" GITHUB_PATH="$work/github_path" ensure_android_build_tools_path
grep -qxF "$work/android-sdk/build-tools/35.0.1" "$work/github_path"

log "native executor contract tests passed"
