# Operations guide: BridgeWatcher

## 1. Recovery and business continuity (F-11)

BridgeWatcher requires no database. Recovery is a fresh container deploy from the published image, preserving
the `/app/logs` volume (latest JSON snapshot and logs) and the `/app/checkpoints` volume
(`BRIDGEWATCHER_PENDING_DIR=/app/checkpoints`, durable `.pending.json` fallback checkpoints that prevent
duplicate alerts if a snapshot write fails before a restart).

### Recovery procedure

```bash
# 1. Pull the latest image
docker pull mrjcap/bridgewatcher:latest

# 2. Create secrets directory
mkdir -p /opt/bridgewatcher/secrets
echo "YOUR_API_KEY" > /opt/bridgewatcher/secrets/api_key
echo "YOUR_PUSHOVER_TOKEN" > /opt/bridgewatcher/secrets/pushover_token
echo "YOUR_PUSHOVER_USER" > /opt/bridgewatcher/secrets/pushover_user
chmod 600 /opt/bridgewatcher/secrets/api_key \
  /opt/bridgewatcher/secrets/pushover_token \
  /opt/bridgewatcher/secrets/pushover_user

# 3. Deploy
docker run -d \
  --name bridgewatcher \
  --security-opt=no-new-privileges:true \
  --cap-drop=ALL \
  --read-only \
  --tmpfs /tmp:rw,noexec,nosuid \
  --memory=256m \
  --cpus=0.5 \
  --restart=unless-stopped \
  -e BRIDGEWATCHER_PENDING_DIR=/app/checkpoints \
  -v /opt/bridgewatcher/secrets:/run/secrets:ro \
  -v log-data:/app/logs \
  -v checkpoint-data:/app/checkpoints \
  mrjcap/bridgewatcher:latest
```

### Recovery objectives

| Metric | Target | Notes |
| --- | --- | --- |
| RPO | Last JSON snapshot or pending checkpoint | Live status is re-fetched on restart |
| RTO | ~5 minutes | Pull image and start container |

No database restore or schema migration is required.

---

## 2. Recommended Docker runtime flags (F-12)

```bash
docker run \
  --security-opt=no-new-privileges:true \
  --cap-drop=ALL \
  --read-only \
  --tmpfs /tmp:rw,noexec,nosuid \
  --memory=256m \
  --cpus=0.5 \
  --restart=unless-stopped \
  -e BRIDGEWATCHER_PENDING_DIR=/app/checkpoints \
  -v /path/to/secrets:/run/secrets:ro \
  -v log-data:/app/logs \
  -v checkpoint-data:/app/checkpoints \
  mrjcap/bridgewatcher:latest
```

### Flag explanations

| Flag | Purpose |
| --- | --- |
| `--security-opt=no-new-privileges:true` | Blocks privilege escalation via `setuid`/`setgid` or file capabilities |
| `--cap-drop=ALL` | Drops all Linux kernel capabilities |
| `--read-only` | Makes root filesystem immutable |
| `--tmpfs /tmp:rw,noexec,nosuid` | Writable `/tmp` without exec or setuid |
| `--memory=256m` | Caps memory to prevent DoS |
| `--cpus=0.5` | Limits CPU to half a core |
| `--restart=unless-stopped` | Auto-restart on crash |
| `-e BRIDGEWATCHER_PENDING_DIR=/app/checkpoints` | Directs durable fallback checkpoints to the mounted private volume |
| `-v ...:/run/secrets:ro` | Mount secrets read-only |
| `-v log-data:/app/logs` | Writable volume for logs and state snapshots |
| `-v checkpoint-data:/app/checkpoints` | Owner-only (`0700`) volume for durable `.pending.json` fallback checkpoints |

### Additional hardening (optional)

```bash
--pids-limit=64
```

---

## 3. Log management (F-13)

### Current behavior

BridgeWatcher writes daily rotating `.log` files to `/app/logs` (or `$BRIDGEWATCHER_OUT`) on the mounted
log volume while keeping the container root filesystem read-only.

### Recommended: syslog forwarding

Layer the syslog override file on top of the base compose file. No tracked file needs editing:

```bash
SYSLOG_ADDRESS=tcp://loghost:514 \
  docker compose -f docker-compose.yml -f docker-compose.syslog.yml up -d
```

Compose refuses to start the override without `SYSLOG_ADDRESS`.

### Alternative: Filebeat sidecar

The `siem` profile runs Filebeat against the shared log volume. Settings come from environment variables
(or an `.env` file), not from edits to the repository.

Logstash output (default `Docker/filebeat.yml`):

```bash
LOGSTASH_HOST=siem.example.com LOGSTASH_PORT=5044 \
  docker compose --profile siem up -d
```

Elasticsearch output, authenticated with an Elasticsearch API key (select `Docker/filebeat.elasticsearch.yml`):

```bash
FILEBEAT_CONFIG=./Docker/filebeat.elasticsearch.yml \
ELASTICSEARCH_HOST=es.example.com ELASTICSEARCH_API_KEY=<id>:<api_key> \
  docker compose --profile siem up -d
```

The Elasticsearch output uses HTTPS only. Set `ELASTICSEARCH_HOST` to a bare hostname, IPv4 address, or
bracketed IPv6 address, without a scheme, port, or path. Set the port separately with `ELASTICSEARCH_PORT`
(default: 9200). Remove `ELASTICSEARCH_PROTOCOL` or leave it set to `https`. When using Elasticsearch,
the Compose sidecar refuses other protocol values before starting Filebeat. The Logstash output still defaults
to port 5044.

Without Compose, bind-mount the log directory and point any shipper at it:

```bash
docker run \
  -v /var/log/bridgewatcher:/app/logs \
  mrjcap/bridgewatcher:latest
```

### Retention

- Local: 7 days (default rotation)
- Central: 90 days recommended for audit trail

---

Document history: created 2026-06-26
