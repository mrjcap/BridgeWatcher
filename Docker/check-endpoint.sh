#!/usr/bin/env bash
set -euo pipefail

if [[ ${ELASTICSEARCH_PROTOCOL-https} != https ]]; then
  echo 'Elasticsearch requires HTTPS.' >&2
  exit 1
fi

if [[ -n ${ELASTICSEARCH_HOST+x} && -z $ELASTICSEARCH_HOST ]]; then
  echo 'Set ELASTICSEARCH_HOST to a bare host without a scheme, port, or path.' >&2
  exit 1
fi
host=${ELASTICSEARCH_HOST-}
ipv6='^\[[[:xdigit:]:.]+\]$'
if [[ -n $host && ! $host =~ ^[[:alnum:]._-]+$ && ! $host =~ $ipv6 ]]; then
  echo 'Set ELASTICSEARCH_HOST to a bare host without a scheme, port, or path.' >&2
  exit 1
fi

port=${ELASTICSEARCH_PORT-9200}
if [[ ! $port =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
  echo 'Set ELASTICSEARCH_PORT to a number between 1 and 65535.' >&2
  exit 1
fi

exec "$@"
