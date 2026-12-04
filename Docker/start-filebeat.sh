#!/usr/bin/env bash
set -euo pipefail

# Filebeat normalizes dotted and nested configuration keys when exporting.
config=$(filebeat export config)
elasticsearch=$(printf '%s\n' "$config" | awk '
  /^output:$/ { in_output = 1; next }
  in_output && /^[^ ]/ { in_output = 0 }
  in_output && /^  [^ ]/ { in_elasticsearch = ($0 == "  elasticsearch:"); if (in_elasticsearch) found = 1; next }
  in_output && in_elasticsearch && /^    enabled: false$/ { found = 0 }
  END { print found ? "true" : "false" }
')

if [[ $elasticsearch == true ]]; then
  exec bash "${BASH_SOURCE[0]%/*}/check-endpoint.sh" filebeat --environment container
fi
exec filebeat --environment container
