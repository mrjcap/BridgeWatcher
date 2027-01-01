# Product, design, and security principles

This document defines the product mission, non-negotiable behavioral invariants, architectural guardrails,
and security principles for BridgeWatcher. Contributors and automation should treat these rules as the
authoritative guide when making design trade-offs.

## 1. Product mission and users

BridgeWatcher monitors the two submersible road bridges across the Corinth Canal — **Ποσειδωνία**
(Poseidonia) and **Ισθμία** (Isthmia) — by polling the upstream canal status page, extracting scheduled
closure windows from Greek notice images via Google Cloud Vision OCR, delivering actionable Greek push
notifications through Pushover, and persisting JSON state snapshots.

- **Primary users:** Commuters, drivers, and local operators who need timely, trustworthy closure and
  reopening notifications without polling the website manually.
- **User-facing language:** Greek (`el-GR`) for bridge statuses, Pushover notifications, crossing advice
  (`Είναι προτιμότερο να περιμένεις` when remaining closure time is at or below `MaxWaitTimeMinutes = 12`,
  otherwise `Είναι προτιμότερο να μην περιμένεις`), and `CHANGELOG.md` release notes.
- **Operational footprint:** Lightweight, self-hosted container or standalone PowerShell 7+ module with
  zero database and zero runtime third-party module dependencies.

## 2. Non-negotiable product invariants

Every change to polling, comparison, OCR, notifications, or persistence must preserve five core invariants
(verified by Pester unit/replay suites, hermetic Docker E2E tests, and formal state-machine checks):

1. **No duplicate alerts:** A bridge closure, maintenance notice, or exact-hash OCR fallback alert must
   not re-fire across polls once delivered. Successful delivery is checkpointed per bridge to the JSON
   snapshot, with a durable `.pending.json` checkpoint journal fallback if snapshot I/O fails.
2. **No premature reopening against saved or actual end time:** When a bridge is in `Κλειστή με πρόγραμμα`,
   an upstream `Ανοιχτή` observation is deferred until the known end time (`To`) and any carried lower bound
   (`MinimumTo`) have passed, and must be confirmed across consecutive polls (`ScheduledReopenConfirmPolls = 2`,
   or `UnreadableScheduleReopenPolls = 3` after an unreadable schedule update).
3. **No stuck-closed bridge after reopening:** Once the known end time has passed and consecutive polls
   confirm `Ανοιχτή`, BridgeWatcher must emit the reopening alert and clear obsolete schedule fields.
4. **Fail-safe OCR fallback with lower-bound carry-forward:** If Google Cloud Vision OCR fails or cannot
   parse an updated schedule image (new `ImageHash`), BridgeWatcher sends a deduplicated Greek fallback alert
   keyed by exact image hash and preserves the prior schedule's end time as `MinimumTo` so reopening is never
   announced before the previously published window ends.
5. **Zero silent state loss:** Snapshot writes use atomic temp-file creation, `FileStream.Flush($true)`, and
   `File.Move(..., overwrite: $true)` on PowerShell 7+ (`File.Replace` on legacy PowerShell `< 7`), serialized
   behind OS path locks (`Wait-BridgePathLock`). If the primary snapshot write fails after an alert is sent, state
   is persisted to the private `.pending.json` checkpoint journal (`BRIDGEWATCHER_PENDING_DIR`) and automatically
   recovered on the next poll or container restart.

## 3. Architecture and engineering principles

- **Functional PowerShell 7+ only:** `BridgeWatcher/` targets PowerShell Core 7.0+ with zero external
  runtime modules (`RequiredModules = @()`). OOP declarations (`class`, `enum`, `interface`) are forbidden
  under `BridgeWatcher/` (`Tests/ArchitectureConstraints.Tests.ps1`, `Tests/Review/OOPProhibition.Tests.ps1`).
- **Explicit configuration injection:** All endpoints, timeouts, thresholds, and directories flow through
  `New-BridgeConfiguration` (with optional JSON overrides via `-ConfigurationPath` / `BRIDGEWATCHER_CONFIG_PATH`).
  Hardcoded upstream URLs in module logic and hot-path `New-BridgeConfiguration` calls are prohibited.
- **Frozen public API contract:** The 7 exported functions (`Get-BridgeStatus`, `Get-BridgePreviousStatus`,
  `Update-BridgeStatus`, `Invoke-BridgeStatusComparison`, `Send-BridgePushover`, `Get-BridgeStatusMonitor`,
  `New-BridgeConfiguration`) are locked against breaking parameter or output-type changes by
  `Tests/Review/api-contract.json`.
- **Additive-only module function names:** Committed function names under `BridgeWatcher/` are never
  deleted or renamed (`scripts/Test-ModuleFunctionName.ps1`, `scripts/check-module-function-history.sh`).
- **Bounded complexity and strict hygiene:**
  - Sonar Cognitive Complexity must stay `<= 15` per function (`Tests/Review/CognitiveComplexity.Tests.ps1`).
  - Use `-LiteralPath` for filesystem cmdlets and named arguments or splats for PowerShell calls.
  - Adjacent comment-based help (`.SYNOPSIS`, `.DESCRIPTION`, `.PARAMETER`) is the single source of truth;
    ordinary inline code comments are banned (`0/0` ratchet via `scripts/Test-NoCodeComments.ps1`).
  - Preserve UTF-8 BOM (`0xEF 0xBB 0xBF`) on PowerShell files containing non-ASCII Greek text.
- **Explicit failure semantics:** Transient HTTP failures use bounded retries with jitter; persistent
  monitor failures trip `MaxConsecutiveFailures` (default `60`), and `run.ps1` attempts a Priority 1
  Pushover alert before exiting non-zero.

## 4. Security and trust-boundary principles

Detailed controls live in [SECURITY-REQUIREMENTS.md](SECURITY-REQUIREMENTS.md),
[SUPPLY-CHAIN.md](SUPPLY-CHAIN.md), and [RISK-ASSESSMENT.md](RISK-ASSESSMENT.md). Core principles:

- **HTTPS-only, zero redirects, origin-locked images:** `Assert-BridgeConfigurationUrl` enforces absolute
  `https://` URLs without embedded credentials for `Source`, `BaseImage`, `OCRApi`, and `PushoverApi` over
  TLS 1.2+. Status and image fetches disable HTTP redirects; image fetches must stay on the `BaseImage`
  origin (matching port and host after ignoring a leading `www.`).
- **Credential isolation and single redaction choke point:** Vision API keys travel strictly in the
  `X-Goog-Api-Key` header (never query parameters). Containers prefer read-only Docker secrets under
  `/run/secrets/`. Every diagnostic sink (log, warning, error, exception) must route untrusted URLs through
  `Get-BridgeSanitizedDisplayUrl` (`Tests/Review/UrlRedaction.Tests.ps1`).
- **Least-privilege container and checkpoint ownership:** Production runs as non-root `appuser` (UID 99)
  with `--read-only`, `--cap-drop=ALL`, `--security-opt no-new-privileges:true`, and `noexec,nosuid` `/tmp`.
  Pending checkpoint storage (`/app/checkpoints`) enforces private owner-only permissions (`0700`/`0600`)
  and rejects symlinks or foreign-owned paths (`Test-BridgeOwnedPrivatePath`).
- **Immutable supply chain:** Base images use SHA256 digests; GitHub Actions use 40-character commit SHAs;
  PowerShell, Pester, PSScriptAnalyzer, platyPS, markdownlint-cli2, and Trivy versions are pinned; Trivy
  blocks on HIGH/CRITICAL findings and emits SARIF + CycloneDX SBOM.

## 5. Verification and release discipline

- **100% command coverage:** `BridgeWatcher/Public/*.ps1` and `BridgeWatcher/Private/*.ps1` must maintain
  100.00% command coverage across local `gate.ps1` and CI's 7-shard (`4` Coverage + `3` Static) pipeline.
- **Hermetic Docker E2E:** Every image build runs `Tests/E2E/run-image-e2e.sh` (`happy`, `pushover-reject`,
  `readonly-locks`) on an `--internal` Docker network with an ephemeral ECDSA CA and zero internet access.
- **Two-stage Greek releases:** Releases flow through `Prepare Release PR` (promoting Greek `CHANGELOG.md`
  entries, bumping `BridgeWatcher.psd1`, regenerating `docs/cmdlets/*.md`) followed by `Release Orchestrator`
  (gating on CI, security analysis, and formal verification before tagging, GitHub Release, PowerShell
  Gallery, and Docker Hub).

## 6. Explicit non-goals and trade-offs

To prevent unnecessary complexity or overly cautious changes, these choices are deliberate:

- **No database or HTTP server:** File-backed atomic JSON snapshots plus the `.pending.json` journal are
  sufficient for two bridges polled every 5 minutes; do not introduce a database or embedded web server.
- **No encryption at rest for snapshots:** Bridge status JSON contains only public Corinth Canal status
  and zero PII or credentials (accepted risk in [RISK-ASSESSMENT.md](RISK-ASSESSMENT.md)).
- **Keep `curl` in `Docker/Dockerfile`:** Although runtime polling uses .NET/PowerShell HTTP APIs, the
  hermetic E2E harness (`Tests/E2E/run-image-e2e.sh`) invokes `--entrypoint curl` for in-network TLS probes.
- **Greek copy is a product requirement:** Do not replace Greek user-facing alert strings or Greek
  `CHANGELOG.md` headings with English.
- **No opportunistic test deletion:** Never delete tests solely to save CI seconds; follow the two-week
  test value observation policy in [TESTING.md](TESTING.md).
