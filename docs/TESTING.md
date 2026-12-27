# Testing & CI Verification Guide

This guide covers BridgeWatcher's test architecture, local verification, CI timing reports, and test review policy.

## Verification Entry Points

### Full Local Pre-Commit Gate

Run the standard gate before every commit:

```powershell
pwsh -NoProfile -File ./gate.ps1
```

Confirm both exit code `0` and `GATE PASSED`.

`gate.ps1` runs AST parse and manifest validation, `PSScriptAnalyzer`, the `0/0` code comment ratchet
(`scripts/Test-NoCodeComments.ps1`), optional external linters (`shellcheck`, `hadolint`, `ruff`,
`markdownlint-cli2`), and two-phase Pester execution: Coverage unit tests with 100% command coverage
enforcement followed by Static and Review tests with coverage disabled.

The gate writes JUnit test results only when you ask for them. Pass `-ExportTestResults` to write `testResults.xml`:

```powershell
pwsh -NoProfile -File ./gate.ps1 -ExportTestResults
```

### Fast Local Affected-Test Selection

For quick pre-push feedback while iterating locally, `scripts/Select-AffectedTests.ps1` maps changed files
through an AST reverse-dependency graph and falls back to the full suite whenever shared helpers, workflows,
or test infrastructure change:

```powershell
pwsh -NoProfile -File ./scripts/Select-AffectedTests.ps1 -BaseRef origin/main
```

This selector is strictly for local early feedback and never narrows CI or merge-queue verification.

### Explicit Integration Verification

The default `Tests/PesterConfiguration.psd1` excludes `Integration`-tagged tests (`Tests/Integration.Tests.ps1`).
Run the full suite including integration tests with:

```powershell
pwsh -NoProfile -File ./scripts/Invoke-TestSuite.ps1 -IntegrationOnly -SkipCoverage
```

Or run both unit and integration tests together:

```powershell
pwsh -NoProfile -File ./scripts/Invoke-TestSuite.ps1 -IncludeIntegration -ShardCount 2 -RunAllShardsInParallel
```

### Process-Isolated Sharding & Randomized Order

BridgeWatcher tests mutate process-wide environment variables (`$env:IsLegacyPowerShell`, `$env:API_KEY`,
`$env:POAPI_KEY`, `$env:POUSER_KEY`, `$env:BRIDGEWATCHER_OUT`) and global helpers. For parallel execution,
`scripts/Invoke-TestSuite.ps1` uses **process-isolated shards** matched to physical CPU cores:

```powershell
pwsh -NoProfile -File ./scripts/Invoke-TestSuite.ps1 -ShardCount 2 -RunAllShardsInParallel -Shuffle
```

Every CI run prints its deterministic shuffle seed and exact reproduction command:

```powershell
pwsh -NoProfile -File ./scripts/Invoke-TestSuite.ps1 -ShardCount 2 -RunAllShardsInParallel -Shuffle -Seed <seed>
```

Each shard runs in an isolated child `pwsh` process with dedicated `TMPDIR`/`TEMP`/`TMP` directories.
In CI (`.github/workflows/ci.yml`), the unit suite is partitioned via `-TestPartition` into 7 parallel
shards: 4 `Coverage` shards (measuring coverage across `BridgeWatcher/Public/*.ps1` and
`BridgeWatcher/Private/*.ps1`) and 3 `Static` shards (`-SkipCoverage` for linter, AST review, and
workflow checks), alongside a dedicated `Integration` job. The aggregator verifies that every Coverage
shard reports the same command denominator, merges all 7 shards, and enforces 100% command coverage.

### Historical Per-File Timings

`Tests/test-timings.seed.json` stores per-file CI durations so `scripts/Invoke-TestSuite.ps1` balances
shards using longest-processing-time-first (LPT) scheduling, and CI records fresh `test-timings.json`
artifacts on each run. Unmeasured and new test files use a default weight (`0.5s`). The shard inventory
check ensures no tracked test is omitted or duplicated.

### Hermetic Docker E2E Verification

Container changes are verified end-to-end by `Tests/E2E/run-image-e2e.sh` against the built image on an
`--internal` Docker network using an ephemeral ECDSA CA and local HTTPS fixture server across three modes:
`happy` (full poll, OCR, Pushover, and snapshot write), `pushover-reject` (negative control confirming the
snapshot stays unchanged on notification failure), and `readonly-locks` (concurrent `Wait-BridgePathLock`
serialization under `--read-only`).

### Formal TLA+ Verification & Real-Container Contract Parity

Critical concurrency, checkpointing, fail-stop HTTP/OCR/Pushover, locking, and sidecar boundaries are formally
modeled under `spec/` (`tla2tools.jar v1.7.4`, `-workers 1 -fp 0 -lncheck final`) and verified against live code
by `spec/verify.mjs`:

```bash
node spec/verify.mjs --all
IMAGE_TAG=mrjcap/bridgewatcher:local-e2e bash Tests/E2E/run-contract-parity.sh all
```

`.github/workflows/formal-verification.yml` gates TLC model checking, real-code conformance guards (`--verify-code`),
deterministic counterexample replays (`--replay-bug`), and content-addressed `SYNC_MANIFEST.json` SHA-256 drift
detection (`--drift`, refreshed via `--write-manifest`) across 28 covered production paths on every push
and pull request, and runs real-container contract parity against `docker.elastic.co/beats/filebeat:9.6.0` and the
hardened BridgeWatcher image on schedule, `workflow_dispatch`, pushes to `main`, and PRs labeled `contract-parity`.

## CI Timing Reports

CI reports setup and execution times without failing jobs for exceeding a time budget. Tests, coverage, lint,
security scans, and Docker build and test checks still gate CI. For local runs, `scripts/Invoke-TestSuite.ps1`
accepts an optional `-MaxDurationSeconds` limit.

## Two-Week Test Value Observation Policy

Before proposing deletion or consolidation of a test, classify every test failure fixed over a
**two-week observation window** into one of three categories:

1. **Behavioral regression caught**: The failure prevented a real user-facing or contract defect from reaching `main`.
2. **Implementation-detail change detector**: The test failed after internal refactoring, but the behavior
   was unchanged and still verified elsewhere.
3. **Test, environment, or infrastructure defect**: The failure came from test isolation, an external service
   or network, or runner and tooling infrastructure.

### Deletion & Replacement Rules

- Never delete a test solely because it is slow or inconvenient.
- Never delete authorization, privacy, security, migration, or concurrency tests.
- Propose removal or replacement only after the two-week evidence log shows that the same behavior remains covered.
  Submit the proposed deletion for explicit maintainer review and approval.
- Record failure classifications during the observation period in PR descriptions or an issue tracker table with
  columns `Date | PR/Commit | Test File | Classification | Root Cause | Action Taken`.
