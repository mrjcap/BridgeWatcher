# Security policy

## Supported versions

| Version | Supported |
| --- | --- |
| 1.0.x | Supported |
| < 1.0 | Unsupported |

## Reporting a vulnerability

Do not open public issues for security vulnerabilities.

Report vulnerabilities through
[GitHub Security Advisories](../../security/advisories/new) (private).

### What to include

- Description of the vulnerability and its potential impact
- Steps to reproduce or a proof of concept
- Affected versions and components
- Suggested remediation if available

### Response SLA

| Stage | Timeframe |
| --- | --- |
| Acknowledgement | 48 hours |
| Initial assessment | 7 days |
| Fix or advisory | Determined after assessment |

Coordinated disclosure credits reporters unless anonymity is requested.

## Security controls

BridgeWatcher implements the following security controls:

- Container isolation: `bridgewatcher` runs as non-root `appuser` (UID 99) with a read-only root filesystem,
  `cap_drop: [ALL]`, and `no-new-privileges:true`. The optional `siem` profile Filebeat sidecar enforces
  read-only root, `cap_drop: [ALL]`, and `no-new-privileges:true`, running as `user: root` strictly to read
  the `:ro` log volume mount.
- Secrets management: Credentials are injected via Docker secrets, never baked into images.
- Static analysis and secret scanning: Gitleaks, Codacy (`psscriptanalyzer`), and PSScriptAnalyzer run in CI
  on every pull request (`ci.yml` and `codequality.yml`).
- Container scanning: Trivy scans images for known CVEs before deployment.
- Dependency pinning: All dependencies use pinned versions to prevent supply-chain drift.
- Transport encryption: All external communication requires TLS 1.2 or higher.

## Credential handling

Credentials must never be committed to source control or written to application logs.

### Approved methods

| Method | Use case |
| --- | --- |
| Docker secrets | Production containers |
| Environment variables | Local development / CI |
| `SecretManagement` module | PowerShell script contexts |

### Guidelines

- Rotate secrets on a regular schedule and after any suspected compromise.
- Use read-only secret mounts where possible.
- Sanitize or redact credentials before logging any API request or response payloads.

## Cloud services

BridgeWatcher uses the following external cloud services:

| Service | Provider | Data sent | Purpose |
| --- | --- | --- | --- |
| Cloud Vision API | Google Cloud | Bridge status images (public) | OCR text extraction |
| Pushover API | Pushover | Notification text (non-sensitive) | Push notifications |

### Cloud security requirements

- API keys are passed via HTTP headers, never in URL query strings.
- All API communication uses TLS 1.2 or higher.
- API keys must be restricted by IP or referrer in the Google Cloud Console where possible.
- No personal data is transmitted to any cloud service.
- Cloud service credentials are managed per the Credential handling section above.

## Compliance

BridgeWatcher credential and access controls align with NIST SP 800-53 IA-5 (Authenticator Management):

- Protection of authenticators at rest and in transit
- Minimum complexity and rotation requirements
- Restriction of authenticator embedding in code or logs

### Compliance review process

| Activity | Frequency | Method |
| --- | --- | --- |
| Static analysis and container scanning | Every PR | Automated via CI (Gitleaks, Codacy, Trivy) |
| PSScriptAnalyzer security rules | Every PR | Automated via CI |
| Risk assessment review | Annual | Manual review per `docs/RISK-ASSESSMENT.md` |
| Credential rotation audit | Annual | Manual check of API key age and access logs |
| IR runbook review | After each incident or annually | Manual review per `docs/INCIDENT-RESPONSE.md` |
