#!/usr/bin/env bash
set -euo pipefail

# Filebeat normalizes dotted and nested configuration keys when exporting.
config=$(filebeat export config --strict.perms=false)
es_check=$(printf '%s\n' "$config" | awk '
  /^output:$/ { in_output = 1; next }
  in_output && /^[^ ]/ { in_output = 0; in_elasticsearch = 0 }
  in_output && /^  [^ ]/ { in_elasticsearch = ($0 == "  elasticsearch:"); if (in_elasticsearch) found = 1; next }
  in_output && in_elasticsearch && /^    enabled: false$/ { found = 0 }
  in_output && in_elasticsearch && (/http:\/\// || /^    protocol:[[:space:]]*["'\'']?http["'\'']?[[:space:]]*$/) { insecure = 1 }
  END {
    if (!found) { print "disabled" }
    else if (insecure) { print "insecure" }
    else { print "enabled" }
  }
')

if [[ $es_check == insecure ]]; then
  echo 'Elasticsearch requires HTTPS.' >&2
  exit 1
fi

if [[ $es_check == enabled ]]; then
  exec bash "${BASH_SOURCE[0]%/*}/check-endpoint.sh" filebeat --environment container --strict.perms=false
fi
exec filebeat --environment container --strict.perms=false
