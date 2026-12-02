#!/usr/bin/env bash
set -euo pipefail
repo_root=$(git rev-parse --show-toplevel)
cd "$repo_root"
base=${1-}
tip=$(git rev-parse --verify --end-of-options "${2:?usage: check-module-function-history.sh <base> <tip>}^{commit}")
if [[ -z "$base" || "$base" =~ ^0+$ ]]; then
    commits=$tip
else
    base=$(git rev-parse --verify --end-of-options "${base}^{commit}")
    commits=$(git rev-list --topo-order --reverse "$base..$tip")
fi
for commit in $commits; do
    parents=$(git show -s --format=%P "$commit")
    for parent in $parents; do
        if git diff --quiet "$parent" "$commit" -- BridgeWatcher; then continue; fi
        pwsh -NoProfile -NonInteractive -File scripts/Test-ModuleFunctionName.ps1 -BaseTree "$parent" -TargetTree "$commit"
    done
done
