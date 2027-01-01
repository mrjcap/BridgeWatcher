#!/usr/bin/env bash
set -euo pipefail

guard="${BASH_SOURCE[0]%/*}/../Docker/check-endpoint.sh"
readonly ERR_HTTPS='Elasticsearch requires HTTPS.'
unset ELASTICSEARCH_HOST ELASTICSEARCH_PORT ELASTICSEARCH_PROTOCOL
[[ $(bash "$guard" printf started) == started ]]
for host in es.example.com '[2001:db8::1]'; do
  [[ $(ELASTICSEARCH_HOST="$host" ELASTICSEARCH_PORT=9243 ELASTICSEARCH_PROTOCOL=https bash "$guard" printf started) == started ]]
done
assert_rejected() {
  local setting=$1 expected_message=$2 output status=0
  output=$(env "$setting" bash "$guard" printf started 2>&1) || status=$?
  if [[ $status != 1 || $output != "$expected_message" ]]; then
    printf 'Expected rejection of %s, got exit %s and output: %s\n' "$setting" "$status" "$output" >&2
    return 1
  fi
}

for port in 1 00008 65535; do
  [[ $(ELASTICSEARCH_PORT="$port" bash "$guard" printf '<%s>' 'argument with spaces') == '<argument with spaces>' ]]
done

for host in '' https://es.example.com es.example.com/path es.example.com:9200; do
  assert_rejected "ELASTICSEARCH_HOST=$host" 'Set ELASTICSEARCH_HOST to a bare host without a scheme, port, or path.'
done
for protocol in http ''; do
  assert_rejected "ELASTICSEARCH_PROTOCOL=$protocol" "$ERR_HTTPS"
done
for port in '' 0 -1 65536 9200/path; do
  assert_rejected "ELASTICSEARCH_PORT=$port" 'Set ELASTICSEARCH_PORT to a number between 1 and 65535.'
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/filebeat" <<'EOF'
#!/usr/bin/env bash
if [[ $* == 'export config --strict.perms=false' ]]; then
  [[ ${EXPORT_FAIL-} != 1 ]] || exit 1
  cat "$EXPORTED_CONFIG"
else
  [[ $* == '--environment container --strict.perms=false' ]] || exit 1
  printf started
fi
EOF
chmod +x "$tmp/filebeat"
export PATH="$tmp:$PATH" EXPORTED_CONFIG="$tmp/config.yml"
start="${BASH_SOURCE[0]%/*}/../Docker/start-filebeat.sh"

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  logstash:
    hosts: [logstash:5044]
EOF
[[ $(ELASTICSEARCH_PROTOCOL=http ELASTICSEARCH_HOST=https://invalid ELASTICSEARCH_PORT=invalid bash "$start") == started ]]

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  elasticsearch:
    hosts: [https://elasticsearch:9200]
EOF
[[ $(ELASTICSEARCH_PROTOCOL=https bash "$start") == started ]]
if output=$(ELASTICSEARCH_PROTOCOL=http bash "$start"); then exit 1; fi
[[ -z $output ]]

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  elasticsearch:
    hosts:
    - http://plain.example.test:9200
EOF
if output=$(ELASTICSEARCH_PROTOCOL=https bash "$start" 2>&1); then exit 1; fi
[[ $output == "$ERR_HTTPS" ]]

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  elasticsearch:
    protocol: HTTP
    hosts: [elasticsearch:9200]
EOF
if output=$(ELASTICSEARCH_PROTOCOL=https bash "$start" 2>&1); then exit 1; fi
[[ $output == "$ERR_HTTPS" ]]

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  elasticsearch:
    hosts:
    - HTTP://plain.example.test:9200
EOF
if output=$(ELASTICSEARCH_PROTOCOL=https bash "$start" 2>&1); then exit 1; fi
[[ $output == "$ERR_HTTPS" ]]

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  elasticsearch:
    hosts:
    - plain.example.test:9200
EOF
if output=$(ELASTICSEARCH_PROTOCOL=https bash "$start" 2>&1); then exit 1; fi
[[ $output == "$ERR_HTTPS" ]]

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  elasticsearch:
    hosts:
    - https://es1.example.test:9200
    - es2.example.test:9200
EOF
if output=$(ELASTICSEARCH_PROTOCOL=https bash "$start" 2>&1); then exit 1; fi
[[ $output == "$ERR_HTTPS" ]]

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  elasticsearch:
    protocol: https
    hosts:
    - http://plain.example.test:9200
EOF
if output=$(ELASTICSEARCH_PROTOCOL=https bash "$start" 2>&1); then exit 1; fi
[[ $output == "$ERR_HTTPS" ]]

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  elasticsearch:
    protocol: https
    hosts:
    - es.example.test:9200
EOF
[[ $(ELASTICSEARCH_PROTOCOL=https bash "$start") == started ]]

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  elasticsearch:
    hosts: http://plain.example.test:9200
EOF
if output=$(ELASTICSEARCH_PROTOCOL=https bash "$start" 2>&1); then exit 1; fi
[[ $output == "$ERR_HTTPS" ]]

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  elasticsearch:
    hosts:
      - http://plain.example.test:9200
EOF
if output=$(ELASTICSEARCH_PROTOCOL=https bash "$start" 2>&1); then exit 1; fi
[[ $output == "$ERR_HTTPS" ]]

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  elasticsearch:
    hosts: https://es.example.test:9200
EOF
[[ $(ELASTICSEARCH_PROTOCOL=https bash "$start") == started ]]

cat > "$EXPORTED_CONFIG" <<'EOF'
output:
  elasticsearch:
    enabled: false
    hosts:
    - http://disabled.example.test:9200
  logstash:
    hosts: [logstash:5044]
EOF
[[ $(ELASTICSEARCH_PROTOCOL=http bash "$start") == started ]]
if output=$(EXPORT_FAIL=1 bash "$start"); then exit 1; fi
[[ -z $output ]]
