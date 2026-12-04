#!/usr/bin/env bash
set -euo pipefail

guard="${BASH_SOURCE[0]%/*}/../Docker/check-endpoint.sh"
unset ELASTICSEARCH_HOST ELASTICSEARCH_PORT ELASTICSEARCH_PROTOCOL
[[ $(bash "$guard" printf started) == started ]]
for host in es.example.com '[2001:db8::1]'; do
  [[ $(ELASTICSEARCH_HOST="$host" ELASTICSEARCH_PORT=9243 ELASTICSEARCH_PROTOCOL=https bash "$guard" printf started) == started ]]
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/filebeat" <<'EOF'
#!/usr/bin/env bash
if [[ $* == 'export config' ]]; then
  [[ ${EXPORT_FAIL-} != 1 ]] || exit 1
  cat "$EXPORTED_CONFIG"
else
  [[ $* == '--environment container' ]] || exit 1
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
    enabled: false
  logstash:
    hosts: [logstash:5044]
EOF
[[ $(ELASTICSEARCH_PROTOCOL=http bash "$start") == started ]]
if output=$(EXPORT_FAIL=1 bash "$start"); then exit 1; fi
[[ -z $output ]]
for setting in ELASTICSEARCH_HOST=https://es.example.com ELASTICSEARCH_HOST=es.example.com/path \
               ELASTICSEARCH_PROTOCOL=http ELASTICSEARCH_PORT=9200/path ELASTICSEARCH_PORT=65536; do
  if output=$(env "$setting" bash "$guard" printf started); then exit 1; fi
  [[ -z $output ]]
done
