# runall

`runall` is the controlled GitHub Actions executor for Cosmos native Flutter app builds.
Mercury dispatches this repository with a single platform **build run id**; repository
commits, frozen build specs, signing material, and upload credentials are resolved on the
server and exposed to jobs only through short-lived Cosmos build credentials (OIDC exchange).

## Dispatch contract (phase B wiring)

The workflow run name is `cosmos-build-<build_run_id>` so Mercury can reconcile
a dispatch that did not return a GitHub run id. Trigger `.github/workflows/android-build.yml` with:

```json
{
  "ref": "<pinned runall revision>",
  "inputs": { "build_run_id": "<primary-run-id>", "build_run_ids": "<primary-run-id>,<sibling-run-id>" }
}
```

The dispatch workflow calls three reusable workflows for the sensitive stages
(`reusable-prepare.yml`, `reusable-sign-android.yml`, `reusable-finalize-android.yml`),
each pinned to a full commit SHA. Update that pin in the same change that edits a
sensitive workflow. The contract test rebuilds those commits from checked-in
objects, so a depth-1 pull request checkout can prove the pin without fetching
ancestors.
The compile job is an ordinary job with `contents: read` only: no `id-token: write`,
no repository token, and no signing material. Prepare checks out the frozen source
and uploads that workspace. Finalize still runs when compile or sign fails so the
platform receives a failed callback.

The build source is fixed to `prtmax/orion`. Prepare fetches the trusted `main`
ref and accepts a frozen commit only when it is an ancestor of that ref. A feature
branch, pull request ref, fork, or repository named by a build payload cannot
supply executable assembler code. Publish a catalog for production only after its
Orion commit has merged into the trusted `main` history.

| Job | Purpose | Sensitive access |
|-----|---------|------------------|
| `prepare` | OIDC exchange, load frozen spec, recompute canonical hash and resource digests, checkout source | Read spec + resources; clone token stays in this job |
| `build-android` | Flutter release APK/AAB from the prepared workspace, unsigned | None |
| `sign-android` | APK zipalign/apksigner or AAB jarsigner, version and certificate checks | Sign material only |
| `finalize-android` | Presigned upload + terminal callback, including upstream failure | Upload + finalize scope |
| `build-ios` | Unsigned `flutter build ios --release --no-codesign` | None |
| `sign-ios` | Certificate, profile, team, and bundle checks, then IPA packaging | Sign material only |
| `finalize-ios` | Presigned IPA upload + terminal callback, including upstream failure | Upload + finalize scope |

Real keystore, Apple certificate, object storage, and device install checks stay outside
this repository. Missing material or tools fail the job; they do not produce a debug package.

## Scripts

The executor accepts immutable `cosmos.native-build.v1` snapshots and
v2–v4 snapshots containing an `app-appearance.v1` envelope.
The outer and input schema versions must match. Appearance is forbidden on v1;
v2–v4 require a unique style collection with a valid default style and default
theme for each style. The reviewed Orion assembler validates complete feature
coverage, theme snapshots and the default-style projection before generating
the package. Prepare does not fetch current appearance settings or color tokens.
All bundled styles and themes come from the frozen input and resource manifest.

V3 requires a frozen `homeSeed`. V4 replaces `surfaces`, `homeSeed`, and
`printerCatalog` with exactly two ordered `offlineDatasets` entries,
`platform.app-shell` (128 KiB) and `device.printer-catalog` (4 MiB).
Runall validates the Dalim input schema and checks each envelope against the
frozen tenant, app, environment and full Runtime URI. It hashes the exact UTF-8
payload, verifies the scope-bound revision and validates the decoded dataset.
The assembler receives the original spec bytes, including opaque catalog values.

The v4 input schema, Runtime payload definitions and `build-v4.json` golden
spec come from Cosmos `c830284e30746eca898fae162ed5d97a0108fd82`
(`fornax/dalim/schemas/native/native-contracts.schema.json`,
`solar/mercury/openapi-baseline/runtime.json`, and the Dalim `build-v4` vector).

| Script | Role |
|--------|------|
| `scripts/exchange-build-credential` | GitHub OIDC → Cosmos bearer token |
| `scripts/load-build-spec` | Fetch or load local frozen spec + validation |
| `scripts/checkout-source` | Prepare-only clone of a direct Orion repo or a Cosmos checkout with its Orion submodule. Token is a per-command header, never a remote URL |
| `scripts/ensure-flutter` | Install the Flutter SDK pinned by `buildInput.source.flutterVersion` and `.fvmrc` |
| `scripts/build-android` | Unsigned Flutter APK/AAB from the frozen Orion app assembler and packaging overlay |
| `scripts/sign-android` | Sign APK, verify package, version, and cert fingerprint |
| `scripts/sign-aab` | Sign AAB with jarsigner, verify version and cert fingerprint |
| `scripts/build-ios` | Unsigned iOS Runner.app from frozen Orion app assembler output, packed as a tar so symlinks survive upload |
| `scripts/sign-ios` | Sign Runner.app, package IPA, record the sign result |
| `scripts/upload-artifacts` | Authorize with `byteSize`, PUT only to the granted https URL, then call artifact complete |
| `scripts/report-result` | Attempt progress / terminal status callback |

Frozen packaging bytes are never fetched from arbitrary `ref` URLs. For `app-studio/*` refs, prepare calls `GET ${COSMOS_BUILD_SPEC_URL%/}/${build_run_id}/packaging-resources` with its stage credential, accepts only refs frozen in `buildInput.resources`, and recomputes the lowercase SHA-256 digest. Non-studio refs require an authorized local index. Compile receives only the verified resource artifact and rechecks every digest before running Orion's native app assembler. It has no OIDC, platform credential, or signing key.

App Studio language resources are frozen `application/zip` objects containing all
selected languages, labels and locale defaults. Prepare treats them as bounded,
digest-verified bytes; Orion validates the archive before generating bundled assets.
Raw FTL packaging responses are rejected.

Frozen `feature_asset` resources retain registry logical keys and exact content
references. Prepare supports PNG/SVG/WebP bytes as well as language ZIPs, accepts
at most 512 resource objects and 36 MiB total, and rejects missing, extra, repeated
or digest-mismatched refs. Orion validates selected presentation requirements and
generates the bundled registry index; development assets cannot fill missing
product requirements.

Local contract tests (no network):

```bash
./scripts/tests/run-contract-tests.sh
```

With the pinned Orion and Cosmos checkouts available, the cross-repo check also runs the real generator and compares the Mercury upload schema:

```bash
ORION_ROOT=/path/to/orion COSMOS_ROOT=/path/to/cosmos ./scripts/tests/cross-repo-contract.sh
```

## Repository secrets (runner configuration)

Never pass these as workflow dispatch inputs:

- `COSMOS_BUILD_AUTH_EXCHANGE_URL` — `POST /internal/build-auth/exchange`
- `COSMOS_BUILD_SPEC_URL` — immutable spec documents per run
- `COSMOS_BUILD_CALLBACK_URL` — attempt event callback base
- `COSMOS_BUILD_ARTIFACT_UPLOAD_URL` — finalize upload API base
- `COSMOS_BUILD_SIGN_MATERIAL_URL` — attempt-scoped Android signing API base
- `COSMOS_BUILD_REPOSITORY_TOKEN` — optional private clone token

Legacy `COSMOS_SERVICE_TOKEN` / `build_spec_id` dispatch is replaced by `build_run_id`
and OIDC; keep old secrets only until Mercury cutover completes.

## Phase A scope (COSMOS-62)

This repository change delivers executor scripts, split Android workflow jobs, contract
tests, and documentation. Cosmos Mercury dispatcher, OIDC API, and Release UI integration
are implemented in phase B after COSMOS-59 handoff.

## Dart executor tools

All former embedded build-tool code now runs from the independent locked
`tools/cosmos_executor` Dart package. The existing native signing commands and
canonical Node digest implementation remain unchanged. There is no Python
entrypoint or fallback. Each workflow installs the pinned standalone Dart SDK and
resolves the committed tool lock before running a stage. Compile additionally
resolves Orion's independent `tools/rigel_build` lock and invokes its Dart assembler
from the exact frozen source commit. Older source commits lacking that entrypoint
are explicitly rejected; historical artifacts and receipts are not rewritten.

Validate locally with `dart pub get --enforce-lockfile --directory tools/cosmos_executor`,
then `./scripts/tests/run-contract-tests.sh`, `node scripts/tests/artifact-upload.test.cjs`,
and `(cd tools/cosmos_executor && dart test)`. Set `COSMOS_ROOT` and `ORION_ROOT` to the
corresponding migrated checkouts for `./scripts/tests/cross-repo-contract.sh`.
The latter verifies platform canonical vectors, Mercury theme output, frozen
resource bytes and Android/iOS/multi-style assembly. Real Apple signing remains a
separate macOS/material validation requirement, not a Linux test claim.

The caller pins each privileged reusable workflow to an immutable commit. The
reusable jobs check out the active caller revision for executor scripts. If a
reusable workflow YAML file changes, publish the new revision with the caller
pins still on the old revision. Deploy both exact workflow path/SHA pairs in
Mercury's stage allowlist, including any GitOps overrides, before repinning the
caller. Retire the old pairs after in-flight jobs and the rollback window drain.

Finalize uploads one stored ZIP per signed package (`{appCode}-{version}.apk.zip`,
`{appCode}-{version}.aab.zip` or `{appCode}-{version}.ipa.zip`, falling back to
legacy names such as `app-release.apk.zip`, `app-release.aab.zip`, or
`Runner.ipa.zip` only when `appCode` or `versionName` is unavailable). Signing
posts the raw package facts and saves them with the run ID and timestamp in
`<package>.sign.json` alongside the package in the signed Actions artifact.
Finalize checks the receipt against the package and run before creating a root
`manifest.yml` (schema version 1, JSON-compatible YAML) referencing the inner
package filename (`{appCode}-{version}.{ext}`). The receipt is not uploaded to
object storage. Stable ZIP metadata keeps retries for the same receipt identical.
Pass `--raw` to `scripts/upload-artifacts` to upload the unwrapped package
instead, including older packages without receipts. Missing or inconsistent
receipts never silently switch the default to raw. ZIP creation requires `zip`.

Finalize uses single PUT below 32 MiB and uploads larger artifacts as 16 MiB
parts with up to six concurrent transfers. Authorization and completion describe
the uploaded object. If Mercury explicitly rejects those metadata fields as
unknown on multipart completion, Runall retries with just the authorized
session ID and part list. It renews part URLs on retry and
aborts a failed session before reporting the result. Each finalize command can
exchange fresh GitHub OIDC on a 401 and replay that request once. Deploy and
verify Mercury's multipart endpoints and OSS operations in every serving region
before dispatching a Runall revision that opts into multipart.

Mercury groups at most 10 Apps (up to 20 Android/iOS run IDs) per dispatch.
`build_run_ids` is optional; omitting it retains single-run behavior. The primary
ID names the Actions run for reconciliation. Prepare authenticates each run
independently and archives each resolved Orion commit once. Android matrices
allow four concurrent Apps and iOS matrices allow two; sibling failures do not
skip valid signed artifacts. Flutter, pub and Gradle caches contain toolchains
and dependencies only, never build credentials or signing material.
