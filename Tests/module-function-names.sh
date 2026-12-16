#!/usr/bin/env bash
set -euo pipefail
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null
source_root=$(cd "$(dirname "$0")/.." && pwd)
fixture=$(mktemp -d)
trap 'cd / && rm -rf -- "$fixture"' EXIT
cd "$fixture"
git init -q --template=
mkdir -p BridgeWatcher/Private .githooks scripts
cp "$source_root/.githooks/pre-commit" .githooks/
checker=scripts/Test-ModuleFunctionName.ps1
cp "$source_root/$checker" "$checker"
printf 'function Get-Outer { function Get-State {} }\n' > BridgeWatcher/Module.psm1
printf 'function Get-State {}\n' > BridgeWatcher/Private/State.ps1
git add BridgeWatcher
git -c user.name=Fixture -c user.email=user@example.com commit -qm baseline
base=$(git rev-parse HEAD)
git rm -q BridgeWatcher/Private/State.ps1
mkdir -p BridgeWatcher/Private
git show HEAD:BridgeWatcher/Private/State.ps1 > BridgeWatcher/Private/State.ps1
assert_contains() {
    local actual="$1"
    local expected="$2"
    local flat
    flat=$(printf '%s' "$actual" | sed -E 's/^[[:space:]]*\|[[:space:]]*//' | tr '\r\n' '  ' | sed -E 's/[[:space:]]+/ /g')
    [[ "$flat" == *"$expected"* ]] || { echo "$actual" >&2; exit 1; }
}
if output=$(bash .githooks/pre-commit 2>&1); then
    echo 'FAIL: staged deletion of one of two Get-State definitions was accepted' >&2; exit 1
fi
assert_contains "$output" 'Get-State: 2 -> 1'
git restore --source=HEAD --staged --worktree BridgeWatcher
check() { pwsh -NoProfile -NonInteractive -File "$checker" -BaseTree "$base" -TargetTree "$(git write-tree)"; }
printf 'function Get-Outer { function Get-state {} }\n' > BridgeWatcher/Module.psm1
git add BridgeWatcher/Module.psm1
if output=$(check 2>&1); then echo 'FAIL: case-only nested rename accepted' >&2; exit 1; fi
assert_contains "$output" 'Get-State: 2 -> 1'
printf 'function Get-Outer {}\n' > BridgeWatcher/Module.psm1
printf 'function Get-State {}\n' > BridgeWatcher/Private/Moved.ps1
git add BridgeWatcher
check
printf 'function Get-Broken {\n' >> BridgeWatcher/Module.psm1
git add BridgeWatcher/Module.psm1
if output=$(check 2>&1); then echo 'FAIL: malformed module accepted' >&2; exit 1; fi
assert_contains "$output" 'Cannot parse'
git restore --source=HEAD --staged --worktree BridgeWatcher
printf 'function Get-Fresh {}\n' > BridgeWatcher/Fresh.ps1
git add BridgeWatcher/Fresh.ps1
git -c user.name=Fixture -c user.email=user@example.com commit -qm add-function
git rm -q BridgeWatcher/Fresh.ps1
git -c user.name=Fixture -c user.email=user@example.com commit -qm remove-function
if output=$(bash "$source_root/scripts/check-module-function-history.sh" "$base" HEAD 2>&1); then
    echo 'FAIL: CI accepted a function added and removed between identical endpoints' >&2; exit 1
fi
assert_contains "$output" 'Get-Fresh: 1 -> 0'
echo 'PASS: staged deletion, duplicate count, nested rename, move, parse failure, intermediate commit'
