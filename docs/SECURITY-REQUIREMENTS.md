# Application security requirements

This document defines security requirements for BridgeWatcher, aligned with ISO 27001:2022 Annex A
control A.8.26 (Application Security Requirements).

## 1. Input validation

| Requirement | Implementation | Enforcement |
| --- | --- | --- |
| All function parameters must declare types | `[string]`, `[int]`, `[PSCustomObject]` | PSScriptAnalyzer |
| Mandatory params use `[Parameter(Mandatory)]` | Applied to all required params | Pester tests |
| String params use `[ValidateNotNullOrEmpty()]` | Applied to credential and content params | PSScriptAnalyzer |
| Validate endpoint URLs | `Assert-BridgeConfigurationUrl` rejects malformed URLs and userinfo | Runtime validation |
| File paths must be validated before use | `Test-Path` checks before file operations | Code review |

## 2. Error handling

| Requirement | Implementation |
| --- | --- |
| All API calls must use `try/catch` blocks | Implemented in all HTTP-calling functions |
| Errors must use structured `ErrorRecord` objects | `ThrowTerminatingError` with typed error IDs |
| API failures must not expose credentials | Untrusted URLs pass through `Get-BridgeSanitizedDisplayUrl` |
| Errors must be logged with severity level | `Write-BridgeLog` with Warning/Verbose/Debug levels |

## 3. Credential handling

| Requirement | Implementation |
| --- | --- |
| API keys must not appear in URLs | `X-Goog-Api-Key` HTTP header |
| Credentials from Docker secrets or env vars | `/run/secrets/` mount pattern in `run.ps1` |
| Credential params have suppression justification | `SuppressMessageAttribute` on all key params |
| Credentials and userinfo must never be logged | `Get-BridgeSanitizedDisplayUrl` enforced by `UrlRedaction.Tests.ps1` |

## 4. Transport security

| Requirement | Implementation |
| --- | --- |
| External API calls must use HTTPS | Configuration and request validation reject plaintext URLs |
| TLS version must be 1.2 or higher | PowerShell 7 / .NET `SocketsHttpHandler` OS TLS defaults |
| Certificate validation must not be disabled | Default .NET validation preserved |

The HTTPS requirement covers `Source`, `BaseImage`, `OCRApi`, and `PushoverApi`.

- **Status:** Set `Source` to the final HTTPS URL of the status page. Status requests do not follow redirects.
- **Images:** Resolve `ImageSrc` against `BaseImage`. The resulting URL must serve the image directly over HTTPS
  from an allowed origin: the port must match `BaseImage`, and the host must match after ignoring a leading
  `www.` on either host. Image URLs must not contain embedded credentials. Image requests do not follow
  redirects, so a redirect leaves `ImageHash` null when fetching a scheduled closure image.

## 5. Data integrity

| Requirement | Implementation |
| --- | --- |
| JSON writes must be atomic and serialized | `Wait-BridgePathLock`, `Flush($true)`, `File.Move` / `File.Replace` |
| Status files must be validated on read | `Test-Path` and JSON parse validation |
| State must survive restarts and I/O errors | JSON snapshot plus owner-only (`0700`/`0600`) `.pending.json` |
| Pending checkpoints reject tampered paths | `Test-BridgeOwnedPrivatePath` blocks symlinks and foreign owners |

## 6. Container security

| Requirement | Implementation |
| --- | --- |
| Container must run as non-root | `USER appuser` (UID 99) in `Docker/Dockerfile` |
| Runtime must block privilege escalation | `no-new-privileges:true` and `cap_drop: [ALL]` in compose |
| Root filesystem must be immutable | `--read-only` with `--tmpfs /tmp:rw,noexec,nosuid` |
| Private checkpoint directory permissions | `/app/checkpoints` mode `0700`, UID 99 (`BRIDGEWATCHER_PENDING_DIR`) |
| Unnecessary ports must not be exposed | No EXPOSE directives active |
| Health check must validate output freshness | HEALTHCHECK reads `/tmp/.bridgewatcher-health` (>= 10 min threshold) |

`run.ps1` writes `/tmp/.bridgewatcher-health` with a freshness threshold of at least 10 minutes, scaling up when
`IntervalSeconds` is large.

## 7. Data protection at rest

Output JSON encryption at rest:

Accepted risk (not required). Output JSON files contain only public operational status of Corinth Canal
bridges scraped from public resources. They contain no personal data (GDPR), payment data (PCI DSS),
or proprietary secrets. Implementing encryption at rest would add runtime overhead without security benefit
for publicly accessible bridge status data.

---

Last reviewed: 2026-12-25. Review frequency: annually or when architecture changes.
