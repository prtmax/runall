# Runall

Mercury dispatches `android-build.yml` (staging) or `cosmos-build-prod.yml`
(production) on `main` with `build_run_id` and optional comma-separated
`build_run_ids` (primary first, up to 20 distinct IDs). Both use the same
Python executor and reusable workflows. Configure the matching caller path
and stage ref `refs/heads/main` in Mercury before switching workflows.

Use Python 3.12 or later (3.11 needs the tar extraction security backport):

```console
python3 -m venv .venv
source .venv/bin/activate
python3 -m pip install --require-hashes -r requirements.txt
python3 -m pip install pytest
python3 -m pytest -q
python3 -m runall --help
```

Run each command in its own job. `BUILD_RUN_ID` is required. Only sensitive
jobs receive `id-token: write` and the corresponding Mercury endpoint URLs.
For standard Mercury exchanges ending in `/internal/build-auth/exchange`, all
run requests use the same authenticated server and its sibling `/internal/build-runs`
route. Custom exchange paths use the explicitly configured endpoint URLs.

- `prepare` exchanges GitHub OIDC per run, checks immutable specs and resources,
  and resolves only `prtmax/orion`. `latest` prefers `v<versionName>` then main;
  explicit branches, tags and commit IDs are supported. Only this stage receives
  `COSMOS_BUILD_REPOSITORY_TOKEN`. Source archives are shared by resolved SHA.
- `build` assembles the frozen inputs with Orion and runs Flutter without
  signing keys, repository credentials or OIDC. Android requires JDK 17 and
  the Android SDK; iOS runs on the macOS Xcode runner.
- `sign` checks app identity and certificate, then records each signed package
  with Mercury. Signing material stays in a private temporary directory.
- `finalize` checks each receipt and uploads either a ZIP with `manifest.yml`
  (default `packagingMode: bundle`) or the exact signed bytes (`raw`). Use
  `--packaging-mode raw` or `--packaging-mode bundle` to override locally.
  Files of at least 32 MiB use bounded parallel 16 MiB parts. Completion sends
  only `uploadId` and ordered `parts`. An unsuccessful upload aborts the session.
- `report --phase finalize --status failed --message 'Upload failed'` sends a
  failure event. Workflows also invoke it when an upstream artifact is missing.

`runall/schema` contains the frozen Dalim v4 and Runtime payload schemas. The
golden spec in `tests/build-v4.json` exercises the cross-repository contract.
