#!/usr/bin/env node
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, isAbsolute, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const SPEC_DIR = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(SPEC_DIR, '..');
const EXPECTED_TLC_SHA256 = '936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88';

const SPECS = [
  { name: 'BridgeStatusLifecycle', tla: 'BridgeStatusLifecycle.tla', cfg: 'BridgeStatusLifecycle.cfg' },
  { name: 'TwoBridgeCheckpointJournal', tla: 'TwoBridgeCheckpointJournal.tla', cfg: 'TwoBridgeCheckpointJournal.cfg' },
  { name: 'PushoverAndOcrFailStop', tla: 'PushoverAndOcrFailStop.tla', cfg: 'PushoverAndOcrFailStop.cfg' },
  { name: 'CrossProcessLockingAndLogs', tla: 'CrossProcessLockingAndLogs.tla', cfg: 'CrossProcessLockingAndLogs.cfg' },
  { name: 'CrossProcessLockingFairness', tla: 'CrossProcessLockingAndLogs.tla', cfg: 'CrossProcessLockingFairness.cfg' },
  { name: 'DaemonAndConfigSafety', tla: 'DaemonAndConfigSafety.tla', cfg: 'DaemonAndConfigSafety.cfg' }
];

const COVERED_PATHS = [
  'BridgeWatcher/Private/ConvertFrom-BridgeOCRResult.ps1',
  'BridgeWatcher/Private/ConvertTo-BridgeTimeRange.ps1',
  'BridgeWatcher/Private/Export-BridgeStatusJson.ps1',
  'BridgeWatcher/Private/Get-BridgeHttpExceptionInfo.ps1',
  'BridgeWatcher/Private/Get-BridgeImage.ps1',
  'BridgeWatcher/Private/Get-BridgeStatusFromHtml.ps1',
  'BridgeWatcher/Private/Get-BridgeStatusObject.ps1',
  'BridgeWatcher/Private/Invoke-BridgeClosedNotification.ps1',
  'BridgeWatcher/Private/Invoke-BridgeOCRGoogleCloud.ps1',
  'BridgeWatcher/Private/Invoke-BridgeOCRRequest.ps1',
  'BridgeWatcher/Private/Invoke-BridgeOpenedNotification.ps1',
  'BridgeWatcher/Private/New-BridgeConfiguration.ps1',
  'BridgeWatcher/Private/Resolve-BridgeStateForChange.ps1',
  'BridgeWatcher/Private/Send-BridgeNotification.ps1',
  'BridgeWatcher/Private/Send-BridgePushoverRequest.ps1',
  'BridgeWatcher/Private/Write-BridgeLog.ps1',
  'BridgeWatcher/Public/Get-BridgePreviousStatus.ps1',
  'BridgeWatcher/Public/Get-BridgeStatus.ps1',
  'BridgeWatcher/Public/Get-BridgeStatusMonitor.ps1',
  'BridgeWatcher/Public/Invoke-BridgeStatusComparison.ps1',
  'BridgeWatcher/Public/Send-BridgePushover.ps1',
  'BridgeWatcher/Public/Update-BridgeStatus.ps1',
  'Docker/Dockerfile',
  'Docker/check-endpoint.sh',
  'Docker/filebeat.elasticsearch.yml',
  'Docker/filebeat.yml',
  'Docker/start-filebeat.sh',
  'run.ps1'
];

function resolveExecutable(name, candidates) {
  for (const candidate of candidates) {
    if (candidate && isAbsolute(candidate) && existsSync(candidate)) {
      return candidate;
    }
  }
  throw new Error(`Could not locate fixed executable '${name}' in expected locations.`);
}

function getJavaBin() {
  return resolveExecutable('java', [
    process.env.JAVA_HOME ? join(process.env.JAVA_HOME, 'bin', 'java') : null,
    '/usr/bin/java',
    '/usr/local/bin/java',
    '/opt/homebrew/opt/openjdk/bin/java'
  ]);
}

function getPwshBin() {
  return resolveExecutable('pwsh', [
    process.env.PWSH_BIN,
    '/home/runner/work/_temp/pwsh/pwsh',
    join(homedir(), '.local', 'bin', 'pwsh'),
    '/usr/bin/pwsh',
    '/usr/local/bin/pwsh',
    '/opt/microsoft/powershell/7/pwsh',
    '/opt/homebrew/bin/pwsh'
  ]);
}

function getBashBin() {
  return resolveExecutable('bash', [
    '/usr/bin/bash',
    '/bin/bash',
    '/usr/local/bin/bash',
    '/opt/homebrew/bin/bash'
  ]);
}

function resolveTlcJar() {
  const candidates = [
    process.env.TLA2TOOLS_JAR,
    process.env.TLA2TOOLS,
    join(homedir(), '.local', 'share', 'tla', 'tla2tools-v1.7.4.jar'),
    join(REPO_ROOT, '.cache', 'tla2tools-v1.7.4.jar')
  ].filter(Boolean);
  for (const jarPath of candidates) {
    if (existsSync(jarPath)) {
      const digest = createHash('sha256').update(readFileSync(jarPath)).digest('hex');
      if (digest !== EXPECTED_TLC_SHA256) {
        throw new Error(`Pinned TLC jar SHA-256 mismatch at ${jarPath}: got ${digest}, expected ${EXPECTED_TLC_SHA256}`);
      }
      return jarPath;
    }
  }
  throw new Error('Could not find pinned tla2tools-v1.7.4.jar. Set TLA2TOOLS_JAR or install to ~/.local/share/tla/tla2tools-v1.7.4.jar.');
}

function parseTlcCounts(out) {
  let generated = 0;
  let distinct = 0;
  let depth = 0;
  const genToken = ' states generated, ';
  const distToken = ' distinct states found';
  const depthToken = 'depth of the complete state graph search is ';

  for (const rawLine of out.split('\n')) {
    const line = rawLine.trim();
    if (line.includes(genToken) && line.includes(distToken)) {
      const genParts = line.split(genToken);
      const distPart = genParts[1].split(distToken)[0];
      generated = Number(genParts[0].replaceAll(',', ''));
      distinct = Number(distPart.replaceAll(',', ''));
    } else if (line.includes(depthToken)) {
      const depthText = line.split(depthToken)[1].replaceAll('.', '').trim();
      depth = Number(depthText);
    }
  }
  return { generated, distinct, depth };
}

function findDeadTlcActions(out) {
  const deadActions = [];
  for (const rawLine of out.split('\n')) {
    const line = rawLine.endsWith('\r') ? rawLine.slice(0, -1) : rawLine;
    if (!line.startsWith('<')) {
      continue;
    }
    const closeIdx = line.indexOf('>:');
    if (closeIdx < 0) {
      continue;
    }
    const headerParts = line.slice(1, closeIdx).split(' ').filter(Boolean);
    if (headerParts.length < 3 || headerParts[1] !== 'line') {
      continue;
    }
    const countParts = line.slice(closeIdx + 2).trim().split(':');
    if (countParts.length === 2 && Number(countParts[1]) === 0) {
      deadActions.push(headerParts[0]);
    }
  }
  return deadActions;
}

function runSingleTlcSpec(javaBin, jarPath, metaBase, specEntry) {
  const { name, tla, cfg } = specEntry;
  const tlaFile = join(SPEC_DIR, tla);
  const cfgFile = join(SPEC_DIR, cfg);
  const metaDir = join(metaBase, name);
  mkdirSync(metaDir, { recursive: true });
  try {
    const out = execFileSync(
      javaBin,
      [
        '-XX:+UseParallelGC',
        '-cp',
        jarPath,
        'tlc2.TLC',
        '-workers',
        '1',
        '-fp',
        '0',
        '-lncheck',
        'final',
        '-coverage',
        '1',
        '-cleanup',
        '-metadir',
        metaDir,
        '-config',
        cfgFile,
        tlaFile
      ],
      { cwd: REPO_ROOT, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }
    );
    const { generated, distinct, depth } = parseTlcCounts(out);
    const deadActions = findDeadTlcActions(out);
    if (deadActions.length > 0) {
      throw new Error(`Zero-hit dead TLA+ action(s) in ${name}: ${deadActions.join(', ')}`);
    }
    console.log(`  PASS  [TLC] ${name}: ${generated} states (${distinct} distinct, depth ${depth}, 0 dead actions)`);
    return true;
  } catch (err) {
    const parts = [err.message, err.stdout, err.stderr].filter(Boolean).map(String);
    console.error(`  FAIL  [TLC] ${name}`);
    console.error(parts.join('\n').slice(0, 1500));
    return false;
  }
}

function runTlc() {
  const javaBin = getJavaBin();
  const jarPath = resolveTlcJar();
  const metaBase = mkdtempSync(join(tmpdir(), 'bw-tlc-'));
  let passed = 0;
  let failed = 0;
  try {
    for (const specEntry of SPECS) {
      if (runSingleTlcSpec(javaBin, jarPath, metaBase, specEntry)) {
        passed++;
      } else {
        failed++;
      }
    }
  } finally {
    rmSync(metaBase, { recursive: true, force: true });
  }
  console.log(`TLC summary: ${passed}/${SPECS.length} specs passed.`);
  return failed === 0;
}

function readRepoFile(relPath) {
  return readFileSync(join(REPO_ROOT, relPath), 'utf8');
}

function runVerifyCode() {
  const guards = [
    {
      id: 'G01-PushoverStatus1',
      spec: 'PushoverAndOcrFailStop',
      file: 'BridgeWatcher/Private/Send-BridgePushoverRequest.ps1',
      desc: 'Validate Pushover HTTP 200 response payload has status == 1 (fail-stop on status 0 / empty / malformed)',
      test: (src) =>
        /MaximumRedirection\s*=\s*0/.test(src) &&
        /Test-BridgeHttpsUrl/.test(src) &&
        /status/i.test(src) &&
        /(Test-BridgePushoverResponse|Assert-BridgePushoverResponse|PushoverApiRejected|\$statusVal\s*-ne\s*1)/.test(src)
    },
    {
      id: 'G02-ZeroByteImageReject',
      spec: 'PushoverAndOcrFailStop',
      file: 'BridgeWatcher/Private/Get-BridgeStatusObject.ps1',
      desc: 'Reject 0-byte schedule image bodies before MD5 hashing or caching',
      test: (src) =>
        /(MaximumRedirection\s*=\s*0|-MaximumRedirection\s+0)/.test(src) &&
        /Resolve-BridgeTrustedImageUrl/.test(src) &&
        /(Length\s*-eq\s*0|Length\s*-le\s*0|Count\s*-eq\s*0)/.test(src) &&
        /InvalidDataException/.test(src)
    },
    {
      id: 'G03-VisionTopLevelError',
      spec: 'PushoverAndOcrFailStop',
      file: 'BridgeWatcher/Private/ConvertFrom-BridgeOCRResult.ps1',
      desc: 'Fail-stop on top-level Google Cloud Vision API error objects as well as per-image errors',
      test: (src) =>
        /Get-BridgeOptionalProperty\s+-InputObject\s+\$ApiResponse\s+-PropertyName\s+'error'/.test(src) &&
        /Get-BridgeOptionalProperty\s+-InputObject\s+\$responses\[0\]\s+-PropertyName\s+'error'/.test(src)
    },
    {
      id: 'G04a-PendingJournalPathIsolation',
      spec: 'TwoBridgeCheckpointJournal',
      file: 'BridgeWatcher/Public/Update-BridgeStatus.ps1',
      desc: 'Tag in-memory pending checkpoints with JournalPath and refuse cross-directory cache hits',
      test: (src) =>
        /JournalPath\s*=\s*\$[Jj]ournalPath/.test(src) &&
        /\$pendingJournalPath/.test(src)
    },
    {
      id: 'G04b-PendingCacheBoundedOnReload',
      spec: 'TwoBridgeCheckpointJournal',
      file: 'BridgeWatcher/Public/Update-BridgeStatus.ps1',
      desc: 'Enforce 16-entry PendingCheckpointBySnapshot cap on both Save and Resolve durable reload paths',
      test: (src) => {
        const matches = src.match(/PendingCheckpointBySnapshot\.Count\s*-ge\s*16/g) || [];
        return matches.length >= 2 || /Set-BridgePendingCheckpointCacheEntry/.test(src);
      }
    },
    {
      id: 'G05a-ClosedNotificationUrlSanitization',
      spec: 'BridgeStatusLifecycle',
      file: 'BridgeWatcher/Private/Invoke-BridgeClosedNotification.ps1',
      desc: 'Sanitize EntryImageUrl via Get-BridgeSanitizedDisplayUrl before diagnostic logs and warnings',
      test: (src) =>
        /Get-BridgeSanitizedDisplayUrl/.test(src) &&
        !/Write-Warning\s+-Message\s+"OCR failed for \$\(\$entryImageUrl\)/.test(src) &&
        !/Εικόνα:\s*\$entryImageUrl/.test(src) &&
        !/Εικόνα προς OCR:\s*\$entryImageUrl/.test(src)
    },
    {
      id: 'G05b-OpenedNotificationUrlSanitization',
      spec: 'BridgeStatusLifecycle',
      file: 'BridgeWatcher/Private/Invoke-BridgeOpenedNotification.ps1',
      desc: 'Sanitize EntryImageUrl via Get-BridgeSanitizedDisplayUrl in opened notification logs',
      test: (src) =>
        /Get-BridgeSanitizedDisplayUrl/.test(src) &&
        !/Εικόνα\s*:\s*\$entryImageUrl/.test(src)
    },
    {
      id: 'G06-FilebeatStrictPermsAndHttpsYaml',
      spec: 'DaemonAndConfigSafety',
      file: 'Docker/start-filebeat.sh',
      desc: 'Handle read-only non-root bind mounts (--strict.perms=false) and enforce fail-closed case-insensitive HTTPS for Elasticsearch hosts/protocol',
      test: (src) =>
        /--strict\.perms=false/.test(src) &&
        /tolower\(/.test(src) &&
        /has_schemeless_host/.test(src) &&
        /proto\s*!=\s*"https"/.test(src)
    },
    {
      id: 'G07-StrictConfigTopLevelKeys',
      spec: 'DaemonAndConfigSafety',
      file: 'BridgeWatcher/Private/New-BridgeConfiguration.ps1',
      desc: 'Reject unknown top-level keys in ConfigurationPath JSON overrides (fail-stop)',
      test: (src) =>
        /\$[Ff]ileConfig\.PSObject\.Properties/.test(src) &&
        /notin\s+@\('Urls',\s*'Defaults'\)/.test(src)
    },
    {
      id: 'G08-AtomicSnapshotAndLockIntegrity',
      spec: 'CrossProcessLockingAndLogs',
      file: 'BridgeWatcher/Private/Export-BridgeStatusJson.ps1',
      desc: 'Flush staged temp file to disk and restore backup if replace fails',
      test: (src) =>
        /\$stream\.Flush\(\$true\)/.test(src) &&
        /Failed to restore snapshot backup/.test(src)
    },
    {
      id: 'G09-OcrDstNormalization',
      spec: 'BridgeStatusLifecycle',
      file: 'BridgeWatcher/Private/ConvertFrom-BridgeOCRResult.ps1',
      desc: 'Normalize spring-forward invalid DST wall times before persisting schedule bounds',
      test: (src) =>
        /\$TimeZone\.IsInvalidTime\(\$candidate\)/.test(src) &&
        /\$zone\.IsInvalidTime\(.+\)\s*\)\s*\{\s*\$To\.AddHours\(1\)/.test(src)
    },
    {
      id: 'G10-DaemonSandboxNoMonkeyPatch',
      spec: 'DaemonAndConfigSafety',
      file: 'Tests/DaemonSandboxE2E.Tests.ps1',
      desc: 'Run unmodified run.ps1 over real TLS 1.2+ without monkey-patching URL or origin validators',
      test: (src) =>
        /Start-BridgeLoopbackHttpsServer/.test(src) &&
        /SSL_CERT_FILE/.test(src) &&
        !/function\s+script:Test-BridgeHttpsUrl/.test(src) &&
        !/function\s+script:Resolve-BridgeTrustedImageUrl/.test(src)
    },
    {
      id: 'G11-HttpCassetteNoMonkeyPatch',
      spec: 'PushoverAndOcrFailStop',
      file: 'Tests/HttpCassetteReplay.Tests.ps1',
      desc: 'Run HTTP cassette replays over real TLS 1.2+ without plaintext loopback or mocked URL validators',
      test: (src) =>
        /Start-BridgeLoopbackHttpsServer/.test(src) &&
        /SSL_CERT_FILE/.test(src) &&
        !/Start-BridgeLoopbackHttpServer/.test(src) &&
        !/CommandName\s+Test-BridgeHttpsUrl/.test(src) &&
        !/CommandName\s+Resolve-BridgeTrustedImageUrl/.test(src)
    }
  ];

  let passed = 0;
  let failed = 0;
  for (const g of guards) {
    const src = readRepoFile(g.file);
    const ok = g.test(src);
    if (ok) {
      console.log(`  PASS  [GUARD] ${g.id} (${g.spec}): ${g.desc}`);
      passed++;
    } else {
      console.error(`  FAIL  [GUARD] ${g.id} (${g.spec}) in ${g.file}: ${g.desc}`);
      failed++;
    }
  }
  console.log(`Code conformance summary: ${passed}/${guards.length} guards passed.`);
  return failed === 0;
}

function runExecToStdout(binPath, execArgs) {
  try {
    const out = execFileSync(binPath, execArgs, {
      cwd: REPO_ROOT,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe']
    });
    process.stdout.write(out);
    return true;
  } catch (err) {
    if (err.stdout) process.stdout.write(String(err.stdout));
    if (err.stderr) process.stderr.write(String(err.stderr));
    return false;
  }
}

function runReplayBug() {
  const pwshBin = getPwshBin();
  const bashBin = getBashBin();
  const pwshScript = `
$ErrorActionPreference = 'Stop'
Import-Module -Name '${join(REPO_ROOT, 'BridgeWatcher', 'BridgeWatcher.psd1').replaceAll("'", "''")}' -Force
$mod = Get-Module -Name 'BridgeWatcher'
$failures = [System.Collections.Generic.List[string]]::new()
$passes = [System.Collections.Generic.List[string]]::new()

function Assert-Replay {
    param([string]$Id, [scriptblock]$Check)
    try {
        & $Check
        $passes.Add($Id)
        Write-Output "  PASS  [REPLAY] $Id"
    } catch {
        $failures.Add("$Id : $($_.Exception.Message)")
        Write-Output "  FAIL  [REPLAY] $Id : $($_.Exception.Message)"
    }
}

Assert-Replay 'BUG-01-PushoverHttp200Status0' {
    $caughtErr = $null
    $attempts = 0
    try {
        $attempts = & $mod {
            $cfg = New-BridgeConfiguration
            $script:ReplayAttempts = 0
            function Invoke-RestMethod { param($Method,$Uri,$Body,$ConnectionTimeoutSeconds,$MaximumRedirection,$ErrorAction) $script:ReplayAttempts++; return [pscustomobject]@{ status = 0; errors = @('application token is invalid') } }
            function Write-BridgeLog { param($Stage,$Message,$Level,$Configuration,$ErrorAction) }
            $null = Send-BridgePushoverRequest -Payload @{ title = 't'; message = 'm' } -Configuration $cfg
            return $script:ReplayAttempts
        }
    } catch {
        $caughtErr = $_
        $attempts = & $mod { $script:ReplayAttempts }
    }
    if ($null -eq $caughtErr -or $caughtErr.FullyQualifiedErrorId -notlike 'PushoverSendFailure*' -or $attempts -ne 1) {
        throw "Expected PushoverSendFailure in 1 attempt on HTTP 200 status=0, got attempts=$attempts err=$caughtErr"
    }
}

Assert-Replay 'BUG-01b-PushoverHttp200NullBody' {
    $caughtErr = $null
    $attempts = 0
    try {
        $attempts = & $mod {
            $cfg = New-BridgeConfiguration
            $script:ReplayAttempts = 0
            function Invoke-RestMethod { param($Method,$Uri,$Body,$ConnectionTimeoutSeconds,$MaximumRedirection,$ErrorAction) $script:ReplayAttempts++; return $null }
            function Write-BridgeLog { param($Stage,$Message,$Level,$Configuration,$ErrorAction) }
            function Start-Sleep { param($Seconds) }
            $null = Send-BridgePushoverRequest -Payload @{ title = 't'; message = 'm' } -Configuration $cfg
            return $script:ReplayAttempts
        }
    } catch {
        $caughtErr = $_
        $attempts = & $mod { $script:ReplayAttempts }
    }
    if ($null -eq $caughtErr -or $caughtErr.FullyQualifiedErrorId -notlike 'PushoverSendFailure*' -or $attempts -ne 3) {
        throw "Expected PushoverSendFailure after 3 attempts on HTTP 200 null payload, got attempts=$attempts err=$caughtErr"
    }
}

Assert-Replay 'BUG-02-ZeroByteScheduleImage' {
    $caughtErr = $null
    $returnedBytes = $null
    try {
        $returnedBytes = & $mod {
            function Invoke-WebRequest { param($Uri,$TimeoutSec,[switch]$UseBasicParsing,$MaximumRedirection,$ErrorAction,$Method) return [pscustomobject]@{ Content = [byte[]]@() } }
            function Start-Sleep { param($Milliseconds) }
            Get-BridgeImageBuffer -Url 'https://www.topvision.gr/dioriga/schedule.php' -TimeoutSec 5
        }
    } catch {
        $caughtErr = $_
    }
    if ($null -eq $caughtErr -or $caughtErr.Exception -isnot [System.IO.InvalidDataException]) {
        throw "Expected InvalidDataException on 0-byte image body, got err='$caughtErr' len=$(@($returnedBytes).Count)"
    }
}

Assert-Replay 'BUG-03-VisionTopLevelError' {
    $caughtErr = $null
    try {
        & $mod {
            $cfg = New-BridgeConfiguration
            function Write-BridgeLog { param($Stage,$Message,$Level,$Configuration,$ErrorAction) }
            $null = ConvertFrom-BridgeOCRResult -Configuration $cfg -ApiResponse ([pscustomobject]@{ error = [pscustomobject]@{ code = 403; message = 'API key expired' } })
        }
    } catch {
        $caughtErr = $_
    }
    if ($null -eq $caughtErr -or $caughtErr.Exception.Message -notmatch 'Google Vision') {
        throw "Expected Google Vision error throw on top-level API error, got: $caughtErr"
    }
}

Assert-Replay 'BUG-04a-CrossPendingDirCacheIsolation' {
    $tmpRoot = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("bw-replay-04a-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $tmpRoot -Force
    try {
        $dirA = Join-Path -Path $tmpRoot -ChildPath 'pending-a'
        $dirB = Join-Path -Path $tmpRoot -ChildPath 'pending-b'
        $snap = Join-Path -Path $tmpRoot -ChildPath 'status.json'
        $cfgA = New-BridgeConfiguration -LogDirectory $tmpRoot
        $cfgA.Defaults.PendingCheckpointDirectory = $dirA
        $cfgB = New-BridgeConfiguration -LogDirectory $tmpRoot
        $cfgB.Defaults.PendingCheckpointDirectory = $dirB
        $leaked = & $mod {
            param($s, $cA, $cB)
            $script:PendingCheckpointBySnapshot.Clear()
            $rec = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $cA.Statuses.Open; ImageHash = $null }
            Save-BridgePendingSnapshot -ResolvedSnapshot $s -CheckpointState @($rec) -Configuration $cA
            $resolvedB = @(Resolve-BridgePreviousSnapshot -OutputFile $s -ResolvedSnapshot $s -Configuration $cB)
            Clear-BridgePendingSnapshot -ResolvedSnapshot $s -Configuration $cA
            return $resolvedB.Count
        } $snap $cfgA $cfgB
        if ($leaked -ne 0) { throw "PendingDirB leaked $leaked cached record(s) from PendingDirA" }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Assert-Replay 'BUG-04b-PendingCacheBoundOnReload' {
    $tmpRoot = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("bw-replay-04b-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $tmpRoot -Force
    try {
        $cfg = New-BridgeConfiguration -LogDirectory $tmpRoot
        $cfg.Defaults.PendingCheckpointDirectory = Join-Path -Path $tmpRoot -ChildPath 'pending'
        $count = & $mod {
            param($root, $c)
            $script:PendingCheckpointBySnapshot.Clear()
            $rec = [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $c.Statuses.Open; ImageHash = $null }
            for ($i = 1; $i -le 20; $i++) {
                $s = Join-Path -Path $root -ChildPath "snap-$i.json"
                $jp = Get-BridgePendingCheckpointPath -ResolvedSnapshot $s -Configuration $c
                Write-BridgePendingCheckpointFile -JournalPath $jp -Stamp 'MISSING' -CheckpointState @($rec)
                $null = Resolve-BridgePreviousSnapshot -OutputFile $s -ResolvedSnapshot $s -Configuration $c
            }
            $n = $script:PendingCheckpointBySnapshot.Count
            $script:PendingCheckpointBySnapshot.Clear()
            return $n
        } $tmpRoot $cfg
        if ($count -gt 16) { throw "PendingCheckpointBySnapshot grew to $count entries (> 16 cap) on durable reload" }
    } finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Assert-Replay 'BUG-05-NotificationUrlLogRedaction' {
    $leaked = & $mod {
        $cfg = New-BridgeConfiguration
        $captured = [System.Collections.Generic.List[string]]::new()
        function Write-BridgeLog { param($Stage,$Message,$Level,$Configuration) $captured.Add([string]$Message) }
        function Write-Warning { param($Message) $captured.Add([string]$Message) }
        function Send-BridgeNotification { param($Configuration,$Title,$Message,$Type,$PoUser,$PoApi,$Provider) }
        function Invoke-BridgeOCRGoogleCloud { param($ApiKey,$ImageUri,$ErrorAction,$Configuration,$DownloadedImageHash) throw 'OCR failed for https://user:TOPSECRET@www.topvision.gr/dioriga/s.php?token=LEAKED' }
        $closedEntry = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $cfg.Statuses.ClosedWithSchedule; ImageUrl = 'https://user:TOPSECRET@www.topvision.gr/dioriga/s.php?token=LEAKED#frag'; ImageHash = 'ABC' }
        $openedEntry = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $cfg.Statuses.Open; ImageUrl = 'https://user:TOPSECRET@www.topvision.gr/dioriga/open.php?token=LEAKED#frag' }
        Invoke-BridgeClosedNotification -CurrentState @($closedEntry) -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'p' -Configuration $cfg
        Invoke-BridgeOpenedNotification -CurrentState @($openedEntry) -PoUserKey 'u' -PoApiKey 'p' -Configuration $cfg
        $joined = $captured -join [Environment]::NewLine
        return ($joined -match 'TOPSECRET|LEAKED|#frag')
    }
    if ($leaked) { throw 'Notification diagnostic logs leaked URL credentials/query/fragment' }
}

Assert-Replay 'BUG-07-UnknownTopLevelConfigKey' {
    $tmpFile = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ("bw-replay-07-" + [guid]::NewGuid().ToString('N') + '.json')
    Set-Content -LiteralPath $tmpFile -Value '{"Url":{"Source":"https://staging.example.test/"}}' -Encoding utf8
    try {
        $thrown = $false
        try {
            $null = New-BridgeConfiguration -ConfigurationPath $tmpFile
        } catch {
            $thrown = $true
        }
        if (-not $thrown) { throw 'New-BridgeConfiguration silently ignored unknown top-level key "Url"' }
    } finally {
        Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
    }
}

Write-Output ("Replay summary: " + $passes.Count + "/" + ($passes.Count + $failures.Count) + " replays passed.")
if ($failures.Count -gt 0) { exit 1 }
`;

  const pwshOk = runExecToStdout(pwshBin, ['-NoLogo', '-NoProfile', '-NonInteractive', '-Command', pwshScript]);

  let filebeatOk = true;
  const tmpDir = mkdtempSync(join(tmpdir(), 'bw-replay-fb-'));
  try {
    const fbCheckScript = `
set -euo pipefail
mkdir -p "${tmpDir}/bin"
cat > "${tmpDir}/bin/filebeat" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"export config"* ]]; then
  if [[ "$*" != *"--strict.perms=false"* ]]; then
    echo "missing --strict.perms=false" >&2
    exit 1
  fi
  cat "$FB_CASE_YAML"
else
  printf 'STARTED_OK'
fi
EOF
chmod +x "${tmpDir}/bin/filebeat"

for case_name in lower-http upper-http schemeless-no-proto; do
  case "$case_name" in
    lower-http)
      printf 'output:\n  elasticsearch:\n    hosts:\n    - http://plain.example.test:9200\n' > "${tmpDir}/case.yml"
      ;;
    upper-http)
      printf 'output:\n  elasticsearch:\n    hosts:\n    - HTTP://plain.example.test:9200\n' > "${tmpDir}/case.yml"
      ;;
    schemeless-no-proto)
      printf 'output:\n  elasticsearch:\n    hosts:\n    - plain.example.test:9200\n' > "${tmpDir}/case.yml"
      ;;
  esac
  out=$(PATH="${tmpDir}/bin:$PATH" FB_CASE_YAML="${tmpDir}/case.yml" ELASTICSEARCH_PROTOCOL=https bash "${join(REPO_ROOT, 'Docker', 'start-filebeat.sh')}" 2>&1 || true)
  if [[ "$out" == *"STARTED_OK"* || "$out" == *"missing --strict.perms=false"* ]]; then
    echo "  FAIL  [REPLAY] BUG-06-FilebeatPlaintextAndPerms ($case_name): out=$out"
    exit 1
  fi
done

printf 'output:\n  elasticsearch:\n    protocol: https\n    hosts:\n    - es.example.test:9200\n' > "${tmpDir}/case.yml"
out=$(PATH="${tmpDir}/bin:$PATH" FB_CASE_YAML="${tmpDir}/case.yml" ELASTICSEARCH_PROTOCOL=https bash "${join(REPO_ROOT, 'Docker', 'start-filebeat.sh')}" 2>&1)
if [[ "$out" != "STARTED_OK" ]]; then
  echo "  FAIL  [REPLAY] BUG-06-FilebeatPlaintextAndPerms (schemeless-with-https-proto): out=$out"
  exit 1
fi
echo "  PASS  [REPLAY] BUG-06-FilebeatPlaintextAndPerms"
`;
    filebeatOk = runExecToStdout(bashBin, ['-c', fbCheckScript]);
  } finally {
    rmSync(tmpDir, { recursive: true, force: true });
  }

  return pwshOk && filebeatOk;
}

function hashRepoFile(relPath) {
  return createHash('sha256').update(readFileSync(join(REPO_ROOT, relPath))).digest('hex');
}

function buildSyncManifest() {
  const files = {};
  const sortedPaths = [...COVERED_PATHS].sort((a, b) => a.localeCompare(b));
  for (const relPath of sortedPaths) {
    files[relPath] = hashRepoFile(relPath);
  }
  return { schemaVersion: 1, files };
}

function writeSyncManifest() {
  const manifestPath = join(SPEC_DIR, 'SYNC_MANIFEST.json');
  const manifest = buildSyncManifest();
  writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`, 'utf8');
  console.log(`  PASS  [MANIFEST] Wrote spec/SYNC_MANIFEST.json (${COVERED_PATHS.length} covered production paths)`);
  return true;
}

function findManifestDrift(manifestFiles) {
  const drifted = [];
  const coveredSet = new Set(COVERED_PATHS);
  for (const relPath of COVERED_PATHS) {
    const fullPath = join(REPO_ROOT, relPath);
    if (!existsSync(fullPath)) {
      drifted.push(`${relPath} (missing on disk)`);
    } else if (!Object.hasOwn(manifestFiles, relPath)) {
      drifted.push(`${relPath} (missing from manifest)`);
    } else if (hashRepoFile(relPath) !== manifestFiles[relPath]) {
      drifted.push(`${relPath} (content hash changed)`);
    }
  }
  for (const recordedPath of Object.keys(manifestFiles)) {
    if (!coveredSet.has(recordedPath)) {
      drifted.push(`${recordedPath} (extra entry not in COVERED_PATHS)`);
    }
  }
  return drifted.sort((a, b) => a.localeCompare(b));
}

function runDrift() {
  const manifestPath = join(SPEC_DIR, 'SYNC_MANIFEST.json');
  if (!existsSync(manifestPath)) {
    console.error('  FAIL  [DRIFT] spec/SYNC_MANIFEST.json is missing.');
    return false;
  }
  let manifest;
  try {
    manifest = JSON.parse(readFileSync(manifestPath, 'utf8'));
  } catch (err) {
    console.error(`  FAIL  [DRIFT] Invalid JSON in spec/SYNC_MANIFEST.json: ${String(err.message)}`);
    return false;
  }
  if (!manifest || manifest.schemaVersion !== 1 || typeof manifest.files !== 'object' || manifest.files === null || Array.isArray(manifest.files)) {
    console.error('  FAIL  [DRIFT] Invalid schema in spec/SYNC_MANIFEST.json (expected schemaVersion=1 and files object).');
    return false;
  }
  const drifted = findManifestDrift(manifest.files);
  if (drifted.length > 0) {
    console.error('  FAIL  [DRIFT] DRIFT DETECTED in covered production paths:');
    for (const entry of drifted) {
      console.error(`        - ${entry}`);
    }
    return false;
  }
  console.log(`  PASS  [DRIFT] IN SYNC (SYNC_MANIFEST.json, ${COVERED_PATHS.length} covered production paths verified)`);
  return true;
}

const args = new Set(process.argv.slice(2));
const doWriteManifest = args.has('--write-manifest');
const runAll = !doWriteManifest && (args.size === 0 || args.has('--all'));
const doTlc = runAll || args.has('--tlc');
const doCode = runAll || args.has('--verify-code');
const doReplay = runAll || args.has('--replay-bug');
const doDrift = runAll || args.has('--drift');

let ok = true;
if (doWriteManifest) {
  console.log('=== Writing SYNC_MANIFEST.json (--write-manifest) ===');
  ok = writeSyncManifest() && ok;
}
if (doTlc) {
  console.log('=== Formal TLA+ Model Checking (TLC v1.7.4) ===');
  ok = runTlc() && ok;
}
if (doCode) {
  console.log('=== Real-Code Conformance Guards (--verify-code) ===');
  ok = runVerifyCode() && ok;
}
if (doReplay) {
  console.log('=== Counterexample Deterministic Replays (--replay-bug) ===');
  ok = runReplayBug() && ok;
}
if (doDrift) {
  console.log('=== SYNC_MANIFEST.json Drift Check (--drift) ===');
  ok = runDrift() && ok;
}

process.exit(ok ? 0 : 1);
