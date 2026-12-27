# BridgeWatcher Formal TLA+ Specifications

This directory holds the version-controlled TLA+ specifications, TLC configurations,
`/pstack:statechart` view modules, and conformance/replay/drift verification runner for
BridgeWatcher's highest-risk concurrency, state-machine, fail-stop, and container-boundary
subsystems.

## Specifications

- **`BridgeStatusLifecycle.tla`**: Scheduled closure lifecycle, OCR retry/fallback hash dedup,
  `MinimumTo` guard, stray-image gating, and consecutive open confirmation
  (`NoPrematureOpen`, `FailedOcrLeavesHashRetryable`, `OpenStateIsClean`, `NoStuckClosed`).
- **`TwoBridgeCheckpointJournal.tla`**: Two-bridge per-bridge checkpointing, durable
  `.pending.json` journal, separated `(SnapshotPath, PendingCheckpointDirectory)` cache isolation,
  and 16-entry cache bound (`NoDuplicateBridgeAlert`, `PendingCacheBounded`,
  `NoCrossDirCachePoisoning`, `PrimaryNeverExceedsDelivered`, `EventuallyConverges`).
- **`PushoverAndOcrFailStop.tla`**: Outbound HTTPS origin/credential isolation,
  `MaximumRedirection = 0`, and separated `(HttpStatus, PayloadStatus / BodyLength / VisionError)`
  fail-stop boundaries (`NoCredentialsOnUntrustedUrl`, `NoSilentPushoverDrop`,
  `NoZeroByteImageHashPoisoning`, `NoSwallowedVisionError`, `FatalNeverRetries`,
  `RequestEventuallyTerminates`).
- **`CrossProcessLockingAndLogs.tla`**: Cross-process `Wait-BridgePathLock`, parent vs. temp lock
  domain separation, atomic snapshot backup/restore rollback, and daily log BOM/retention safety
  (`MutualExclusion`, `NoSplitBrainLockDomain`, `SnapshotNeverLost`, `SingleBomOnDailyLog`,
  `ActiveLockNeverPruned`, `SystemLockProgress`, `HolderAlwaysReleases`), plus
  `CrossProcessLockingFairness.cfg` proving `NoWorkerStarvation` under `SF_vars` jitter fairness.
- **`DaemonAndConfigSafety.tla`**: `Get-BridgeStatusMonitor` outage tolerance / fast-fail on
  `ParameterBindingException`, strict `ConfigurationPath` top-level JSON schema, and Filebeat
  HTTPS endpoint guard (`NoSilentUnknownConfigKey`, `NoPlaintextConfigStart`,
  `ParamBindHaltsImmediately`, `ThresholdTriggersCrashAlert`, `NoPlaintextElasticsearchStart`,
  `SidecarAlwaysDecides`).

## Running Verification

All checks use pinned `tla2tools.jar v1.7.4`
(SHA-256 `936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88`)
with `-workers 1 -fp 0 -lncheck final -coverage 1` (enforcing zero dead actions):

```bash
node spec/verify.mjs --tlc
node spec/verify.mjs --verify-code
node spec/verify.mjs --replay-bug
node spec/verify.mjs --drift
node spec/verify.mjs --write-manifest
node spec/verify.mjs --all
```

Drift verification uses content-addressed SHA-256 digests in `spec/SYNC_MANIFEST.json` across 28 covered production
paths so checks stay reliable across squash merges, rebases, branch deletion, and shallow checkouts.
