#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NEG_CONTROL=0
if [[ "${1:-}" == "--negative-control" ]]; then
  NEG_CONTROL=1
fi

if ! command -v strace >/dev/null 2>&1; then
  echo "ERROR: strace is required on Linux for crash-barrier durability verification." >&2
  exit 2
fi
if ! command -v pwsh >/dev/null 2>&1; then
  echo "ERROR: pwsh is required for crash-barrier durability verification." >&2
  exit 2
fi
if ! command -v jq >/dev/null 2>&1 && ! command -v awk >/dev/null 2>&1; then
  echo "ERROR: awk is required to inspect strace syscall ordering." >&2
  exit 2
fi

run_strace_probe() {
  local mod_dir="$1"
  local label="$2"
  local work_dir
  work_dir="$(mktemp -d)"
  trap 'rm -rf "$work_dir"' RETURN

  local trace_file="${work_dir}/durability.strace"
  local snap_dir="${work_dir}/snap"
  local pend_dir="${work_dir}/pending"
  local log_dir="${work_dir}/logs"
  mkdir -p "$snap_dir" "$pend_dir" "$log_dir"
  chmod 700 "$pend_dir"

  strace -f -y -e trace=open,openat,openat2,fsync,fdatasync,rename,renameat,renameat2 -o "$trace_file" \
    pwsh -NoLogo -NoProfile -NonInteractive -Command "
      \$ErrorActionPreference = 'Stop'
      Import-Module -Name '${mod_dir}/BridgeWatcher.psd1' -Force
      \$m = Get-Module -Name 'BridgeWatcher'
      \$cfg = New-BridgeConfiguration -LogDirectory '${log_dir}'
      \$snap = '${snap_dir}/status.json'
      \$r1 = & \$m { param(\$d, \$p, \$c) Export-BridgeStatusJson -Data \$d -Path \$p -Configuration \$c -Confirm:\$false } @([pscustomobject]@{ GefyraName = 'Isthmia'; GefyraStatus = 'Open' }) \$snap \$cfg
      if (-not \$r1.Success) { throw 'Initial export failed' }
      \$r2 = & \$m { param(\$d, \$p, \$c) Export-BridgeStatusJson -Data \$d -Path \$p -Configuration \$c -Confirm:\$false } @([pscustomobject]@{ GefyraName = 'Isthmia'; GefyraStatus = 'Closed' }) \$snap \$cfg
      if (-not \$r2.Success) { throw 'Overwrite export failed' }
      & \$m { param(\$j, \$s, \$d) Write-BridgePendingCheckpointFile -JournalPath \$j -Stamp \$s -CheckpointState \$d } '${pend_dir}/j.pending.json' 'STAMP1' @([pscustomobject]@{ GefyraName = 'Isthmia'; GefyraStatus = 'Closed' })
    " >/dev/null

  awk -v snap_dir="$snap_dir" -v pend_dir="$pend_dir" -v label="$label" '
    function check_group(dir, tag,   i, line, a, p, pid, fd, tmp_fd, dir_fd, tmp_fd_key, dir_fd_key, ren_line, tmp_fsync, dir_open, dir_fsync, tmp_sysc, dir_sysc) {
      ren_line = 0; tmp_fsync = 0; dir_open = 0; dir_fsync = 0; tmp_fd = ""; dir_fd = ""; tmp_fd_key = ""; dir_fd_key = ""; tmp_sysc = ""; dir_sysc = ""
      for (i = 1; i <= n; i++) {
        line = lines[i]
        if (ren_line == 0 && index(line, dir "/") > 0 && line ~ /(open|openat|openat2)\(/ && line ~ /\.tmp"/ && line ~ /= [0-9]+( |$)/) {
          split(line, a, "= ")
          tmp_fd = a[length(a)]; sub(/[^0-9].*/, "", tmp_fd)
          split(line, p, " "); pid = p[1]
          tmp_fd_key = pid ":" tmp_fd
        }
        if (ren_line == 0 && line ~ /(fsync|fdatasync)\(/ && line ~ /= 0$/) {
          split(line, p, " "); pid = p[1]
          if (index(line, dir "/") > 0 && line ~ /\.tmp>/ && line ~ /(fsync|fdatasync)\([0-9]+</) {
            tmp_fsync = i
            tmp_sysc = (index(line, "fdatasync(") > 0) ? "fdatasync" : "fsync"
          } else if (tmp_fd_key != "" && match(line, /(fsync|fdatasync)\([0-9]+(<|\))/)) {
            fd = substr(line, RSTART, RLENGTH)
            gsub(/[^0-9]/, "", fd)
            if ((pid ":" fd) == tmp_fd_key) {
              tmp_fsync = i
              tmp_sysc = (index(line, "fdatasync(") > 0) ? "fdatasync" : "fsync"
            }
          }
        }
        if (ren_line == 0 && index(line, dir "/") > 0 && line ~ /(rename|renameat|renameat2)\(/ && line ~ /\.tmp"/ && line ~ /= 0$/) {
          ren_line = i
        }
        if (ren_line > 0 && dir_open == 0 && index(line, "\"" dir "\"") > 0 && line ~ /(open|openat|openat2)\(/ && line ~ /O_DIRECTORY/ && line ~ /= [0-9]+( |$)/) {
          split(line, a, "= ")
          dir_fd = a[length(a)]; sub(/[^0-9].*/, "", dir_fd)
          split(line, p, " "); pid = p[1]
          dir_fd_key = pid ":" dir_fd
          dir_open = i
        }
        if (ren_line > 0 && dir_fsync == 0 && line ~ /(fsync|fdatasync)\(/ && line ~ /= 0$/) {
          split(line, p, " "); pid = p[1]
          if (index(line, "<" dir ">") > 0 && line ~ /(fsync|fdatasync)\([0-9]+</) {
            dir_fsync = i
            dir_sysc = (index(line, "fdatasync(") > 0) ? "fdatasync" : "fsync"
            if (dir_open == 0) dir_open = i
          } else if (dir_fd_key != "" && match(line, /(fsync|fdatasync)\([0-9]+(<|\))/)) {
            fd = substr(line, RSTART, RLENGTH)
            gsub(/[^0-9]/, "", fd)
            if ((pid ":" fd) == dir_fd_key) {
              dir_fsync = i
              dir_sysc = (index(line, "fdatasync(") > 0) ? "fdatasync" : "fsync"
            }
          }
        }
      }
      if (tmp_fsync == 0 || ren_line == 0 || tmp_fsync >= ren_line) {
        print "FAIL [" label "/" tag "]: MISSING_TMP_FSYNC_BEFORE_RENAME (tmp_fsync=" tmp_fsync ", rename=" ren_line ")"
        for (i = 1; i <= n; i++) {
          if (index(lines[i], dir) > 0) print "  TRACE[" i "]: " lines[i]
        }
        return 1
      }
      if (dir_open == 0 || dir_fsync == 0 || dir_open <= ren_line || dir_fsync < dir_open) {
        print "FAIL [" label "/" tag "]: MISSING_PARENT_DIR_FSYNC (rename=" ren_line ", dir_open=" dir_open ", dir_fsync=" dir_fsync ")"
        for (i = 1; i <= n; i++) {
          if (index(lines[i], dir) > 0) print "  TRACE[" i "]: " lines[i]
        }
        return 1
      }
      print "PASS [" label "/" tag "]: " tmp_sysc "(tmp)@" tmp_fsync " < rename@" ren_line " < open(dir)@" dir_open " <= " dir_sysc "(dir)@" dir_fsync
      return 0
    }
    {
      sub(/^\[pid[ ]+/, "", $0)
      sub(/\][ ]+/, " ", $0)
      n++
      lines[n] = $0
    }
    END {
      rc = 0
      if (check_group(snap_dir, "snapshot") != 0) rc = 1
      if (check_group(pend_dir, "pending-journal") != 0) rc = 1
      exit rc
    }
  ' "$trace_file"
}

if [[ "$NEG_CONTROL" -eq 1 ]]; then
  echo "=== Running strace durability negative control (parent-dir fsync removed) ==="
  neg_root="$(mktemp -d)"
  trap 'rm -rf "$neg_root"' EXIT
  cp -a "${REPO_ROOT}/BridgeWatcher" "${neg_root}/BridgeWatcher"
  awk '{ if ($0 !~ /Sync-BridgeParentDirectory -Path \$destination/) print $0 }' \
    "${REPO_ROOT}/BridgeWatcher/Private/Export-BridgeStatusJson.ps1" > "${neg_root}/BridgeWatcher/Private/Export-BridgeStatusJson.ps1"
  set +e
  neg_out="$(run_strace_probe "${neg_root}/BridgeWatcher" "negative-control" 2>&1)"
  neg_rc=$?
  set -e
  echo "$neg_out"
  if [[ "$neg_rc" -eq 0 ]] || ! printf '%s\n' "$neg_out" | grep -q 'MISSING_PARENT_DIR_FSYNC'; then
    echo "FAIL: negative control did not detect removed parent-dir fsync (rc=${neg_rc})." >&2
    exit 1
  fi
  echo "PASS [negative-control]: removing Sync-BridgeParentDirectory triggered MISSING_PARENT_DIR_FSYNC"
fi

echo "=== Running strace durability positive check (unmodified BridgeWatcher) ==="
run_strace_probe "${REPO_ROOT}/BridgeWatcher" "production"
echo "PASS: run-durability-strace.sh"
