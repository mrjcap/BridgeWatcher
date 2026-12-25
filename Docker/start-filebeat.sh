#!/usr/bin/env bash
set -euo pipefail

# Filebeat normalizes dotted and nested configuration keys when exporting.
config=$(filebeat export config --strict.perms=false)
es_check=$(printf '%s\n' "$config" | awk '
  /^output:$/ { in_output = 1; next }
  in_output && /^[^ ]/ { in_output = 0; in_elasticsearch = 0; in_hosts = 0 }
  in_output && /^  [^ ]/ {
    in_elasticsearch = ($0 == "  elasticsearch:")
    in_hosts = 0
    if (in_elasticsearch) { found = 1 }
    next
  }
  in_output && in_elasticsearch && /^    enabled:[[:space:]]*false[[:space:]]*$/ { found = 0; in_hosts = 0; next }
  in_output && in_elasticsearch && /^    protocol:/ {
    in_hosts = 0
    val = tolower($0)
    sub(/^    protocol:[[:space:]]*/, "", val)
    gsub(/^["'\'']|["'\''][[:space:]]*$|[[:space:]]*$/, "", val)
    proto = val
    if (proto != "https") { insecure = 1 }
    next
  }
  in_output && in_elasticsearch && /^    hosts:/ {
    rest = $0
    sub(/^    hosts:[[:space:]]*/, "", rest)
    if (rest ~ /^\[/) {
      in_hosts = 0
      gsub(/^\[|\][[:space:]]*$/, "", rest)
      n = split(rest, items, ",")
      for (i = 1; i <= n; i++) {
        h = tolower(items[i])
        gsub(/^[[:space:]]*["'\'']?|["'\'']?[[:space:]]*$/, "", h)
        if (h == "") { continue }
        host_count++
        if (h ~ /:\/\//) {
          if (h !~ /^https:\/\//) { insecure = 1 }
        } else {
          has_schemeless_host = 1
        }
      }
    } else {
      in_hosts = 1
    }
    next
  }
  in_output && in_elasticsearch && in_hosts && /^    -[[:space:]]+/ {
    h = tolower($0)
    sub(/^    -[[:space:]]+/, "", h)
    gsub(/^["'\'']|["'\''][[:space:]]*$|[[:space:]]*$/, "", h)
    if (h != "") {
      host_count++
      if (h ~ /:\/\//) {
        if (h !~ /^https:\/\//) { insecure = 1 }
      } else {
        has_schemeless_host = 1
      }
    }
    next
  }
  in_output && in_elasticsearch && /^    [^ -]/ { in_hosts = 0 }
  END {
    if (!found) { print "disabled" }
    else if (insecure || (has_schemeless_host && proto != "https") || (host_count == 0 && proto != "https")) { print "insecure" }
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
