# BridgeWatcher Formal TLA+ Specifications

This directory holds the version-controlled TLA+ specifications, TLC configurations,
`/pstack:statechart` view modules, and conformance/mutant/replay/drift verification runner for
BridgeWatcher's highest-risk concurrency, state-machine, fail-stop, and container-boundary
subsystems.

Every `.tla` module uses a single unified transition system parameterized by boolean `Guard*` / `Edge*`
constants (`TRUE` in safe `.cfg` files, flipped to `FALSE` by `--mutants` to confirm every invariant and
liveness property is non-vacuous and catches the modeled defect). All specs include a `REFINEMENT MAPPING`
header linking variables and actions to source `file:line` and pass `lint_tla_spec.py` with zero errors
and zero warnings.

## Specifications

- **`BridgeStatusLifecycle.tla`**: Scheduled closure lifecycle, permanent-closure icon priority,
  OCR retry vs. permanent failure hash tracking, spring-forward DST normalization, `:ss` timestamp
  bound evaluation, transient `Unknown` overwrite protection, stray-image gating, and exact
  `openConfirmCount + 1 = MaxConfirmPolls` reopening confirmation
  (`OpenStateIsClean`, `NoPrematureOpen`, `NoUnknownStateOverwrite`, `PermanentClosureNeverDowngraded`,
  `NoUnboundedPermanentOcrRetry`, `NoStuckClosed`).
- **`TwoBridgeCheckpointJournal.tla`**: Two-bridge per-bridge checkpointing, durable
  `.pending.json` journal, separated `(SnapshotPath, PendingCheckpointDirectory)` cache isolation,
  locked-snapshot stamp fallback, strict scalar stamp validation, atomic journal replacement,
  quiet-poll missing-bridge preservation, and read-I/O journal preservation
  (`NoDuplicateBridgeAlert`, `PendingCacheBounded`, `NoCrossDirCachePoisoning`,
  `PrimaryNeverExceedsDelivered`, `EventuallyConverges`).
- **`PushoverAndOcrFailStop.tla`**: Outbound HTTPS origin/credential isolation across all 4 HTTP
  clients (`StatusHtml`, `Pushover`, `Image`, `Vision`), `MaximumRedirection = 0` 3xx fail-stop,
  Debug-stream credential redaction, MIME/magic-byte validation, Vision HTTP 200 transient gRPC
  retries, total response-body timeout, and Pushover fallback URL sanitization
  (`NoCredentialsOnUntrustedUrl`, `NoCredentialsInDebugStream`, `NoRawCredUrlInFallbackPush`,
  `NoSilentPushoverDrop`, `NoInvalidImageHashPoisoning`, `NoSwallowedVisionError`,
  `VisionTransientRetriesBeforeFail`, `FatalNeverRetries`, `RequestEventuallyTerminates`).
- **`CrossProcessLockingAndLogs.tla`**: Separate parent-dir vs. temp-dir lock holders,
  unlocked post-release log retention pruning, cold-start atomic snapshot replacement, post-commit
  backup deletion handling, daily log BOM emission, and log-batch `Exit` hygiene
  (`MutualExclusion`, `NoSplitBrainLockDomain`, `SnapshotNeverLost`,
  `CommittedSnapshotNeverReportsFailure`, `SingleBomOnDailyLog`, `ActiveLockNeverPruned`,
  `BatchDepthCleanWhenIdle`, `SystemLockProgress`, `HolderAlwaysReleases`), plus
  `CrossProcessLockingFairness.cfg` proving `NoWorkerStarvation` under `SF_vars` jitter fairness.
- **`DaemonAndConfigSafety.tla`**: `Get-BridgeStatusMonitor` fatal-auth fast-fail and
  `SilentlyContinue` non-terminating error capture, caller `-WhatIf` preference isolation, strict
  `ConfigurationPath` top-level/nested/SSRF/CLI-precedence validation, and Filebeat HTTPS endpoint
  guard across 4-space list, 6-space list, and scalar YAML hosts
  (`NoSilentUnknownConfigKey`, `NoUnknownOrSsrfConfigStart`, `NoPlaintextConfigStart`,
  `CliOverridesPreserved`, `ParamBindHaltsImmediately`, `FatalErrorHaltsImmediately`,
  `ErrorNeverResetsFailureCount`, `WhatIfNeverMutates`, `ThresholdTriggersCrashAlert`,
  `NoPlaintextElasticsearchStart`, `SidecarAlwaysDecides`).
- **`CrossModuleComposition.tla`**: Cross-boundary composition instantiating
  `BridgeStatusLifecycle` and `TwoBridgeCheckpointJournal` across three coupled edges:
  (1) Pushover delivery -> locked primary snapshot -> pending journal stamping,
  (2) permanent OCR failure -> cleared `ImageHash` -> monitor circuit breaker reset, and
  (3) snapshot lock `Dispose()` failure in `finally` -> leaked log-batch depth
  (`NoDuplicateAlertAcrossLockFault`, `NoPermanentOcrQuotaLoop`, `PermanentOcrHaltsMonitor`,
  `NoLeakedLogBatchDepth`, `PollEventuallyReturnsIdle`).

## Running Verification

All checks use pinned `tla2tools.jar v1.7.4`
(SHA-256 `936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88`)
with `-workers 1 -fp 0 -lncheck final -coverage 1` (enforcing zero dead actions) and strict
mutant-kill validation (`rc in {12, 13}` and output contains `violated`):

```bash
node spec/verify.mjs --tlc
node spec/verify.mjs --mutants
node spec/verify.mjs --verify-code
node spec/verify.mjs --replay-bug
node spec/verify.mjs --prove-claims
node spec/verify.mjs --drift
node spec/verify.mjs --write-manifest
node spec/verify.mjs --all
```

Unknown CLI flags exit `1`. Drift verification uses LF-normalized, content-addressed SHA-256 digests in
`spec/SYNC_MANIFEST.json` across 28 covered production paths so checks produce identical hashes across
Windows and Linux checkouts.
