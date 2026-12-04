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
| Errors must use structured `ErrorRecord` objects | `New-BridgeResult` pattern with error codes |
| API failures must not expose credentials | URLs in error records contain no API keys |
| Errors must be logged with severity level | `Write-BridgeLog` with Warning/Error levels |

## 3. Credential handling

| Requirement | Implementation |
| --- | --- |
| API keys must not appear in URLs | `X-Goog-Api-Key` HTTP header |
| Credentials from Docker secrets or env vars | `/run/secrets/` mount pattern |
| Credential params have suppression justification | `SuppressMessageAttribute` on all key params |
| Credentials must never be logged | Logging excludes credential values |

## 4. Transport security

| Requirement | Implementation |
| --- | --- |
| External API calls must use HTTPS | Configuration and request validation reject plaintext URLs |
| TLS version must be 1.2 or higher | `[Net.ServicePointManager]::SecurityProtocol` |
| Certificate validation must not be disabled | Default .NET validation preserved |

<!-- coderabbit-ai-generated:v1 -->

<!-- coderabbit-ai-generated-section:v1:b6b82812831fe426172f1560b89bffd1e14785af42ecb7933bdae67c0460d6f7 -->

The HTTPS requirement covers `Source`, `BaseImage`, `OCRApi`, and `PushoverApi`.

- **Status:** Set `Source` to the final HTTPS URL of the status page. Status requests do not follow redirects.
- **Images:** Resolve `ImageSrc` against `BaseImage`. The resulting URL must serve the image directly over HTTPS
  from an allowed origin: the port must match `BaseImage`, and the host must match after ignoring a leading
  `www.` on either host. Image URLs must not contain embedded credentials. Image requests do not follow
  redirects, so a redirect leaves `ImageHash` null when fetching a scheduled closure image.

<!-- /coderabbit-ai-generated:v1 -->

## 5. Data integrity

| Requirement | Implementation |
| --- | --- |
| JSON writes must be atomic | Replace an existing snapshot with a backup; move the temp file for a new snapshot |
| Status files must be validated on read | `Test-Path` and JSON parse validation |
| Previous status must survive process restart | Persisted to JSON snapshot file |

## 6. Container security

| Requirement | Implementation |
| --- | --- |
| Container must run as non-root | `USER appuser` (UID 99) |
| Image must strip setuid/setgid binaries | `chmod a-s` in Dockerfile |
| Unnecessary ports must not be exposed | No EXPOSE directives active |
| Health check must validate output freshness | HEALTHCHECK with 10-minute threshold |

## 7. Data protection at rest

Output JSON encryption at rest:

Accepted risk (not required). Output JSON files contain only public operational status of Corinth Canal
bridges scraped from public resources. They contain no personal data (GDPR), payment data (PCI DSS),
or proprietary secrets. Implementing encryption at rest would add runtime overhead without security benefit
for publicly accessible bridge status data.

---

Last reviewed: 2026-06-26. Review frequency: annually or when architecture changes.
