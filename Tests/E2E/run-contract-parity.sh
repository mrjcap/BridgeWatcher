#!/usr/bin/env bash
set -euo pipefail

ROOT="$(pwd)"
IMAGE_TAG="${IMAGE_TAG:-mrjcap/bridgewatcher:local-e2e}"
E2E_FIXTURE_IMAGE="${E2E_FIXTURE_IMAGE:-ghcr.io/astral-sh/uv:python3.13-alpine@sha256:e7bf1edaf7135c675040863f5c6a42bf7322992c0169623455eef570d6a40a10}"
FILEBEAT_IMAGE="${FILEBEAT_IMAGE:-$(grep -E 'image:\s*docker\.elastic\.co/beats/filebeat:' "$ROOT/docker-compose.yml" | awk '{print $2}' | tr -d '\r')}"
MODE="${1:-all}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/bw-contract-parity.XXXXXX")"
NET="bw-parity-net-$$"
SRV="bw-parity-srv-$$"
APP="bw-parity-app-$$"
PASS_COUNT=0
FAIL_COUNT=0

cleanup() {
  local rc=$?
  timeout 15 docker rm -f "$APP" "$SRV" >/dev/null 2>&1 || true
  timeout 15 docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$WORK"
  return "$rc"
}
trap cleanup EXIT

record_result() {
  local ok="$1" label="$2" detail="${3:-}"
  if [[ "$ok" -eq 0 ]]; then
    echo "  PASS  [PARITY] $label"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "  FAIL  [PARITY] $label${detail:+ — $detail}" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

pull_image_with_retry() {
  local attempt
  for attempt in 1 2 3; do
    if docker pull --quiet "$@"; then
      return 0
    fi
    if [[ "$attempt" -lt 3 ]]; then
      sleep $((attempt * 2))
    fi
  done
  return 1
}

run_filebeat_parity() {
  echo "=== Real Container Contract Parity: Filebeat ($FILEBEAT_IMAGE) ==="
  docker image inspect "$FILEBEAT_IMAGE" >/dev/null 2>&1 || pull_image_with_retry "$FILEBEAT_IMAGE" >/dev/null

  local out rc

  rc=0
  out=$(docker run --rm --user root --read-only \
    --security-opt no-new-privileges:true --cap-drop ALL \
    --tmpfs /usr/share/filebeat/logs --tmpfs /usr/share/filebeat/data \
    -v "$ROOT/Docker/filebeat.yml:/usr/share/filebeat/filebeat.yml:ro" \
    -v "$ROOT/Docker/check-endpoint.sh:/usr/share/filebeat/check-endpoint.sh:ro" \
    -v "$ROOT/Docker/start-filebeat.sh:/usr/share/filebeat/start-filebeat.sh:ro" \
    -e LOGSTASH_HOST=siem.example.test -e LOGSTASH_PORT=5044 \
    --entrypoint bash "$FILEBEAT_IMAGE" -c '
      set -euo pipefail
      grep -q -- "--strict.perms=false" /usr/share/filebeat/start-filebeat.sh
      config=$(filebeat export config --strict.perms=false)
      printf "%s\n" "$config" | grep -q "^  logstash:"
      filebeat test config -c /usr/share/filebeat/filebeat.yml --strict.perms=false >/dev/null
    ' 2>&1) || rc=$?
  record_result "$rc" "Filebeat-01: non-root :ro bind mount + real export/test config (Logstash)" "$out"

  rc=0
  out=$(docker run --rm --user root --read-only \
    --security-opt no-new-privileges:true --cap-drop ALL \
    --tmpfs /usr/share/filebeat/logs --tmpfs /usr/share/filebeat/data \
    -v "$ROOT/Docker/filebeat.elasticsearch.yml:/usr/share/filebeat/filebeat.yml:ro" \
    -v "$ROOT/Docker/check-endpoint.sh:/usr/share/filebeat/check-endpoint.sh:ro" \
    -v "$ROOT/Docker/start-filebeat.sh:/usr/share/filebeat/start-filebeat.sh:ro" \
    -e ELASTICSEARCH_HOST=es.example.test -e ELASTICSEARCH_PORT=9200 \
    -e ELASTICSEARCH_PROTOCOL=http -e ELASTICSEARCH_API_KEY=dummykey \
    "$FILEBEAT_IMAGE" /bin/bash /usr/share/filebeat/start-filebeat.sh 2>&1) || rc=$?
  if [[ "$rc" -ne 0 && "$out" == *"Elasticsearch requires HTTPS."* ]]; then
    record_result 0 "Filebeat-02: real compose invocation rejects ELASTICSEARCH_PROTOCOL=http"
  else
    record_result 1 "Filebeat-02: real compose invocation rejects ELASTICSEARCH_PROTOCOL=http" "rc=$rc out=$out"
  fi

  rc=0
  out=$(docker run --rm --user root --read-only \
    --security-opt no-new-privileges:true --cap-drop ALL \
    --tmpfs /usr/share/filebeat/logs --tmpfs /usr/share/filebeat/data \
    -v "$ROOT/Docker/filebeat.elasticsearch.yml:/usr/share/filebeat/filebeat.yml:ro" \
    -v "$ROOT/Docker/check-endpoint.sh:/usr/share/filebeat/check-endpoint.sh:ro" \
    -v "$ROOT/Docker/start-filebeat.sh:/usr/share/filebeat/start-filebeat.sh:ro" \
    -e ELASTICSEARCH_HOST=https://es.example.test -e ELASTICSEARCH_PORT=9200 \
    -e ELASTICSEARCH_PROTOCOL=https -e ELASTICSEARCH_API_KEY=dummykey \
    "$FILEBEAT_IMAGE" /bin/bash /usr/share/filebeat/start-filebeat.sh 2>&1) || rc=$?
  if [[ "$rc" -ne 0 && "$out" == *"bare host"* ]]; then
    record_result 0 "Filebeat-03: real compose invocation rejects schemed ELASTICSEARCH_HOST"
  else
    record_result 1 "Filebeat-03: real compose invocation rejects schemed ELASTICSEARCH_HOST" "rc=$rc out=$out"
  fi

  cat > "$WORK/plain-es.yml" <<'YAML'
filebeat.inputs:
  - type: filestream
    id: bridgewatcher-logs
    paths:
      - /var/log/bridgewatcher/*.log
output.elasticsearch:
  hosts: ["http://plain-es.example.test:9200"]
YAML
  chmod 0644 "$WORK/plain-es.yml"
  rc=0
  out=$(docker run --rm --user root --read-only \
    --security-opt no-new-privileges:true --cap-drop ALL \
    --tmpfs /usr/share/filebeat/logs --tmpfs /usr/share/filebeat/data \
    -v "$WORK/plain-es.yml:/usr/share/filebeat/filebeat.yml:ro" \
    -v "$ROOT/Docker/check-endpoint.sh:/usr/share/filebeat/check-endpoint.sh:ro" \
    -v "$ROOT/Docker/start-filebeat.sh:/usr/share/filebeat/start-filebeat.sh:ro" \
    -e ELASTICSEARCH_PROTOCOL=https \
    "$FILEBEAT_IMAGE" /bin/bash /usr/share/filebeat/start-filebeat.sh 2>&1) || rc=$?
  if [[ "$rc" -ne 0 && "$out" == *"HTTPS"* ]]; then
    record_result 0 "Filebeat-04: real container rejects plaintext http:// inside exported ES YAML"
  else
    record_result 1 "Filebeat-04: real container rejects plaintext http:// inside exported ES YAML" "rc=$rc out=$out"
  fi

  cat > "$WORK/upper-es.yml" <<'YAML'
filebeat.inputs:
  - type: filestream
    id: bridgewatcher-logs
    paths:
      - /var/log/bridgewatcher/*.log
output.elasticsearch:
  hosts: ["HTTP://plain-es.example.test:9200"]
YAML
  chmod 0644 "$WORK/upper-es.yml"
  rc=0
  out=$(docker run --rm --user root --read-only \
    --security-opt no-new-privileges:true --cap-drop ALL \
    --tmpfs /usr/share/filebeat/logs --tmpfs /usr/share/filebeat/data \
    -v "$WORK/upper-es.yml:/usr/share/filebeat/filebeat.yml:ro" \
    -v "$ROOT/Docker/check-endpoint.sh:/usr/share/filebeat/check-endpoint.sh:ro" \
    -v "$ROOT/Docker/start-filebeat.sh:/usr/share/filebeat/start-filebeat.sh:ro" \
    -e ELASTICSEARCH_PROTOCOL=https \
    "$FILEBEAT_IMAGE" /bin/bash /usr/share/filebeat/start-filebeat.sh 2>&1) || rc=$?
  if [[ "$rc" -ne 0 && "$out" == *"HTTPS"* ]]; then
    record_result 0 "Filebeat-04b: real container rejects uppercase HTTP:// inside exported ES YAML"
  else
    record_result 1 "Filebeat-04b: real container rejects uppercase HTTP:// inside exported ES YAML" "rc=$rc out=$out"
  fi

  cat > "$WORK/schemeless-es.yml" <<'YAML'
filebeat.inputs:
  - type: filestream
    id: bridgewatcher-logs
    paths:
      - /var/log/bridgewatcher/*.log
output.elasticsearch:
  hosts: ["plain-es.example.test:9200"]
YAML
  chmod 0644 "$WORK/schemeless-es.yml"
  rc=0
  out=$(docker run --rm --user root --read-only \
    --security-opt no-new-privileges:true --cap-drop ALL \
    --tmpfs /usr/share/filebeat/logs --tmpfs /usr/share/filebeat/data \
    -v "$WORK/schemeless-es.yml:/usr/share/filebeat/filebeat.yml:ro" \
    -v "$ROOT/Docker/check-endpoint.sh:/usr/share/filebeat/check-endpoint.sh:ro" \
    -v "$ROOT/Docker/start-filebeat.sh:/usr/share/filebeat/start-filebeat.sh:ro" \
    -e ELASTICSEARCH_PROTOCOL=https \
    "$FILEBEAT_IMAGE" /bin/bash /usr/share/filebeat/start-filebeat.sh 2>&1) || rc=$?
  if [[ "$rc" -ne 0 && "$out" == *"HTTPS"* ]]; then
    record_result 0 "Filebeat-04c: real container rejects schemeless ES host without protocol: https"
  else
    record_result 1 "Filebeat-04c: real container rejects schemeless ES host without protocol: https" "rc=$rc out=$out"
  fi

  cat > "$WORK/es-disabled.yml" <<'YAML'
filebeat.inputs:
  - type: filestream
    id: bridgewatcher-logs
    paths:
      - /var/log/bridgewatcher/*.log
output.elasticsearch:
  enabled: false
  hosts: ["https://es.example.test:9200"]
output.logstash:
  hosts: ["siem.example.test:5044"]
YAML
  chmod 0644 "$WORK/es-disabled.yml"
  cat > "$WORK/filebeat-05.sh" <<'FB05'
set -euo pipefail
shim_dir="$(mktemp -d)"
trap 'rm -rf "$shim_dir"' EXIT
cat > "$shim_dir/filebeat" <<'SH'
#!/usr/bin/env bash
if [[ "${1-}" == "export" ]]; then
  exec /usr/share/filebeat/filebeat "$@"
fi
printf "FILEBEAT_EXEC_OK\n"
SH
chmod +x "$shim_dir/filebeat"
out="$(PATH="$shim_dir:$PATH" bash /usr/share/filebeat/start-filebeat.sh)"
[[ "$out" == "FILEBEAT_EXEC_OK" ]]
FB05
  chmod 0755 "$WORK/filebeat-05.sh"
  rc=0
  out=$(timeout 30 docker run --rm --user root --read-only \
    --security-opt no-new-privileges:true --cap-drop ALL \
    --tmpfs /usr/share/filebeat/logs --tmpfs /usr/share/filebeat/data --tmpfs /tmp:rw,exec,nosuid \
    -v "$WORK/es-disabled.yml:/usr/share/filebeat/filebeat.yml:ro" \
    -v "$ROOT/Docker/check-endpoint.sh:/usr/share/filebeat/check-endpoint.sh:ro" \
    -v "$ROOT/Docker/start-filebeat.sh:/usr/share/filebeat/start-filebeat.sh:ro" \
    -v "$WORK/filebeat-05.sh:/tmp/filebeat-05.sh:ro" \
    -e ELASTICSEARCH_PROTOCOL=http \
    --entrypoint bash "$FILEBEAT_IMAGE" /tmp/filebeat-05.sh 2>&1) || rc=$?
  record_result "$rc" "Filebeat-05: real start-filebeat.sh allows output.elasticsearch.enabled=false" "$out"

  cat > "$WORK/scalar-es.yml" <<'YAML'
filebeat.inputs:
  - type: filestream
    id: bridgewatcher-logs
    paths:
      - /var/log/bridgewatcher/*.log
output.elasticsearch:
  hosts: "http://plain-es.example.test:9200"
YAML
  chmod 0644 "$WORK/scalar-es.yml"
  rc=0
  out=$(docker run --rm --user root --read-only \
    --security-opt no-new-privileges:true --cap-drop ALL \
    --tmpfs /usr/share/filebeat/logs --tmpfs /usr/share/filebeat/data \
    -v "$WORK/scalar-es.yml:/usr/share/filebeat/filebeat.yml:ro" \
    -v "$ROOT/Docker/check-endpoint.sh:/usr/share/filebeat/check-endpoint.sh:ro" \
    -v "$ROOT/Docker/start-filebeat.sh:/usr/share/filebeat/start-filebeat.sh:ro" \
    -e ELASTICSEARCH_PROTOCOL=https \
    "$FILEBEAT_IMAGE" /bin/bash /usr/share/filebeat/start-filebeat.sh 2>&1) || rc=$?
  if [[ "$rc" -ne 0 && "$out" == *"HTTPS"* ]]; then
    record_result 0 "Filebeat-06: real container rejects scalar http:// ES host"
  else
    record_result 1 "Filebeat-06: real container rejects scalar http:// ES host" "rc=$rc out=$out"
  fi

  cat > "$WORK/indent-es.yml" <<'YAML'
filebeat.inputs:
  - type: filestream
    id: bridgewatcher-logs
    paths:
      - /var/log/bridgewatcher/*.log
output.elasticsearch:
  hosts:
      - http://plain-es.example.test:9200
YAML
  chmod 0644 "$WORK/indent-es.yml"
  rc=0
  out=$(docker run --rm --user root --read-only \
    --security-opt no-new-privileges:true --cap-drop ALL \
    --tmpfs /usr/share/filebeat/logs --tmpfs /usr/share/filebeat/data \
    -v "$WORK/indent-es.yml:/usr/share/filebeat/filebeat.yml:ro" \
    -v "$ROOT/Docker/check-endpoint.sh:/usr/share/filebeat/check-endpoint.sh:ro" \
    -v "$ROOT/Docker/start-filebeat.sh:/usr/share/filebeat/start-filebeat.sh:ro" \
    -e ELASTICSEARCH_PROTOCOL=https \
    "$FILEBEAT_IMAGE" /bin/bash /usr/share/filebeat/start-filebeat.sh 2>&1) || rc=$?
  if [[ "$rc" -ne 0 && "$out" == *"HTTPS"* ]]; then
    record_result 0 "Filebeat-07: real container rejects 6-space indented http:// ES host"
  else
    record_result 1 "Filebeat-07: real container rejects 6-space indented http:// ES host" "rc=$rc out=$out"
  fi
}

run_bridgewatcher_parity() {
  echo "=== Real Container Contract Parity: BridgeWatcher ($IMAGE_TAG) ==="
  docker image inspect "$IMAGE_TAG" >/dev/null 2>&1 || {
    record_result 1 "BridgeWatcher image present" "missing image $IMAGE_TAG"
    return
  }
  docker image inspect "$E2E_FIXTURE_IMAGE" >/dev/null 2>&1 || pull_image_with_retry "$E2E_FIXTURE_IMAGE" >/dev/null

  local host="parity.bridgewatcher.test"
  mkdir -p "$WORK/tls" "$WORK/ca" "$WORK/ca-empty" "$WORK/records" "$WORK/logs" "$WORK/checkpoints"
  chmod 755 "$WORK" "$WORK/ca" "$WORK/ca-empty" "$WORK/records" "$WORK/logs"
  chmod 700 "$WORK/tls" "$WORK/checkpoints"

  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
    -subj "/CN=BridgeWatcher Parity CA" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$WORK/tls/ca.key" -out "$WORK/ca/ca.pem" 2>/dev/null
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$host" \
    -keyout "$WORK/tls/server.key" -out "$WORK/tls/server.csr" 2>/dev/null
  printf 'subjectAltName=DNS:%s\nextendedKeyUsage=serverAuth\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n' "$host" > "$WORK/tls/server.ext"
  openssl x509 -req -in "$WORK/tls/server.csr" -CA "$WORK/ca/ca.pem" -CAkey "$WORK/tls/ca.key" \
    -set_serial "0x$(openssl rand -hex 8)" -days 1 -extfile "$WORK/tls/server.ext" -out "$WORK/tls/server.pem" 2>/dev/null
  rm -f "$WORK/tls/ca.key" "$WORK/tls/server.csr" "$WORK/tls/server.ext"
  chmod 644 "$WORK/ca/ca.pem"

  cat > "$WORK/parity_server.py" <<'PY'
import json
import os
import ssl
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

FIX = Path('/fixtures')
REC = Path('/records')
PNG = (FIX / 'poseidonia-schedule.png').read_bytes()
HOST = os.environ['PARITY_HOST']
COUNTS = {}

def record_hit(path):
    COUNTS[path] = COUNTS.get(path, 0) + 1
    tmp = REC / 'counts.json.tmp'
    tmp.write_text(json.dumps(COUNTS, sort_keys=True), encoding='utf-8')
    tmp.replace(REC / 'counts.json')

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _send(self, status, body, ctype='application/json'):
        self.send_response(status)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Connection', 'close')
        self.end_headers()
        if body:
            self.wfile.write(body)

    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        record_hit(parsed.path)
        if parsed.path == '/__probe':
            self._send(200, b'ok', 'text/plain')
            return
        if parsed.path == '/dioriga/zero-byte.php':
            self._send(200, b'', 'image/png')
            return
        if parsed.path == '/dioriga/redirect.php':
            self.send_response(302)
            self.send_header('Location', f'https://{HOST}:8443/dioriga/redirect-target.php')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        if parsed.path == '/dioriga/redirect-target.php':
            self._send(200, PNG, 'image/png')
            return
        if parsed.path == '/dioriga/good.php':
            self._send(200, PNG, 'text/plain; charset=iso-8859-1')
            return
        self._send(404, b'not found', 'text/plain')

    def do_POST(self):
        parsed = urllib.parse.urlsplit(self.path)
        record_hit(parsed.path)
        length = int(self.headers.get('Content-Length') or 0)
        _ = self.rfile.read(length) if length > 0 else b''
        if parsed.path == '/pushover-status0':
            self._send(200, json.dumps({'status': 0, 'errors': ['application token is invalid']}).encode('utf-8'))
            return
        if parsed.path == '/pushover-status1':
            self._send(200, json.dumps({'status': 1, 'request': 'ok-req'}).encode('utf-8'))
            return
        if parsed.path == '/vision-top-error':
            self._send(200, json.dumps({'error': {'code': 403, 'message': 'API key expired'}}).encode('utf-8'))
            return
        self._send(404, b'{}')

srv = HTTPServer(('0.0.0.0', 8443), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.minimum_version = ssl.TLSVersion.TLSv1_2
ctx.load_cert_chain('/tls/server.pem', '/tls/server.key')
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
(REC / 'counts.json').write_text('{}', encoding='utf-8')
(REC / 'ready').write_text('ok', encoding='utf-8')
srv.serve_forever()
PY
  chmod 0644 "$WORK/parity_server.py"

  docker network create --internal "$NET" >/dev/null
  docker run -d --name "$SRV" --network "$NET" --network-alias "$host" \
    --pull=never --user "$(id -u):$(id -g)" --read-only --cap-drop ALL --security-opt no-new-privileges \
    -e PYTHONDONTWRITEBYTECODE=1 -e PARITY_HOST="$host" \
    -v "$WORK/parity_server.py:/srv/parity_server.py:ro" \
    -v "$ROOT/Tests/E2E/fixtures:/fixtures:ro" \
    -v "$WORK/tls:/tls:ro" -v "$WORK/records:/records" \
    "$E2E_FIXTURE_IMAGE" python /srv/parity_server.py >/dev/null

  for _ in $(seq 1 40); do
    [[ -f "$WORK/records/ready" ]] && break
    sleep 0.25
  done
  [[ -f "$WORK/records/ready" ]] || {
    record_result 1 "Parity TLS server started" "timeout waiting for ready file"
    return
  }

  local pwsh_checks
  IFS= read -r -d '' pwsh_checks <<'PWSH' || true
$ErrorActionPreference = 'Stop'
$modPath = '/home/appuser/scripts/modules/BridgeWatcher/BridgeWatcher.psd1'
Import-Module -Name $modPath -Force
$mod = Get-Module -Name 'BridgeWatcher'
$baseHost = $env:PARITY_HOST

function Invoke-ParityCheck {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        Write-Output "PASS|$Name"
    } catch {
        Write-Output "FAIL|$Name|$($_.Exception.Message)"
    }
}

Invoke-ParityCheck 'BW-01: Pushover HTTP 200 status=0 fails stop over real TLS 1.2+' {
    $cfg = New-BridgeConfiguration -BaseUrl "https://${baseHost}:8443/dioriga" -PushoverApiUrl "https://${baseHost}:8443/pushover-status0" -LogDirectory '/tmp/bw-logs'
    $caughtErr = $null
    try {
        Send-BridgePushover -PoUserKey 'u' -PoApiKey 't' -Message 'hello' -Configuration $cfg -Confirm:$false
    } catch {
        $caughtErr = $_
    }
    if ($null -eq $caughtErr -or $caughtErr.FullyQualifiedErrorId -notlike 'PushoverSendError*' -or $caughtErr.Exception.Message -notmatch 'status=0.*application token is invalid') {
        throw "Expected PushoverSendError with status=0 detail on HTTP 200 status=0, got: $caughtErr"
    }
}

Invoke-ParityCheck 'BW-02: Pushover HTTP 200 status=1 succeeds over real TLS 1.2+' {
    $cfg = New-BridgeConfiguration -BaseUrl "https://${baseHost}:8443/dioriga" -PushoverApiUrl "https://${baseHost}:8443/pushover-status1" -LogDirectory '/tmp/bw-logs'
    Send-BridgePushover -PoUserKey 'u' -PoApiKey 't' -Message 'hello' -Configuration $cfg -Confirm:$false
}

Invoke-ParityCheck 'BW-03: Zero-byte HTTP 200 image fails stop with InvalidDataException in Get-BridgeImageBuffer over real TLS' {
    $threwInvalid = $false
    try {
        $null = & $mod {
            param($h)
            Get-BridgeImageBuffer -Url "https://${h}:8443/dioriga/zero-byte.php" -TimeoutSec 5
        } $baseHost
    } catch {
        $threwInvalid = ($_.Exception -is [System.IO.InvalidDataException])
    }
    if (-not $threwInvalid) { throw 'Get-BridgeImageBuffer did not throw InvalidDataException on 0-byte HTTP 200 body' }
}

Invoke-ParityCheck 'BW-04: Binary PNG served as text/plain; charset=iso-8859-1 preserves exact MD5 over real TLS' {
    $cfg = New-BridgeConfiguration -BaseUrl "https://${baseHost}:8443/dioriga" -LogDirectory '/tmp/bw-logs'
    $obj = & $mod {
        param($c)
        Get-BridgeStatusObject -Location 'poseidonia' -Status $c.Statuses.ClosedWithSchedule -Timestamp '2026-12-25T10:00:00Z' -ImageSrc 'good.php' -Configuration $c
    } $cfg
    if ($obj.ImageHash -ne 'CD918AA95F316456C5D42A80D4DC7D75') { throw "Unexpected MD5: $($obj.ImageHash)" }
}

Invoke-ParityCheck 'BW-05: Redirect 302 on image endpoint is refused with MaximumRedirection=0 over real TLS' {
    $threw = $false
    try {
        $null = & $mod { param($h) Get-BridgeImageBuffer -Url "https://${h}:8443/dioriga/redirect.php" -TimeoutSec 5 } $baseHost
    } catch {
        $threw = $true
    }
    if (-not $threw) { throw 'Redirect 302 was followed instead of rejected' }
}

Invoke-ParityCheck 'BW-06: Google Vision HTTP 200 top-level error object fails stop over real TLS' {
    $cfg = New-BridgeConfiguration -BaseUrl "https://${baseHost}:8443/dioriga" -OCRApiUrl "https://${baseHost}:8443/vision-top-error" -LogDirectory '/tmp/bw-logs'
    $caughtErr = $null
    try {
        $null = & $mod {
            param($c, $h)
            Invoke-BridgeOCRGoogleCloud -Configuration $c -ApiKey 'k' -ImageUri "https://${h}:8443/dioriga/good.php"
        } $cfg $baseHost
    } catch {
        $caughtErr = $_
    }
    if ($null -eq $caughtErr -or $caughtErr.Exception.Message -notmatch 'Google Vision') {
        throw "Expected Google Vision error throw on top-level API error, got: $caughtErr"
    }
}
PWSH

  local -a extra_mounts=()
  if [[ "${PARITY_MOUNT_LOCAL:-0}" == "1" ]]; then
    extra_mounts=(
      -v "$ROOT/BridgeWatcher:/home/appuser/scripts/modules/BridgeWatcher:ro"
      -v "$ROOT/run.ps1:/home/appuser/scripts/run.ps1:ro"
    )
  fi

  local run_out docker_rc=0
  run_out=$(docker run --rm --pull=never --name "$APP" --network "$NET" \
    --read-only --tmpfs /tmp:rw,noexec,nosuid --cap-drop ALL --security-opt no-new-privileges \
    -e PARITY_HOST="$host" \
    -e SSL_CERT_FILE=/e2e/ca/ca.pem -e SSL_CERT_DIR=/e2e/ca-empty \
    -e BRIDGEWATCHER_PENDING_DIR=/tmp/bw-checkpoints \
    -v "$WORK/ca/ca.pem:/e2e/ca/ca.pem:ro" \
    -v "$WORK/ca-empty:/e2e/ca-empty:ro" \
    "${extra_mounts[@]}" \
    --entrypoint pwsh "$IMAGE_TAG" \
    -NoLogo -NoProfile -NonInteractive -Command "$pwsh_checks" 2>&1) || docker_rc=$?

  if [[ "$docker_rc" -ne 0 ]]; then
    record_result 1 "BridgeWatcher container parity execution exited $docker_rc" "$run_out"
    return
  fi

  local line status name detail found=0
  while IFS= read -r line; do
    if [[ "$line" == PASS\|* ]]; then
      found=$((found + 1))
      name="${line#PASS|}"
      record_result 0 "$name"
    elif [[ "$line" == FAIL\|* ]]; then
      found=$((found + 1))
      status="${line#FAIL|}"
      name="${status%%|*}"
      detail="${status#*|}"
      record_result 1 "$name" "$detail"
    fi
  done <<< "$run_out"

  if [[ "$found" -ne 6 ]]; then
    record_result 1 "BridgeWatcher container parity check count" "expected 6 checks, got $found; output=$run_out"
    return
  fi

  local po0_hits redir_hits
  po0_hits=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("/pushover-status0", 0))' "$WORK/records/counts.json")
  redir_hits=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("/dioriga/redirect-target.php", 0))' "$WORK/records/counts.json")
  if [[ "$po0_hits" -eq 1 ]]; then
    record_result 0 "BW-01b: Pushover HTTP 200 status=0 fast-failed on attempt 1 (server recorded 1 hit)"
  else
    record_result 1 "BW-01b: Pushover HTTP 200 status=0 fast-failed on attempt 1" "expected 1 hit, got $po0_hits"
  fi
  if [[ "$redir_hits" -eq 0 ]]; then
    record_result 0 "BW-05b: Redirect target received 0 requests (MaximumRedirection=0 verified server-side)"
  else
    record_result 1 "BW-05b: Redirect target received 0 requests" "expected 0 hits, got $redir_hits"
  fi
}

case "$MODE" in
  all)
    run_filebeat_parity
    run_bridgewatcher_parity
    ;;
  filebeat)
    run_filebeat_parity
    ;;
  bridgewatcher)
    run_bridgewatcher_parity
    ;;
  *)
    echo "usage: run-contract-parity.sh [all|filebeat|bridgewatcher]" >&2
    exit 2
    ;;
esac

echo "Contract parity summary: $PASS_COUNT passed, $FAIL_COUNT failed."
[[ "$FAIL_COUNT" -eq 0 ]]
