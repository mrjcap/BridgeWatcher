#!/usr/bin/env bash
set -euo pipefail

guard="${BASH_SOURCE[0]%/*}/../Docker/check-endpoint.sh"
unset ELASTICSEARCH_HOST ELASTICSEARCH_PORT ELASTICSEARCH_PROTOCOL
[[ $(bash "$guard" printf started) == started ]]
for host in es.example.com '[2001:db8::1]'; do
  [[ $(ELASTICSEARCH_HOST="$host" ELASTICSEARCH_PORT=9243 ELASTICSEARCH_PROTOCOL=https bash "$guard" printf started) == started ]]
done
for setting in ELASTICSEARCH_HOST=https://es.example.com ELASTICSEARCH_HOST=es.example.com/path \
               ELASTICSEARCH_PROTOCOL=http ELASTICSEARCH_PORT=9200/path ELASTICSEARCH_PORT=65536; do
  if output=$(env "$setting" bash "$guard" printf started); then exit 1; fi
  [[ -z $output ]]
done
