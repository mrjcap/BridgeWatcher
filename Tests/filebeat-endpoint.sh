#!/usr/bin/env bash
set -euo pipefail

guard="${BASH_SOURCE[0]%/*}/../Docker/check-endpoint.sh"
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

for host in https://es.example.com es.example.com/path es.example.com:9200; do
  assert_rejected "ELASTICSEARCH_HOST=$host" 'Set ELASTICSEARCH_HOST to a bare host without a scheme, port, or path.'
done
for protocol in http ''; do
  assert_rejected "ELASTICSEARCH_PROTOCOL=$protocol" 'Elasticsearch requires HTTPS.'
done
for port in '' 0 -1 65536 9200/path; do
  assert_rejected "ELASTICSEARCH_PORT=$port" 'Set ELASTICSEARCH_PORT to a number between 1 and 65535.'
done
