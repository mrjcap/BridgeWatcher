#!/usr/bin/env bash
set -euo pipefail

config=$(filebeat export config --strict.perms=false)
es_check=$(printf '%s\n' "$config" | awk '
  function check_host(raw,   h) {
    h = tolower(raw)
    gsub(/^[[:space:]]*["'\'']?|["'\'']?[[:space:]]*$/, "", h)
    if (h == "") { return }
    host_count++
    if (h ~ /:\/\//) {
      if (h !~ /^https:\/\//) { insecure = 1 }
    } else {
      has_schemeless_host = 1
    }
  }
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
        check_host(items[i])
      }
    } else if (rest != "") {
      in_hosts = 0
      check_host(rest)
    } else {
      in_hosts = 1
    }
    next
  }
  in_output && in_elasticsearch && in_hosts && /^    [[:space:]]*-[[:space:]]+/ {
    raw = $0
    sub(/^    [[:space:]]*-[[:space:]]+/, "", raw)
    check_host(raw)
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
