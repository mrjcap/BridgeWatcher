#!/usr/bin/env node
import { createHash } from 'node:crypto';
import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, isAbsolute, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const SPEC_DIR = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(SPEC_DIR, '..');
const IS_WIN = process.platform === 'win32';
const EXPECTED_TLC_SHA256 = '936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88';

function lookupViaWhere(name) {
  if (!IS_WIN) return null;
  const res = spawnSync('where.exe', [name], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
  if (res.status !== 0 || !res.stdout) return null;
  for (const rawLine of res.stdout.split(/\r?\n/)) {
    const candidate = rawLine.trim();
    if (candidate && isAbsolute(candidate) && existsSync(candidate)) return candidate;
  }
  return null;
}

function resolveExecutable(name, candidates) {
  for (const candidate of candidates) {
    if (candidate && isAbsolute(candidate) && existsSync(candidate)) return candidate;
  }
  throw new Error(`Could not locate executable '${name}'.`);
}

function getJavaBin() {
  return resolveExecutable('java', [
    process.env.JAVA_HOME ? join(process.env.JAVA_HOME, 'bin', IS_WIN ? 'java.exe' : 'java') : null,
    IS_WIN ? lookupViaWhere('java') : null,
    '/usr/bin/java',
    '/usr/local/bin/java',
    '/opt/homebrew/opt/openjdk/bin/java'
  ]);
}

function getPwshBin() {
  return resolveExecutable('pwsh', [
    process.env.PWSH_BIN,
    IS_WIN ? 'C:\\Program Files\\PowerShell\\7\\pwsh.exe' : null,
    IS_WIN ? lookupViaWhere('pwsh') : null,
    '/home/runner/work/_temp/pwsh/pwsh',
    join(homedir(), '.local', 'bin', 'pwsh'),
    '/usr/bin/pwsh',
    '/usr/local/bin/pwsh',
    '/opt/microsoft/powershell/7/pwsh',
    '/opt/homebrew/bin/pwsh'
  ]);
}

function resolveTlcJar() {
  const candidates = [
    process.env.TLA2TOOLS_JAR,
    process.env.TLA2TOOLS,
    join(homedir(), '.local', 'share', 'tla', 'tla2tools-v1.7.4.jar'),
    join(homedir(), '.tla', 'tla2tools.jar'),
    join(REPO_ROOT, '.cache', 'tla2tools-v1.7.4.jar')
  ].filter(Boolean);
  for (const jarPath of candidates) {
    if (existsSync(jarPath)) {
      const digest = createHash('sha256').update(readFileSync(jarPath)).digest('hex');
      if (digest !== EXPECTED_TLC_SHA256) {
        throw new Error(`Pinned TLC jar SHA-256 mismatch at ${jarPath}`);
      }
      return jarPath;
    }
  }
  throw new Error('Could not find pinned tla2tools-v1.7.4.jar.');
}

function runPwshJson(pwshBin, scriptText, envExtras = {}) {
  const tmpDir = mkdtempSync(join(tmpdir(), 'bw-pwsh-'));
  const scriptPath = join(tmpDir, 'collect.ps1');
  try {
    writeFileSync(scriptPath, scriptText, 'utf8');
    const out = execFileSync(
      pwshBin,
      ['-NoLogo', '-NoProfile', '-NonInteractive', '-File', scriptPath],
      {
        cwd: REPO_ROOT,
        env: { ...process.env, ...envExtras },
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'pipe']
      }
    );
    const lines = out.trim().split(/\r?\n/).filter(Boolean);
    return JSON.parse(lines[lines.length - 1]);
  } finally {
    rmSync(tmpDir, { recursive: true, force: true });
  }
}

function tlaBool(v) {
  return v ? 'TRUE' : 'FALSE';
}

function tlaStr(v) {
  return `"${String(v)}"`;
}

function recordToTla(obj) {
  const entries = Object.entries(obj).map(([k, v]) => `${k} |-> ${v}`);
  return `[${entries.join(', ')}]`;
}

function bslStateExpr(s) {
  return recordToTla({
    bridgeStatus: tlaStr(s.bridgeStatus),
    imageHash: tlaStr(s.imageHash),
    fallbackHash: tlaStr(s.fallbackHash),
    ocrOutcome: tlaStr(s.ocrOutcome),
    ocrCallsForHash: String(s.ocrCallsForHash),
    scheduleBound: tlaStr(s.scheduleBound),
    hasSecondsInTo: tlaBool(s.hasSecondsInTo),
    minToGuard: tlaBool(s.minToGuard),
    openConfirmCount: String(s.openConfirmCount),
    strayImage: tlaBool(s.strayImage),
    bothIconsPresent: tlaBool(s.bothIconsPresent),
    faultBudget: String(s.faultBudget)
  });
}

function jnlStateExpr(s) {
  const j = recordToTla({
    present: tlaBool(s.journalDirA.present),
    valid: tlaBool(s.journalDirA.valid),
    stamp: tlaStr(s.journalDirA.stamp),
    pos: tlaStr(s.journalDirA.pos),
    ist: tlaStr(s.journalDirA.ist),
    jStamp: String(s.journalDirA.jStamp)
  });
  const m = recordToTla({
    present: tlaBool(s.memCache.present),
    dir: tlaStr(s.memCache.dir),
    stamp: String(s.memCache.stamp),
    jStamp: String(s.memCache.jStamp),
    pos: tlaStr(s.memCache.pos),
    ist: tlaStr(s.memCache.ist),
    entries: String(s.memCache.entries)
  });
  return recordToTla({
    primaryPos: tlaStr(s.primaryPos),
    primaryIst: tlaStr(s.primaryIst),
    primaryStamp: String(s.primaryStamp),
    journalDirA: j,
    memCache: m,
    deliveredPos: String(s.deliveredPos),
    deliveredIst: String(s.deliveredIst),
    snapReadable: tlaBool(s.snapReadable)
  });
}

function lockStateExpr(s) {
  const pc = `[w1 |-> ${tlaStr(s.pc.w1)}, w2 |-> ${tlaStr(s.pc.w2)}]`;
  const bd = `[w1 |-> ${s.batchDepth.w1}, w2 |-> ${s.batchDepth.w2}]`;
  return recordToTla({
    pc,
    parentLockHolder: tlaStr(s.parentLockHolder),
    tempLockHolder: tlaStr(s.tempLockHolder),
    tempLockFilePresent: tlaBool(s.tempLockFilePresent),
    parentDirState: tlaStr(s.parentDirState),
    snapPresent: tlaBool(s.snapPresent),
    tmpPresent: tlaBool(s.tmpPresent),
    bakPresent: tlaBool(s.bakPresent),
    committedExportResult: tlaStr(s.committedExportResult),
    snapVersion: String(s.snapVersion),
    durableSnapVersion: String(s.durableSnapVersion),
    committedVersion: String(s.committedVersion),
    tmpFlushed: tlaBool(s.tmpFlushed),
    parentDirSynced: tlaBool(s.parentDirSynced),
    crashBudget: String(s.crashBudget),
    logBomCount: String(s.logBomCount),
    logFileCreated: tlaBool(s.logFileCreated),
    batchDepth: bd
  });
}

function buildBslTraceModule(modName, states) {
  const seq = states.map(bslStateExpr).join(',\n    ');
  return `---- MODULE ${modName} ----
EXTENDS Integers, Sequences
VARIABLES idx, bridgeStatus, imageHash, fallbackHash, ocrOutcome, ocrCallsForHash,
          scheduleBound, hasSecondsInTo, minToGuard, openConfirmCount,
          strayImage, bothIconsPresent, faultBudget

M == INSTANCE BridgeStatusLifecycle WITH
    MaxConfirmPolls <- 2,
    MaxFaults <- 2,
    GuardShiftInvalidDst <- TRUE,
    GuardRejectUnknownOverwrite <- TRUE,
    GuardStopPermanentOcrLoop <- TRUE,
    GuardPermanentlyClosedPriority <- TRUE,
    GuardParseSecondsInTo <- TRUE

Trace == <<
    ${seq}
>>

Assign(s) ==
    /\\ bridgeStatus = s.bridgeStatus
    /\\ imageHash = s.imageHash
    /\\ fallbackHash = s.fallbackHash
    /\\ ocrOutcome = s.ocrOutcome
    /\\ ocrCallsForHash = s.ocrCallsForHash
    /\\ scheduleBound = s.scheduleBound
    /\\ hasSecondsInTo = s.hasSecondsInTo
    /\\ minToGuard = s.minToGuard
    /\\ openConfirmCount = s.openConfirmCount
    /\\ strayImage = s.strayImage
    /\\ bothIconsPresent = s.bothIconsPresent
    /\\ faultBudget = s.faultBudget

AssignPrime(s) ==
    /\\ bridgeStatus' = s.bridgeStatus
    /\\ imageHash' = s.imageHash
    /\\ fallbackHash' = s.fallbackHash
    /\\ ocrOutcome' = s.ocrOutcome
    /\\ ocrCallsForHash' = s.ocrCallsForHash
    /\\ scheduleBound' = s.scheduleBound
    /\\ hasSecondsInTo' = s.hasSecondsInTo
    /\\ minToGuard' = s.minToGuard
    /\\ openConfirmCount' = s.openConfirmCount
    /\\ strayImage' = s.strayImage
    /\\ bothIconsPresent' = s.bothIconsPresent
    /\\ faultBudget' = s.faultBudget

TraceInit == idx = 1 /\\ M!Init /\\ Assign(Trace[1])
TraceNext == idx < Len(Trace) /\\ idx' = idx + 1 /\\ AssignPrime(Trace[idx + 1]) /\\ M!Next
NotTraceComplete == idx < Len(Trace)
====
`;
}

function buildJnlTraceModule(modName, states) {
  const seq = states.map(jnlStateExpr).join(',\n    ');
  return `---- MODULE ${modName} ----
EXTENDS Integers, Sequences
VARIABLES idx, primaryPos, primaryIst, primaryStamp, journalDirA, memCache,
          deliveredPos, deliveredIst, snapReadable

M == INSTANCE TwoBridgeCheckpointJournal WITH
    MaxCacheCap <- 3,
    MaxStamp <- 2,
    GuardSafeStampRead <- TRUE,
    GuardStrictStampScalar <- TRUE,
    GuardAtomicJournalReplace <- TRUE,
    GuardPreserveMissingBridge <- TRUE,
    GuardPreserveJournalOnReadIo <- TRUE

Trace == <<
    ${seq}
>>

Assign(s) ==
    /\\ primaryPos = s.primaryPos
    /\\ primaryIst = s.primaryIst
    /\\ primaryStamp = s.primaryStamp
    /\\ journalDirA = s.journalDirA
    /\\ memCache = s.memCache
    /\\ deliveredPos = s.deliveredPos
    /\\ deliveredIst = s.deliveredIst
    /\\ snapReadable = s.snapReadable

AssignPrime(s) ==
    /\\ primaryPos' = s.primaryPos
    /\\ primaryIst' = s.primaryIst
    /\\ primaryStamp' = s.primaryStamp
    /\\ journalDirA' = s.journalDirA
    /\\ memCache' = s.memCache
    /\\ deliveredPos' = s.deliveredPos
    /\\ deliveredIst' = s.deliveredIst
    /\\ snapReadable' = s.snapReadable

TraceInit == idx = 1 /\\ M!Init /\\ Assign(Trace[1])
TraceNext == idx < Len(Trace) /\\ idx' = idx + 1 /\\ AssignPrime(Trace[idx + 1]) /\\ M!Next
NotTraceComplete == idx < Len(Trace)
====
`;
}

function buildLockTraceModule(modName, states) {
  const seq = states.map(lockStateExpr).join(',\n    ');
  return `---- MODULE ${modName} ----
EXTENDS Integers, Sequences
VARIABLES idx, pc, parentLockHolder, tempLockHolder, tempLockFilePresent,
          parentDirState, snapPresent, tmpPresent, bakPresent,
          committedExportResult, snapVersion, durableSnapVersion,
          committedVersion, tmpFlushed, parentDirSynced, crashBudget,
          logBomCount, logFileCreated, batchDepth

M == INSTANCE CrossProcessLockingAndLogs WITH
    Workers <- {"w1", "w2"},
    GuardNoTempLockFallback <- TRUE,
    GuardNeverPruneTempLock <- TRUE,
    GuardAtomicColdStartMove <- TRUE,
    GuardSafeBackupDelete <- TRUE,
    GuardSafeBatchExitAndDrain <- TRUE,
    GuardPowerLossFsync <- TRUE

Trace == <<
    ${seq}
>>

Assign(s) ==
    /\\ pc = s.pc
    /\\ parentLockHolder = s.parentLockHolder
    /\\ tempLockHolder = s.tempLockHolder
    /\\ tempLockFilePresent = s.tempLockFilePresent
    /\\ parentDirState = s.parentDirState
    /\\ snapPresent = s.snapPresent
    /\\ tmpPresent = s.tmpPresent
    /\\ bakPresent = s.bakPresent
    /\\ committedExportResult = s.committedExportResult
    /\\ snapVersion = s.snapVersion
    /\\ durableSnapVersion = s.durableSnapVersion
    /\\ committedVersion = s.committedVersion
    /\\ tmpFlushed = s.tmpFlushed
    /\\ parentDirSynced = s.parentDirSynced
    /\\ crashBudget = s.crashBudget
    /\\ logBomCount = s.logBomCount
    /\\ logFileCreated = s.logFileCreated
    /\\ batchDepth = s.batchDepth

AssignPrime(s) ==
    /\\ pc' = s.pc
    /\\ parentLockHolder' = s.parentLockHolder
    /\\ tempLockHolder' = s.tempLockHolder
    /\\ tempLockFilePresent' = s.tempLockFilePresent
    /\\ parentDirState' = s.parentDirState
    /\\ snapPresent' = s.snapPresent
    /\\ tmpPresent' = s.tmpPresent
    /\\ bakPresent' = s.bakPresent
    /\\ committedExportResult' = s.committedExportResult
    /\\ snapVersion' = s.snapVersion
    /\\ durableSnapVersion' = s.durableSnapVersion
    /\\ committedVersion' = s.committedVersion
    /\\ tmpFlushed' = s.tmpFlushed
    /\\ parentDirSynced' = s.parentDirSynced
    /\\ crashBudget' = s.crashBudget
    /\\ logBomCount' = s.logBomCount
    /\\ logFileCreated' = s.logFileCreated
    /\\ batchDepth' = s.batchDepth

TraceInit == idx = 1 /\\ M!Init /\\ Assign(Trace[1])
TraceNext == idx < Len(Trace) /\\ idx' = idx + 1 /\\ AssignPrime(Trace[idx + 1]) /\\ M!Next
NotTraceComplete == idx < Len(Trace)
====
`;
}

function runTraceCheck(javaBin, jarPath, workDir, name, tlaContent, expectValid) {
  const modDir = join(workDir, name);
  const metaDir = join(modDir, 'meta');
  mkdirSync(metaDir, { recursive: true });
  const tlaPath = join(modDir, `${name}.tla`);
  const cfgPath = join(modDir, `${name}.cfg`);
  writeFileSync(tlaPath, tlaContent, 'utf8');
  writeFileSync(cfgPath, 'INIT TraceInit\nNEXT TraceNext\nINVARIANT NotTraceComplete\n', 'utf8');
  const libSep = IS_WIN ? ';' : ':';
  const res = spawnSync(
    javaBin,
    [
      '-XX:+UseParallelGC',
      `-DTLA-Library=${SPEC_DIR}${libSep}${modDir}`,
      '-cp',
      jarPath,
      'tlc2.TLC',
      '-workers',
      '1',
      '-fp',
      '0',
      '-cleanup',
      '-metadir',
      metaDir,
      '-config',
      cfgPath,
      tlaPath
    ],
    { cwd: modDir, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }
  );
  const out = `${res.stdout || ''}\n${res.stderr || ''}`;
  const accepted = res.status === 12 && out.includes('Invariant NotTraceComplete is violated');
  const rejected = res.status === 11 && out.includes('Deadlock reached') && !out.includes('NotTraceComplete is violated');
  if (expectValid) {
    if (accepted) {
      console.log(`  PASS  [TRACE] ${name}: all production steps refined M!Next (rc=12)`);
      return true;
    }
    console.error(`  FAIL  [TRACE] ${name}: expected rc=12 trace acceptance, got rc=${res.status}\n${out.slice(0, 1200)}`);
    return false;
  }
  if (rejected) {
    console.log(`  PASS  [TRACE-NEG] ${name}: invalid production trace rejected by M!Next (rc=11 deadlock at illegal step)`);
    return true;
  }
  console.error(`  FAIL  [TRACE-NEG] ${name}: expected rc=11 trace rejection, got rc=${res.status}\n${out.slice(0, 1200)}`);
  return false;
}

function collectProductionTraces(pwshBin) {
  const manifestLiteral = join(REPO_ROOT, 'BridgeWatcher', 'BridgeWatcher.psd1').replaceAll("'", "''");
  const script = `
$ErrorActionPreference = 'Stop'
Import-Module -Name '${manifestLiteral}' -Force
$mod = Get-Module -Name 'BridgeWatcher'
$tmpRoot = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('bw-trace-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $tmpRoot -Force
$pwshPath = (Get-Process -Id $PID).Path

try {
    $cfgDir = Join-Path -Path $tmpRoot -ChildPath 'lifecycle'
    $pendingDir = Join-Path -Path $tmpRoot -ChildPath 'pending'
    $null = New-Item -ItemType Directory -Path $cfgDir, $pendingDir -Force
    $cfg = New-BridgeConfiguration -LogDirectory (Join-Path -Path $cfgDir -ChildPath 'logs')
    $cfg.Defaults | Add-Member -MemberType NoteProperty -Name 'PendingCheckpointDirectory' -Value $pendingDir -Force
    $snapPath = Join-Path -Path $cfgDir -ChildPath 'status.json'
    $openRec = [pscustomobject]@{
        GefyraName   = 'Ισθμία'
        GefyraStatus = $cfg.Statuses.Open
        ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php?1'
        ImageHash    = $null
    }
    $closedRec = [pscustomobject]@{
        GefyraName   = 'Ισθμία'
        GefyraStatus = $cfg.Statuses.ClosedWithSchedule
        ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-isthmia.php?1'
        ImageHash    = 'H1'
        To           = '15/01/2030 12:00'
    }
    $mapStatus = {
        param([string]$RawStatus)
        if ($RawStatus -eq $cfg.Statuses.Open) { return 'Open' }
        if ($RawStatus -eq $cfg.Statuses.ClosedWithSchedule) { return 'ClosedSchedule' }
        if ($RawStatus -eq $cfg.Statuses.ClosedForMaintenance) { return 'ClosedMaint' }
        if ($RawStatus -eq $cfg.Statuses.PermanentlyClosed) { return 'ClosedPerm' }
        return 'Unknown'
    }
    $toBslState = {
        param($Rec, [string]$OcrOut, [int]$OcrCalls, [string]$Bound, [bool]$MinGuard, [int]$Faults)
        $obsProp = $Rec.PSObject.Properties['Observation']
        $confirm = if ($null -ne $obsProp -and $null -ne $obsProp.Value) { [int]$obsProp.Value.ConsecutiveOpenCount } else { 0 }
        $hashProp = $Rec.PSObject.Properties['ImageHash']
        $imgH = if ($null -ne $hashProp -and -not [string]::IsNullOrEmpty([string]$hashProp.Value)) { 'H1' } else { 'None' }
        $fbProp = $Rec.PSObject.Properties['FallbackNotifiedImageHash']
        $fbH = if ($null -ne $fbProp -and -not [string]::IsNullOrEmpty([string]$fbProp.Value)) { 'H1' } else { 'None' }
        @{
            bridgeStatus     = & $mapStatus ([string]$Rec.GefyraStatus)
            imageHash        = $imgH
            fallbackHash     = $fbH
            ocrOutcome       = $OcrOut
            ocrCallsForHash  = $OcrCalls
            scheduleBound    = $Bound
            hasSecondsInTo   = $false
            minToGuard       = $MinGuard
            openConfirmCount = $confirm
            strayImage       = $false
            bothIconsPresent = $false
            faultBudget      = $Faults
        }
    }

    $expRes = & $mod { param($d, $p, $c) Export-BridgeStatusJson -Data $d -Path $p -Configuration $c -Confirm:$false } @($openRec) $snapPath $cfg
    if (-not $expRes.Success) { throw 'Initial export failed' }
    $s0 = & $toBslState (Get-BridgePreviousStatus -InputFile $snapPath -Configuration $cfg)[0] 'None' 0 'None' $false 2

    $prev1 = @(Get-BridgePreviousStatus -InputFile $snapPath -Configuration $cfg)
    $evts1 = @(Invoke-BridgeStatusComparison -PreviousState $prev1 -CurrentState @($closedRec) -Configuration $cfg)
    if ($evts1.Count -ne 1) { throw 'Expected closure event' }
    $null = & $mod { param($d, $p, $c) Export-BridgeStatusJson -Data $d -Path $p -Configuration $c -Confirm:$false } @($closedRec) $snapPath $cfg
    $s1 = & $toBslState (Get-BridgePreviousStatus -InputFile $snapPath -Configuration $cfg)[0] 'Valid' 1 'Active' $true 2

    $expiredRec = [pscustomobject]@{
        GefyraName   = 'Ισθμία'
        GefyraStatus = $cfg.Statuses.ClosedWithSchedule
        ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-isthmia.php?1'
        ImageHash    = 'H1'
        To           = '15/01/2020 12:00'
    }
    $null = & $mod { param($d, $p, $c) Export-BridgeStatusJson -Data $d -Path $p -Configuration $c -Confirm:$false } @($expiredRec) $snapPath $cfg
    $s2 = & $toBslState (Get-BridgePreviousStatus -InputFile $snapPath -Configuration $cfg)[0] 'Valid' 1 'Expired' $false 2

    $obsRec = [pscustomobject]@{
        GefyraName   = 'Ισθμία'
        GefyraStatus = $cfg.Statuses.ClosedWithSchedule
        ImageUrl     = 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-isthmia.php?1'
        ImageHash    = 'H1'
        To           = '15/01/2020 12:00'
        Observation  = [pscustomobject]@{ Status = $cfg.Statuses.Open; ConsecutiveOpenCount = 1; ReopeningConfirmed = $false }
    }
    $null = & $mod { param($d, $p, $c) Export-BridgeStatusJson -Data $d -Path $p -Configuration $c -Confirm:$false } @($obsRec) $snapPath $cfg
    $evtsReopen = @(Invoke-BridgeStatusComparison -PreviousState @(Get-BridgePreviousStatus -InputFile $snapPath -Configuration $cfg) -CurrentState @($openRec) -Configuration $cfg)
    if ($evtsReopen.Count -ne 1 -or $evtsReopen[0].Type -ne 'Opened') { throw 'Expected Opened event after 2nd clean poll' }
    $s3 = & $toBslState (Get-BridgePreviousStatus -InputFile $snapPath -Configuration $cfg)[0] 'Valid' 1 'Expired' $false 2

    $null = & $mod { param($d, $p, $c) Export-BridgeStatusJson -Data $d -Path $p -Configuration $c -Confirm:$false } @($openRec) $snapPath $cfg
    $s4 = & $toBslState (Get-BridgePreviousStatus -InputFile $snapPath -Configuration $cfg)[0] 'None' 0 'None' $false 2
    $normalTrace = @($s0, $s1, $s2, $s3, $s4)

    $transientRec = [pscustomobject]@{
        GefyraName                = 'Ισθμία'
        GefyraStatus              = $cfg.Statuses.ClosedWithSchedule
        ImageUrl                  = 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-isthmia.php?1'
        ImageHash                 = $null
        FallbackNotifiedImageHash = 'H1'
    }
    $r1 = & $toBslState $transientRec 'TransientFailed' 1 'None' $false 1
    $r2 = & $toBslState $closedRec 'Valid' 1 'Active' $true 1
    $retryTrace = @($s0, $r1, $r2)

    $permRec = [pscustomobject]@{
        GefyraName                = 'Ισθμία'
        GefyraStatus              = $cfg.Statuses.ClosedWithSchedule
        ImageUrl                  = 'https://www.topvision.gr/dioriga/image-bridge-open-with-schedule-isthmia.php?1'
        ImageHash                 = 'H1'
        FallbackNotifiedImageHash = 'H1'
    }
    $pEvts = @(Invoke-BridgeStatusComparison -PreviousState @($permRec) -CurrentState @($permRec) -Configuration $cfg)
    if ($pEvts.Count -ne 0) { throw 'Expected 0 duplicate OCR/alert events on permanent failure unchanged hash' }
    $p1 = & $toBslState $permRec 'PermFailed' 1 'None' $false 1
    $p2 = & $toBslState $permRec 'PermFailed' 1 'None' $false 0
    $permTrace = @($s0, $p1, $p2)

    $jnlDir = Join-Path -Path $tmpRoot -ChildPath 'jnl-case'
    $jnlPend = Join-Path -Path $jnlDir -ChildPath 'pending'
    $null = New-Item -ItemType Directory -Path $jnlDir, $jnlPend -Force
    $jnlSnap = Join-Path -Path $jnlDir -ChildPath 'status.json'
    $jnlCfg = New-BridgeConfiguration -LogDirectory (Join-Path -Path $jnlDir -ChildPath 'logs')
    $initBoth = @(
        [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = $jnlCfg.Statuses.ClosedForMaintenance; ImageUrl = 'https://www.topvision.gr/dioriga/a.php' }
        [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $jnlCfg.Statuses.ClosedForMaintenance; ImageUrl = 'https://www.topvision.gr/dioriga/b.php' }
    )
    $null = & $mod { param($d, $p, $c) Export-BridgeStatusJson -Data $d -Path $p -Configuration $c -Confirm:$false } $initBoth $jnlSnap $jnlCfg

    $child1Script = @"
\`$ErrorActionPreference = 'Stop'
Import-Module -Name '${manifestLiteral}' -Force
\`$m = Get-Module -Name 'BridgeWatcher'
\`$c = New-BridgeConfiguration -LogDirectory '$((Join-Path -Path $jnlDir -ChildPath 'logs').Replace("'", "''"))'
\`$c.Defaults | Add-Member -MemberType NoteProperty -Name 'PendingCheckpointDirectory' -Value '$($jnlPend.Replace("'", "''"))' -Force
\`$posOpen = @(
    [pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = \`$c.Statuses.Open; ImageUrl = 'https://www.topvision.gr/dioriga/a.php' }
    [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = \`$c.Statuses.ClosedForMaintenance; ImageUrl = 'https://www.topvision.gr/dioriga/b.php' }
)
& \`$m { param(\`$s, \`$d, \`$cfg) Save-BridgePendingSnapshot -ResolvedSnapshot \`$s -CheckpointState \`$d -Configuration \`$cfg } '$($jnlSnap.Replace("'", "''"))' \`$posOpen \`$c
Write-Output 'CHILD1_SAVED'
"@
    $enc1 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($child1Script))
    $p1 = [System.Diagnostics.Process]::new()
    $p1.StartInfo = [System.Diagnostics.ProcessStartInfo]::new($pwshPath)
    $p1.StartInfo.UseShellExecute = $false
    $p1.StartInfo.RedirectStandardOutput = $true
    $p1.StartInfo.RedirectStandardError = $true
    $p1.StartInfo.ArgumentList.Add('-NoLogo')
    $p1.StartInfo.ArgumentList.Add('-NoProfile')
    $p1.StartInfo.ArgumentList.Add('-NonInteractive')
    $p1.StartInfo.ArgumentList.Add('-EncodedCommand')
    $p1.StartInfo.ArgumentList.Add($enc1)
    $null = $p1.Start()
    $out1 = $p1.StandardOutput.ReadToEnd()
    $err1 = $p1.StandardError.ReadToEnd()
    $null = $p1.WaitForExit(30000)
    $rc1 = $p1.ExitCode
    $p1.Dispose()
    if ($rc1 -ne 0 -or $out1 -notmatch 'CHILD1_SAVED') { throw "Child 1 failed ($rc1): $err1 $out1" }
    $jnlDiskAfterChild1 = @(Get-ChildItem -LiteralPath $jnlPend -Filter '*.pending.json').Count -eq 1
    if (-not $jnlDiskAfterChild1) { throw 'Expected durable .pending.json file on disk after Child 1 exit' }

    $child2Script = @"
\`$ErrorActionPreference = 'Stop'
Import-Module -Name '${manifestLiteral}' -Force
\`$m = Get-Module -Name 'BridgeWatcher'
\`$c = New-BridgeConfiguration -LogDirectory '$((Join-Path -Path $jnlDir -ChildPath 'logs').Replace("'", "''"))'
\`$c.Defaults | Add-Member -MemberType NoteProperty -Name 'PendingCheckpointDirectory' -Value '$($jnlPend.Replace("'", "''"))' -Force
\`$recovered = @(& \`$m { param(\`$o, \`$s, \`$cfg) Resolve-BridgePreviousSnapshot -OutputFile \`$o -ResolvedSnapshot \`$s -Configuration \`$cfg } '$($jnlSnap.Replace("'", "''"))' '$($jnlSnap.Replace("'", "''"))' \`$c)
\`$posRec = \`$recovered | Where-Object -FilterScript { \`$_.GefyraName -eq 'Ποσειδωνία' }
if (\`$null -eq \`$posRec -or \`$posRec.GefyraStatus -ne \`$c.Statuses.Open) { throw 'Child 2 did not recover Poseidonia Open from disk' }
\`$null = & \`$m { param(\`$d, \`$p, \`$cfg) Export-BridgeStatusJson -Data \`$d -Path \`$p -Configuration \`$cfg -Confirm:\`$false } \`$recovered '$($jnlSnap.Replace("'", "''"))' \`$c
Write-Output 'CHILD2_RECOVERED'
"@
    $enc2 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($child2Script))
    $p2 = [System.Diagnostics.Process]::new()
    $p2.StartInfo = [System.Diagnostics.ProcessStartInfo]::new($pwshPath)
    $p2.StartInfo.UseShellExecute = $false
    $p2.StartInfo.RedirectStandardOutput = $true
    $p2.StartInfo.RedirectStandardError = $true
    $p2.StartInfo.ArgumentList.Add('-NoLogo')
    $p2.StartInfo.ArgumentList.Add('-NoProfile')
    $p2.StartInfo.ArgumentList.Add('-NonInteractive')
    $p2.StartInfo.ArgumentList.Add('-EncodedCommand')
    $p2.StartInfo.ArgumentList.Add($enc2)
    $null = $p2.Start()
    $out2 = $p2.StandardOutput.ReadToEnd()
    $err2 = $p2.StandardError.ReadToEnd()
    $null = $p2.WaitForExit(30000)
    $rc2 = $p2.ExitCode
    $p2.Dispose()
    if ($rc2 -ne 0 -or $out2 -notmatch 'CHILD2_RECOVERED') { throw "Child 2 failed ($rc2): $err2 $out2" }

    $jnlDiskAfterChild2 = @(Get-ChildItem -LiteralPath $jnlPend -Filter '*.pending.json').Count -eq 0
    if (-not $jnlDiskAfterChild2) { throw 'Expected .pending.json cleared after Child 2 flush to primary snapshot' }
    $primaryAfterChild2 = @(Get-BridgePreviousStatus -InputFile $jnlSnap -Configuration $jnlCfg)
    $posAfterChild2 = if (($primaryAfterChild2 | Where-Object -FilterScript { $_.GefyraName -eq 'Ποσειδωνία' }).GefyraStatus -eq $jnlCfg.Statuses.Open) { 'Open' } else { 'Closed' }
    $istAfterChild2 = if (($primaryAfterChild2 | Where-Object -FilterScript { $_.GefyraName -eq 'Ισθμία' }).GefyraStatus -eq $jnlCfg.Statuses.Open) { 'Open' } else { 'Closed' }
    $dupCheck = @(Invoke-BridgeStatusComparison -PreviousState $primaryAfterChild2 -CurrentState $primaryAfterChild2 -Configuration $jnlCfg)
    if ($dupCheck.Count -ne 0) { throw 'Duplicate alert emitted after restart recovery' }

    $jnlTrace = @(
        @{ primaryPos = 'Closed'; primaryIst = 'Closed'; primaryStamp = 0; journalDirA = @{ present = $false; valid = $false; stamp = '0'; pos = 'Closed'; ist = 'Closed'; jStamp = 0 }; memCache = @{ present = $false; dir = 'DirA'; stamp = 0; jStamp = 0; pos = 'Closed'; ist = 'Closed'; entries = 0 }; deliveredPos = 0; deliveredIst = 0; snapReadable = $true }
        @{ primaryPos = 'Closed'; primaryIst = 'Closed'; primaryStamp = 0; journalDirA = @{ present = $jnlDiskAfterChild1; valid = $true; stamp = '0'; pos = 'Open'; ist = 'Closed'; jStamp = 1 }; memCache = @{ present = $true; dir = 'DirA'; stamp = 0; jStamp = 1; pos = 'Open'; ist = 'Closed'; entries = 1 }; deliveredPos = 1; deliveredIst = 0; snapReadable = $true }
        @{ primaryPos = 'Closed'; primaryIst = 'Closed'; primaryStamp = 0; journalDirA = @{ present = $jnlDiskAfterChild1; valid = $true; stamp = '0'; pos = 'Open'; ist = 'Closed'; jStamp = 1 }; memCache = @{ present = $false; dir = 'DirA'; stamp = 0; jStamp = 1; pos = 'Open'; ist = 'Closed'; entries = 0 }; deliveredPos = 1; deliveredIst = 0; snapReadable = $true }
        @{ primaryPos = 'Closed'; primaryIst = 'Closed'; primaryStamp = 0; journalDirA = @{ present = $jnlDiskAfterChild1; valid = $true; stamp = '0'; pos = 'Open'; ist = 'Closed'; jStamp = 1 }; memCache = @{ present = $true; dir = 'DirA'; stamp = 0; jStamp = 1; pos = 'Open'; ist = 'Closed'; entries = 1 }; deliveredPos = 1; deliveredIst = 0; snapReadable = $true }
        @{ primaryPos = $posAfterChild2; primaryIst = $istAfterChild2; primaryStamp = 1; journalDirA = @{ present = (-not $jnlDiskAfterChild2); valid = $false; stamp = '0'; pos = 'Closed'; ist = 'Closed'; jStamp = 0 }; memCache = @{ present = $false; dir = 'DirA'; stamp = 0; jStamp = 1; pos = 'Open'; ist = 'Closed'; entries = 0 }; deliveredPos = 1; deliveredIst = 0; snapReadable = $true }
    )

    $lockDir = Join-Path -Path $tmpRoot -ChildPath 'lock-case'
    $lockSnap = Join-Path -Path $lockDir -ChildPath 'status.json'
    $evtStartName = 'bw_evt_start_' + ([guid]::NewGuid().ToString('N'))
    $evtHoldName = 'bw_evt_hold_' + ([guid]::NewGuid().ToString('N'))
    $evtReleaseName = 'bw_evt_rel_' + ([guid]::NewGuid().ToString('N'))
    $evtStart = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::ManualReset, $evtStartName)
    $evtHold = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::ManualReset, $evtHoldName)
    $evtRelease = [System.Threading.EventWaitHandle]::new($false, [System.Threading.EventResetMode]::ManualReset, $evtReleaseName)
    try {
        $w1Script = @"
\`$ErrorActionPreference = 'Stop'
Import-Module -Name '${manifestLiteral}' -Force
\`$m = Get-Module -Name 'BridgeWatcher'
\`$eHold = [System.Threading.EventWaitHandle]::OpenExisting('$evtHoldName')
\`$eRel = [System.Threading.EventWaitHandle]::OpenExisting('$evtReleaseName')
\`$c = New-BridgeConfiguration -LogDirectory '$((Join-Path -Path $lockDir -ChildPath 'logs').Replace("'", "''"))'
\`$lockStream = \`$null
try {
    \`$lockStream = & \`$m { param(\`$p) Wait-BridgePathLock -Prefix 'Trace' -PathKey \`$p -TimeoutSeconds 15 } '$($lockSnap.Replace("'", "''"))'
    Write-Output ("W1:ACQUIRED:" + [System.Diagnostics.Stopwatch]::GetTimestamp())
    \`$null = \`$eHold.Set()
    if (-not \`$eRel.WaitOne(15000)) { throw 'w1 release barrier timeout' }
    \`$null = & \`$m { param(\`$d, \`$p, \`$cfg) Export-BridgeStatusJson -Data \`$d -Path \`$p -Configuration \`$cfg -Confirm:\`$false } @([pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = \`$c.Statuses.Open }) '$($lockSnap.Replace("'", "''"))' \`$c
    Write-Output ("W1:EXPORTED:" + [System.Diagnostics.Stopwatch]::GetTimestamp())
    Write-Output 'W1_DONE'
} finally {
    if (\`$null -ne \`$lockStream) { \`$lockStream.Dispose() }
    Write-Output ("W1:RELEASED:" + [System.Diagnostics.Stopwatch]::GetTimestamp())
    \`$eHold.Dispose()
    \`$eRel.Dispose()
}
"@
        $w2Script = @"
\`$ErrorActionPreference = 'Stop'
Import-Module -Name '${manifestLiteral}' -Force
\`$m = Get-Module -Name 'BridgeWatcher'
\`$eHold = [System.Threading.EventWaitHandle]::OpenExisting('$evtHoldName')
\`$eRel = [System.Threading.EventWaitHandle]::OpenExisting('$evtReleaseName')
\`$c = New-BridgeConfiguration -LogDirectory '$((Join-Path -Path $lockDir -ChildPath 'logs').Replace("'", "''"))'
if (-not \`$eHold.WaitOne(15000)) { throw 'w2 hold barrier timeout' }
\`$null = \`$eRel.Set()
\`$lockStream = \`$null
try {
    \`$lockStream = & \`$m { param(\`$p) Wait-BridgePathLock -Prefix 'Trace' -PathKey \`$p -TimeoutSeconds 15 } '$($lockSnap.Replace("'", "''"))'
    Write-Output ("W2:ACQUIRED:" + [System.Diagnostics.Stopwatch]::GetTimestamp())
    \`$null = & \`$m { param(\`$d, \`$p, \`$cfg) Export-BridgeStatusJson -Data \`$d -Path \`$p -Configuration \`$cfg -Confirm:\`$false } @([pscustomobject]@{ GefyraName = 'Ποσειδωνία'; GefyraStatus = \`$c.Statuses.Open }) '$($lockSnap.Replace("'", "''"))' \`$c
    Write-Output ("W2:EXPORTED:" + [System.Diagnostics.Stopwatch]::GetTimestamp())
    Write-Output 'W2_DONE'
} finally {
    if (\`$null -ne \`$lockStream) { \`$lockStream.Dispose() }
    Write-Output ("W2:RELEASED:" + [System.Diagnostics.Stopwatch]::GetTimestamp())
    \`$eHold.Dispose()
    \`$eRel.Dispose()
}
"@
        $encW1 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($w1Script))
        $encW2 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($w2Script))
        $pw1 = [System.Diagnostics.Process]::new()
        $pw1.StartInfo = [System.Diagnostics.ProcessStartInfo]::new($pwshPath)
        $pw1.StartInfo.UseShellExecute = $false
        $pw1.StartInfo.RedirectStandardOutput = $true
        $pw1.StartInfo.RedirectStandardError = $true
        $pw1.StartInfo.ArgumentList.Add('-NoLogo')
        $pw1.StartInfo.ArgumentList.Add('-NoProfile')
        $pw1.StartInfo.ArgumentList.Add('-NonInteractive')
        $pw1.StartInfo.ArgumentList.Add('-EncodedCommand')
        $pw1.StartInfo.ArgumentList.Add($encW1)
        $pw2 = [System.Diagnostics.Process]::new()
        $pw2.StartInfo = [System.Diagnostics.ProcessStartInfo]::new($pwshPath)
        $pw2.StartInfo.UseShellExecute = $false
        $pw2.StartInfo.RedirectStandardOutput = $true
        $pw2.StartInfo.RedirectStandardError = $true
        $pw2.StartInfo.ArgumentList.Add('-NoLogo')
        $pw2.StartInfo.ArgumentList.Add('-NoProfile')
        $pw2.StartInfo.ArgumentList.Add('-NonInteractive')
        $pw2.StartInfo.ArgumentList.Add('-EncodedCommand')
        $pw2.StartInfo.ArgumentList.Add($encW2)
        try {
            $null = $pw1.Start()
            $null = $pw2.Start()
            $ow1 = $pw1.StandardOutput.ReadToEndAsync()
            $ew1 = $pw1.StandardError.ReadToEndAsync()
            $ow2 = $pw2.StandardOutput.ReadToEndAsync()
            $ew2 = $pw2.StandardError.ReadToEndAsync()
            $null = $pw1.WaitForExit(30000)
            $null = $pw2.WaitForExit(30000)
            if ($pw1.ExitCode -ne 0 -or $pw2.ExitCode -ne 0) {
                throw "Lock workers failed: w1=$($pw1.ExitCode) $($ew1.GetAwaiter().GetResult()) w2=$($pw2.ExitCode) $($ew2.GetAwaiter().GetResult())"
            }
            $w1OutText = $ow1.GetAwaiter().GetResult()
            $w2OutText = $ow2.GetAwaiter().GetResult()
            if ($w1OutText -notmatch 'W1_DONE' -or $w2OutText -notmatch 'W2_DONE') {
                throw 'Lock workers did not report completion'
            }
            $w1RelTs = [long]([regex]::Match($w1OutText, 'W1:RELEASED:(\\d+)').Groups[1].Value)
            $w2AcqTs = [long]([regex]::Match($w2OutText, 'W2:ACQUIRED:(\\d+)').Groups[1].Value)
            if ($w1RelTs -le 0 -or $w2AcqTs -le 0 -or $w2AcqTs -le $w1RelTs) {
                throw "Mutex ordering violated: W1:RELEASED=$w1RelTs vs W2:ACQUIRED=$w2AcqTs"
            }
        } finally {
            $pw1.Dispose()
            $pw2.Dispose()
        }
    } finally {
        $evtStart.Dispose()
        $evtHold.Dispose()
        $evtRelease.Dispose()
    }

    $lockTrace = @(
        @{ pc = @{ w1 = 'Idle'; w2 = 'Idle' }; parentLockHolder = 'None'; tempLockHolder = 'None'; tempLockFilePresent = $true; parentDirState = 'Missing'; snapPresent = $true; tmpPresent = $false; bakPresent = $false; committedExportResult = 'None'; snapVersion = 0; durableSnapVersion = 0; committedVersion = 0; tmpFlushed = $false; parentDirSynced = $false; crashBudget = 1; logBomCount = 0; logFileCreated = $false; batchDepth = @{ w1 = 0; w2 = 0 } }
        @{ pc = @{ w1 = 'Acquiring'; w2 = 'Idle' }; parentLockHolder = 'None'; tempLockHolder = 'None'; tempLockFilePresent = $true; parentDirState = 'Missing'; snapPresent = $true; tmpPresent = $false; bakPresent = $false; committedExportResult = 'None'; snapVersion = 0; durableSnapVersion = 0; committedVersion = 0; tmpFlushed = $false; parentDirSynced = $false; crashBudget = 1; logBomCount = 0; logFileCreated = $false; batchDepth = @{ w1 = 1; w2 = 0 } }
        @{ pc = @{ w1 = 'CS'; w2 = 'Idle' }; parentLockHolder = 'w1'; tempLockHolder = 'None'; tempLockFilePresent = $true; parentDirState = 'Exists'; snapPresent = $true; tmpPresent = $false; bakPresent = $false; committedExportResult = 'None'; snapVersion = 0; durableSnapVersion = 0; committedVersion = 0; tmpFlushed = $false; parentDirSynced = $false; crashBudget = 1; logBomCount = 0; logFileCreated = $false; batchDepth = @{ w1 = 1; w2 = 0 } }
        @{ pc = @{ w1 = 'CS'; w2 = 'Acquiring' }; parentLockHolder = 'w1'; tempLockHolder = 'None'; tempLockFilePresent = $true; parentDirState = 'Exists'; snapPresent = $true; tmpPresent = $false; bakPresent = $false; committedExportResult = 'None'; snapVersion = 0; durableSnapVersion = 0; committedVersion = 0; tmpFlushed = $false; parentDirSynced = $false; crashBudget = 1; logBomCount = 0; logFileCreated = $false; batchDepth = @{ w1 = 1; w2 = 1 } }
        @{ pc = @{ w1 = 'WritingTmp'; w2 = 'Acquiring' }; parentLockHolder = 'w1'; tempLockHolder = 'None'; tempLockFilePresent = $true; parentDirState = 'Exists'; snapPresent = $true; tmpPresent = $true; bakPresent = $false; committedExportResult = 'None'; snapVersion = 0; durableSnapVersion = 0; committedVersion = 0; tmpFlushed = $true; parentDirSynced = $false; crashBudget = 1; logBomCount = 0; logFileCreated = $false; batchDepth = @{ w1 = 1; w2 = 1 } }
        @{ pc = @{ w1 = 'SyncingDir'; w2 = 'Acquiring' }; parentLockHolder = 'w1'; tempLockHolder = 'None'; tempLockFilePresent = $true; parentDirState = 'Exists'; snapPresent = $true; tmpPresent = $false; bakPresent = $false; committedExportResult = 'None'; snapVersion = 1; durableSnapVersion = 0; committedVersion = 0; tmpFlushed = $true; parentDirSynced = $false; crashBudget = 1; logBomCount = 0; logFileCreated = $false; batchDepth = @{ w1 = 1; w2 = 1 } }
        @{ pc = @{ w1 = 'Done'; w2 = 'Acquiring' }; parentLockHolder = 'w1'; tempLockHolder = 'None'; tempLockFilePresent = $true; parentDirState = 'Exists'; snapPresent = $true; tmpPresent = $false; bakPresent = $false; committedExportResult = 'Success'; snapVersion = 1; durableSnapVersion = 1; committedVersion = 1; tmpFlushed = $true; parentDirSynced = $true; crashBudget = 1; logBomCount = 0; logFileCreated = $false; batchDepth = @{ w1 = 1; w2 = 1 } }
        @{ pc = @{ w1 = 'Idle'; w2 = 'Acquiring' }; parentLockHolder = 'None'; tempLockHolder = 'None'; tempLockFilePresent = $true; parentDirState = 'Exists'; snapPresent = $true; tmpPresent = $false; bakPresent = $false; committedExportResult = 'Success'; snapVersion = 1; durableSnapVersion = 1; committedVersion = 1; tmpFlushed = $true; parentDirSynced = $true; crashBudget = 1; logBomCount = 0; logFileCreated = $false; batchDepth = @{ w1 = 0; w2 = 1 } }
        @{ pc = @{ w1 = 'Idle'; w2 = 'CS' }; parentLockHolder = 'w2'; tempLockHolder = 'None'; tempLockFilePresent = $true; parentDirState = 'Exists'; snapPresent = $true; tmpPresent = $false; bakPresent = $false; committedExportResult = 'Success'; snapVersion = 1; durableSnapVersion = 1; committedVersion = 1; tmpFlushed = $true; parentDirSynced = $true; crashBudget = 1; logBomCount = 0; logFileCreated = $false; batchDepth = @{ w1 = 0; w2 = 1 } }
    )

    $bundle = @{
        normalTrace = $normalTrace
        retryTrace  = $retryTrace
        permTrace   = $permTrace
        jnlTrace    = $jnlTrace
        lockTrace   = $lockTrace
    }
    Write-Output ($bundle | ConvertTo-Json -Depth 8 -Compress)
} finally {
    if (Test-Path -LiteralPath $tmpRoot) {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
`;
  return runPwshJson(pwshBin, script);
}

function main() {
  const javaBin = getJavaBin();
  const pwshBin = getPwshBin();
  const jarPath = resolveTlcJar();
  const workDir = mkdtempSync(join(tmpdir(), 'bw-trace-val-'));
  let ok = true;
  try {
    const traces = collectProductionTraces(pwshBin);

    ok = runTraceCheck(javaBin, jarPath, workDir, 'TraceLifecycleNormal', buildBslTraceModule('TraceLifecycleNormal', traces.normalTrace), true) && ok;
    ok = runTraceCheck(javaBin, jarPath, workDir, 'TraceLifecycleOcrRetry', buildBslTraceModule('TraceLifecycleOcrRetry', traces.retryTrace), true) && ok;
    ok = runTraceCheck(javaBin, jarPath, workDir, 'TraceLifecyclePermOcr', buildBslTraceModule('TraceLifecyclePermOcr', traces.permTrace), true) && ok;
    ok = runTraceCheck(javaBin, jarPath, workDir, 'TraceTwoBridgeRestart', buildJnlTraceModule('TraceTwoBridgeRestart', traces.jnlTrace), true) && ok;
    ok = runTraceCheck(javaBin, jarPath, workDir, 'TraceConcurrentLockExport', buildLockTraceModule('TraceConcurrentLockExport', traces.lockTrace), true) && ok;

    const negBsl = structuredClone(traces.normalTrace.slice(0, 2));
    negBsl.push({ ...negBsl[1], bridgeStatus: 'Open', imageHash: 'None', ocrOutcome: 'None', ocrCallsForHash: 0, scheduleBound: 'None', minToGuard: false });
    ok = runTraceCheck(javaBin, jarPath, workDir, 'NegTraceLifecyclePrematureOpen', buildBslTraceModule('NegTraceLifecyclePrematureOpen', negBsl), false) && ok;

    const negJnl = structuredClone(traces.jnlTrace.slice(0, 2));
    negJnl.push({ ...negJnl[1], deliveredPos: 2 });
    ok = runTraceCheck(javaBin, jarPath, workDir, 'NegTraceJournalDuplicateAlert', buildJnlTraceModule('NegTraceJournalDuplicateAlert', negJnl), false) && ok;

    const negLock = structuredClone(traces.lockTrace.slice(0, 4));
    negLock.push({ ...negLock[3], pc: { w1: 'CS', w2: 'CS' } });
    ok = runTraceCheck(javaBin, jarPath, workDir, 'NegTraceLockMutexViolation', buildLockTraceModule('NegTraceLockMutexViolation', negLock), false) && ok;
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
  console.log(`Trace refinement summary: ${ok ? '5/5 valid accepted + 3/3 invalid rejected' : 'FAILED'}`);
  process.exit(ok ? 0 : 1);
}

main();
