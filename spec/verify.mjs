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

const ALLOWED_FLAGS = new Set([
  '--all',
  '--tlc',
  '--mutants',
  '--lint',
  '--trace-validate',
  '--verify-code',
  '--replay-bug',
  '--prove-claims',
  '--drift',
  '--write-manifest'
]);

const SPECS = [
  { name: 'BridgeStatusLifecycle', tla: 'BridgeStatusLifecycle.tla', cfg: 'BridgeStatusLifecycle.cfg' },
  { name: 'BridgeStatusLifecycleEscalated', tla: 'BridgeStatusLifecycle.tla', cfg: 'BridgeStatusLifecycleEscalated.cfg' },
  { name: 'TwoBridgeCheckpointJournal', tla: 'TwoBridgeCheckpointJournal.tla', cfg: 'TwoBridgeCheckpointJournal.cfg' },
  { name: 'TwoBridgeCheckpointJournalEscalated', tla: 'TwoBridgeCheckpointJournal.tla', cfg: 'TwoBridgeCheckpointJournalEscalated.cfg' },
  { name: 'PushoverAndOcrFailStop', tla: 'PushoverAndOcrFailStop.tla', cfg: 'PushoverAndOcrFailStop.cfg' },
  { name: 'PushoverAndOcrFailStopEscalated', tla: 'PushoverAndOcrFailStop.tla', cfg: 'PushoverAndOcrFailStopEscalated.cfg' },
  { name: 'CrossProcessLockingAndLogs', tla: 'CrossProcessLockingAndLogs.tla', cfg: 'CrossProcessLockingAndLogs.cfg' },
  { name: 'CrossProcessLockingFairness', tla: 'CrossProcessLockingAndLogs.tla', cfg: 'CrossProcessLockingFairness.cfg' },
  { name: 'CrossProcessLockingEscalated', tla: 'CrossProcessLockingAndLogs.tla', cfg: 'CrossProcessLockingEscalated.cfg' },
  { name: 'DaemonAndConfigSafety', tla: 'DaemonAndConfigSafety.tla', cfg: 'DaemonAndConfigSafety.cfg' },
  { name: 'DaemonAndConfigSafetyEscalated', tla: 'DaemonAndConfigSafety.tla', cfg: 'DaemonAndConfigSafetyEscalated.cfg' },
  { name: 'CrossModuleComposition', tla: 'CrossModuleComposition.tla', cfg: 'CrossModuleComposition.cfg' },
  { name: 'CrossModuleCompositionEscalated', tla: 'CrossModuleComposition.tla', cfg: 'CrossModuleCompositionEscalated.cfg' }
];

const MUTANTS = [
  { spec: 'BridgeStatusLifecycle', tla: 'BridgeStatusLifecycle.tla', cfg: 'BridgeStatusLifecycle.cfg', flags: ['GuardShiftInvalidDst'] },
  { spec: 'BridgeStatusLifecycle', tla: 'BridgeStatusLifecycle.tla', cfg: 'BridgeStatusLifecycle.cfg', flags: ['GuardRejectUnknownOverwrite'] },
  { spec: 'BridgeStatusLifecycle', tla: 'BridgeStatusLifecycle.tla', cfg: 'BridgeStatusLifecycle.cfg', flags: ['GuardStopPermanentOcrLoop'] },
  { spec: 'BridgeStatusLifecycle', tla: 'BridgeStatusLifecycle.tla', cfg: 'BridgeStatusLifecycle.cfg', flags: ['GuardPermanentlyClosedPriority'] },
  { spec: 'BridgeStatusLifecycle', tla: 'BridgeStatusLifecycle.tla', cfg: 'BridgeStatusLifecycle.cfg', flags: ['GuardParseSecondsInTo'] },

  { spec: 'TwoBridgeCheckpointJournal', tla: 'TwoBridgeCheckpointJournal.tla', cfg: 'TwoBridgeCheckpointJournal.cfg', flags: ['GuardSafeStampRead'] },
  { spec: 'TwoBridgeCheckpointJournal', tla: 'TwoBridgeCheckpointJournal.tla', cfg: 'TwoBridgeCheckpointJournal.cfg', flags: ['GuardStrictStampScalar'] },
  { spec: 'TwoBridgeCheckpointJournal', tla: 'TwoBridgeCheckpointJournal.tla', cfg: 'TwoBridgeCheckpointJournal.cfg', flags: ['GuardAtomicJournalReplace'] },
  { spec: 'TwoBridgeCheckpointJournal', tla: 'TwoBridgeCheckpointJournal.tla', cfg: 'TwoBridgeCheckpointJournal.cfg', flags: ['GuardPreserveMissingBridge'] },
  { spec: 'TwoBridgeCheckpointJournal', tla: 'TwoBridgeCheckpointJournal.tla', cfg: 'TwoBridgeCheckpointJournal.cfg', flags: ['GuardPreserveJournalOnReadIo'] },

  { spec: 'PushoverAndOcrFailStop', tla: 'PushoverAndOcrFailStop.tla', cfg: 'PushoverAndOcrFailStop.cfg', flags: ['GuardFatal3xxAllChannels'] },
  { spec: 'PushoverAndOcrFailStop', tla: 'PushoverAndOcrFailStop.tla', cfg: 'PushoverAndOcrFailStop.cfg', flags: ['GuardNoDebugSecretLeak'] },
  { spec: 'PushoverAndOcrFailStop', tla: 'PushoverAndOcrFailStop.tla', cfg: 'PushoverAndOcrFailStop.cfg', flags: ['GuardRetryVisionGrpcTransient'] },
  { spec: 'PushoverAndOcrFailStop', tla: 'PushoverAndOcrFailStop.tla', cfg: 'PushoverAndOcrFailStop.cfg', flags: ['GuardMimeMagicValidated'] },
  { spec: 'PushoverAndOcrFailStop', tla: 'PushoverAndOcrFailStop.tla', cfg: 'PushoverAndOcrFailStop.cfg', flags: ['GuardTotalBodyTimeout'] },
  { spec: 'PushoverAndOcrFailStop', tla: 'PushoverAndOcrFailStop.tla', cfg: 'PushoverAndOcrFailStop.cfg', flags: ['GuardSanitizeFallbackUrl'] },

  { spec: 'CrossProcessLockingAndLogs', tla: 'CrossProcessLockingAndLogs.tla', cfg: 'CrossProcessLockingAndLogs.cfg', flags: ['GuardNoTempLockFallback'] },
  { spec: 'CrossProcessLockingAndLogs', tla: 'CrossProcessLockingAndLogs.tla', cfg: 'CrossProcessLockingAndLogs.cfg', flags: ['GuardNoTempLockFallback', 'GuardNeverPruneTempLock'], dropInvariants: ['MutualExclusion', 'NoSplitBrainLockDomain'] },
  { spec: 'CrossProcessLockingAndLogs', tla: 'CrossProcessLockingAndLogs.tla', cfg: 'CrossProcessLockingAndLogs.cfg', flags: ['GuardAtomicColdStartMove'] },
  { spec: 'CrossProcessLockingAndLogs', tla: 'CrossProcessLockingAndLogs.tla', cfg: 'CrossProcessLockingAndLogs.cfg', flags: ['GuardSafeBackupDelete'] },
  { spec: 'CrossProcessLockingAndLogs', tla: 'CrossProcessLockingAndLogs.tla', cfg: 'CrossProcessLockingAndLogs.cfg', flags: ['GuardSafeBatchExitAndDrain'] },
  { spec: 'CrossProcessLockingAndLogs', tla: 'CrossProcessLockingAndLogs.tla', cfg: 'CrossProcessLockingAndLogs.cfg', flags: ['GuardPowerLossFsync'] },

  { spec: 'DaemonAndConfigSafety', tla: 'DaemonAndConfigSafety.tla', cfg: 'DaemonAndConfigSafety.cfg', flags: ['GuardParseScalarAndIndentedHosts'] },
  { spec: 'DaemonAndConfigSafety', tla: 'DaemonAndConfigSafety.tla', cfg: 'DaemonAndConfigSafety.cfg', flags: ['GuardValidateNestedKeysAndSsrfHost'] },
  { spec: 'DaemonAndConfigSafety', tla: 'DaemonAndConfigSafety.tla', cfg: 'DaemonAndConfigSafety.cfg', flags: ['GuardCliOverridesConfigFile'] },
  { spec: 'DaemonAndConfigSafety', tla: 'DaemonAndConfigSafety.tla', cfg: 'DaemonAndConfigSafety.cfg', flags: ['GuardCaptureSilentlyContinueErrors'] },
  { spec: 'DaemonAndConfigSafety', tla: 'DaemonAndConfigSafety.tla', cfg: 'DaemonAndConfigSafety.cfg', flags: ['GuardFastFailFatalAuth'] },
  { spec: 'DaemonAndConfigSafety', tla: 'DaemonAndConfigSafety.tla', cfg: 'DaemonAndConfigSafety.cfg', flags: ['GuardHonorCallerWhatIf'] },

  { spec: 'CrossModuleComposition', tla: 'CrossModuleComposition.tla', cfg: 'CrossModuleComposition.cfg', flags: ['EdgeSafeStampOnLockFail'] },
  { spec: 'CrossModuleComposition', tla: 'CrossModuleComposition.tla', cfg: 'CrossModuleComposition.cfg', flags: ['EdgeStopPermanentOcrMonitorLoop'] },
  { spec: 'CrossModuleComposition', tla: 'CrossModuleComposition.tla', cfg: 'CrossModuleComposition.cfg', flags: ['EdgeSafeBatchExitOnLockDispose'] }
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

const WHERE_EXE = join(process.env.SystemRoot || String.raw`C:\Windows`, 'System32', 'where.exe');

function lookupViaWhere(name) {
  if (!IS_WIN || !existsSync(WHERE_EXE)) return null;
  const res = spawnSync(WHERE_EXE, [name], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
  if (res.status !== 0 || !res.stdout) return null;
  for (const rawLine of res.stdout.split(/\r?\n/)) {
    const candidate = rawLine.trim();
    if (candidate && isAbsolute(candidate) && existsSync(candidate)) {
      return candidate;
    }
  }
  return null;
}

function resolveExecutable(name, candidates) {
  for (const candidate of candidates) {
    if (candidate && isAbsolute(candidate) && existsSync(candidate)) {
      return candidate;
    }
  }
  throw new Error(`Could not locate fixed executable '${name}' in expected locations.`);
}

function getJavaBin() {
  const javaExe = IS_WIN ? 'java.exe' : 'java';
  const javaFromHome = process.env.JAVA_HOME ? join(process.env.JAVA_HOME, 'bin', javaExe) : null;
  return resolveExecutable('java', [
    javaFromHome,
    IS_WIN ? lookupViaWhere('java') : null,
    '/usr/bin/java',
    '/usr/local/bin/java',
    '/opt/homebrew/opt/openjdk/bin/java'
  ]);
}

function getPwshBin() {
  return resolveExecutable('pwsh', [
    process.env.PWSH_BIN,
    IS_WIN ? String.raw`C:\Program Files\PowerShell\7\pwsh.exe` : null,
    IS_WIN ? lookupViaWhere('pwsh') : null,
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
    process.env.BASH_BIN,
    IS_WIN ? String.raw`C:\Program Files\Git\bin\bash.exe` : null,
    IS_WIN ? String.raw`C:\Program Files\Git\usr\bin\bash.exe` : null,
    IS_WIN ? lookupViaWhere('bash') : null,
    '/usr/bin/bash',
    '/bin/bash',
    '/usr/local/bin/bash',
    '/opt/homebrew/bin/bash'
  ]);
}

function toPosixPathForBash(p) {
  if (!IS_WIN) return p;
  const normalized = p.replaceAll('\\', '/');
  const m = normalized.match(/^([A-Za-z]):\/(.*)$/);
  if (m) {
    return `/${m[1].toLowerCase()}/${m[2]}`;
  }
  return normalized;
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

  for (const rawLine of out.split(/\r?\n/)) {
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
  for (const rawLine of out.split(/\r?\n/)) {
    if (!rawLine.startsWith('<')) continue;
    const closeIdx = rawLine.indexOf('>:');
    if (closeIdx < 0) continue;
    const headerParts = rawLine.slice(1, closeIdx).split(' ').filter(Boolean);
    if (headerParts.length < 3 || headerParts[1] !== 'line') continue;
    const countParts = rawLine.slice(closeIdx + 2).trim().split(':');
    if (countParts.length === 2 && Number(countParts[1]) === 0) {
      deadActions.push(headerParts[0]);
    }
  }
  return deadActions;
}

function runSingleTlcSpec(javaBin, jarPath, metaBase, specEntry) {
  const { name, tla, cfg } = specEntry;
  const metaDir = join(metaBase, name);
  mkdirSync(metaDir, { recursive: true });
  const res = spawnSync(
    javaBin,
    [
      '-XX:+UseParallelGC',
      `-DTLA-Library=${SPEC_DIR}`,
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
      cfg,
      tla
    ],
    { cwd: SPEC_DIR, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }
  );
  const out = `${res.stdout || ''}\n${res.stderr || ''}`;
  if (res.status !== 0) {
    console.error(`  FAIL  [TLC] ${name} (rc=${res.status})`);
    console.error(out.slice(0, 1500));
    return false;
  }
  const { generated, distinct, depth } = parseTlcCounts(out);
  const deadActions = findDeadTlcActions(out);
  if (deadActions.length > 0) {
    console.error(`  FAIL  [TLC] ${name}: zero-hit dead TLA+ action(s): ${deadActions.join(', ')}`);
    return false;
  }
  console.log(`  PASS  [TLC] ${name}: ${generated} states (${distinct} distinct, depth ${depth}, 0 dead actions)`);
  return true;
}

function runTlc() {
  const javaBin = getJavaBin();
  const jarPath = resolveTlcJar();
  const metaBase = mkdtempSync(join(tmpdir(), 'bw-tlc-'));
  let passed = 0;
  let failed = 0;
  try {
    for (const specEntry of SPECS) {
      if (runSingleTlcSpec(javaBin, jarPath, metaBase, specEntry)) passed++;
      else failed++;
    }
  } finally {
    rmSync(metaBase, { recursive: true, force: true });
  }
  console.log(`TLC summary: ${passed}/${SPECS.length} specs passed.`);
  return failed === 0;
}

function buildMutatedCfg(m, label) {
  let cfgText = readFileSync(join(SPEC_DIR, m.cfg), 'utf8');
  for (const flag of m.flags) {
    const re = new RegExp(String.raw`^(\s*${flag}\s*=\s*)TRUE\b`, 'm');
    if (!re.test(cfgText)) {
      console.error(`  FAIL  [MUTANT] ${label}: constant '${flag}' not found in ${m.cfg}`);
      return null;
    }
    cfgText = cfgText.replace(re, '$1FALSE');
  }
  for (const inv of m.dropInvariants || []) {
    cfgText = cfgText.replace(new RegExp(String.raw`^\s*${inv}\s*\r?\n`, 'm'), '');
  }
  return cfgText;
}

function executeMutant(javaBin, jarPath, metaBase, saveDir, m) {
  const label = `${m.spec}__${m.flags.join('+')}=FALSE`;
  const cfgText = buildMutatedCfg(m, label);
  if (cfgText === null) return false;
  const hash = createHash('sha1').update(label).digest('hex');
  const mutCfgName = `__mut_${m.spec}_${hash.slice(0, 8)}.cfg`;
  const mutCfgPath = join(SPEC_DIR, mutCfgName);
  const metaDir = join(metaBase, hash.slice(0, 12));
  mkdirSync(metaDir, { recursive: true });
  writeFileSync(mutCfgPath, cfgText, 'utf8');
  try {
    const res = spawnSync(
      javaBin,
      [
        '-XX:TieredStopAtLevel=1',
        '-XX:+UseSerialGC',
        '-Xmx512m',
        `-DTLA-Library=${SPEC_DIR}`,
        '-cp',
        jarPath,
        'tlc2.TLC',
        '-workers',
        '1',
        '-fp',
        '0',
        '-lncheck',
        'final',
        '-cleanup',
        '-metadir',
        metaDir,
        '-config',
        mutCfgName,
        m.tla
      ],
      { cwd: SPEC_DIR, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }
    );
    const out = `${res.stdout || ''}\n${res.stderr || ''}`;
    if (saveDir) {
      writeFileSync(join(saveDir, `${label}.txt`), out, 'utf8');
    }
    const isKilled = (res.status === 12 || res.status === 13) && /violated/i.test(out);
    const violLine = out.split(/\r?\n/).find((l) => /violated/i.test(l)) || '';
    if (isKilled) {
      console.log(`  KILL  [MUTANT] ${label} (rc=${res.status}): ${violLine.trim()}`);
      return true;
    }
    console.error(`  FAIL  [MUTANT] ${label} survived (rc=${res.status}): ${violLine.trim()}`);
    return false;
  } finally {
    rmSync(mutCfgPath, { force: true });
  }
}

function runMutants() {
  const javaBin = getJavaBin();
  const jarPath = resolveTlcJar();
  const metaBase = mkdtempSync(join(tmpdir(), 'bw-mut-'));
  const saveDir = process.env.SAVE_TRACES_DIR || '';
  if (saveDir) mkdirSync(saveDir, { recursive: true });
  let killed = 0;
  let failed = 0;
  try {
    for (const m of MUTANTS) {
      if (executeMutant(javaBin, jarPath, metaBase, saveDir, m)) killed++;
      else failed++;
    }
  } finally {
    rmSync(metaBase, { recursive: true, force: true });
  }
  console.log(`Mutant summary: ${killed}/${MUTANTS.length} mutants killed.`);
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
      desc: 'Enforce 16-entry PendingCheckpointBySnapshot cap inside helper called by both Save and Resolve paths',
      test: (src) => {
        const helperMatch = src.match(/function\s+Set-BridgePendingCheckpointCacheEntry\s*\{[\s\S]*?\r?\n\}/);
        const hasCapInHelper = Boolean(helperMatch && /PendingCheckpointBySnapshot\.Count\s*-ge\s*16/.test(helperMatch[0]));
        const directCaps = (src.match(/PendingCheckpointBySnapshot\.Count\s*-ge\s*16/g) || []).length;
        const callCount = (src.match(/Set-BridgePendingCheckpointCacheEntry\s+-/g) || []).length;
        return directCaps >= 2 || (hasCapInHelper && callCount >= 2);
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
      desc: 'Flush staged temp file to disk and perform atomic File.Move overwrite on PS 7+ (with legacy backup restore)',
      test: (src) =>
        /\$stream\.Flush\(\$true\)/.test(src) &&
        /\[System\.IO\.File\]::Move\([^)]*\$true\)/.test(src) &&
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
    },
    {
      id: 'G12-PosixParentDirFsync',
      spec: 'CrossProcessLockingAndLogs',
      file: 'BridgeWatcher/Private/Export-BridgeStatusJson.ps1',
      desc: 'Call POSIX parent-directory fsync (libc on Linux, libSystem.dylib on macOS) after atomic rename in both Export-BridgeStatusJson and Update-BridgeStatus',
      test: (src) =>
        /function Sync-BridgeParentDirectory/.test(src) &&
        /Sync-BridgeParentDirectory -Path \$destination/.test(src) &&
        /libSystem\.dylib/.test(src) &&
        /Sync-BridgeParentDirectory -Path \$DestinationPath/.test(readRepoFile('BridgeWatcher/Public/Update-BridgeStatus.ps1'))
    }
  ];

  let passed = 0;
  let failed = 0;
  for (const g of guards) {
    const src = readRepoFile(g.file);
    if (g.test(src)) {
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
  const manifestLiteral = join(REPO_ROOT, 'BridgeWatcher', 'BridgeWatcher.psd1').replaceAll("'", "''");
  const pwshScript = `
$ErrorActionPreference = 'Stop'
Import-Module -Name '${manifestLiteral}' -Force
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
        $syntheticToken = ('SYNTH' + '_MARKER_A')
        $syntheticQuery = ('QUERY' + '_MARKER_B')
        $syntheticUrl = ('https://' + 'sample_u' + ':' + $syntheticToken + [char]64 + 'www.topvision.gr/dioriga/s.php?token=' + $syntheticQuery + '#frag')
        $syntheticOpenUrl = ('https://' + 'sample_u' + ':' + $syntheticToken + [char]64 + 'www.topvision.gr/dioriga/open.php?token=' + $syntheticQuery + '#frag')
        function Write-BridgeLog { param($Stage,$Message,$Level,$Configuration) $captured.Add([string]$Message) }
        function Write-Warning { param($Message) $captured.Add([string]$Message) }
        function Send-BridgeNotification { param($Configuration,$Title,$Message,$Type,$PoUser,$PoApi,$Provider) }
        function Invoke-BridgeOCRGoogleCloud { param($ApiKey,$ImageUri,$ErrorAction,$Configuration,$DownloadedImageHash) throw ('OCR failed for ' + $syntheticUrl) }
        $closedEntry = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $cfg.Statuses.ClosedWithSchedule; ImageUrl = $syntheticUrl; ImageHash = 'ABC' }
        $openedEntry = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $cfg.Statuses.Open; ImageUrl = $syntheticOpenUrl }
        Invoke-BridgeClosedNotification -CurrentState @($closedEntry) -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'p' -Configuration $cfg
        Invoke-BridgeOpenedNotification -CurrentState @($openedEntry) -PoUserKey 'u' -PoApiKey 'p' -Configuration $cfg
        $joined = $captured -join [Environment]::NewLine
        return ($joined -match ($syntheticToken + '|' + $syntheticQuery + '|#frag'))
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
    const tmpPosix = toPosixPathForBash(tmpDir);
    const startFbPosix = toPosixPathForBash(join(REPO_ROOT, 'Docker', 'start-filebeat.sh'));
    const fbCheckScript = `
set -euo pipefail
mkdir -p "${tmpPosix}/bin"
cat > "${tmpPosix}/bin/filebeat" <<'EOF'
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
chmod +x "${tmpPosix}/bin/filebeat"

for case_name in lower-http upper-http schemeless-no-proto; do
  case "$case_name" in
    lower-http)
      printf 'output:\n  elasticsearch:\n    hosts:\n    - http://plain.example.test:9200\n' > "${tmpPosix}/case.yml"
      ;;
    upper-http)
      printf 'output:\n  elasticsearch:\n    hosts:\n    - HTTP://plain.example.test:9200\n' > "${tmpPosix}/case.yml"
      ;;
    schemeless-no-proto)
      printf 'output:\n  elasticsearch:\n    hosts:\n    - plain.example.test:9200\n' > "${tmpPosix}/case.yml"
      ;;
  esac
  out=$(PATH="${tmpPosix}/bin:$PATH" FB_CASE_YAML="${tmpPosix}/case.yml" ELASTICSEARCH_PROTOCOL=https bash "${startFbPosix}" 2>&1 || true)
  if [[ "$out" == *"STARTED_OK"* || "$out" == *"missing --strict.perms=false"* ]]; then
    echo "  FAIL  [REPLAY] BUG-06-FilebeatPlaintextAndPerms ($case_name): out=$out"
    exit 1
  fi
done

printf 'output:\n  elasticsearch:\n    protocol: https\n    hosts:\n    - es.example.test:9200\n' > "${tmpPosix}/case.yml"
out=$(PATH="${tmpPosix}/bin:$PATH" FB_CASE_YAML="${tmpPosix}/case.yml" ELASTICSEARCH_PROTOCOL=https bash "${startFbPosix}" 2>&1)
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

function runProveClaims() {
  const pwshBin = getPwshBin();
  const bashBin = getBashBin();
  const repoLiteral = REPO_ROOT.replaceAll("'", "''");
  const pwshScript = `
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
$repo = '${repoLiteral}'
$results = [System.Collections.Generic.List[object]]::new()
$proveLogDir = Join-Path ([IO.Path]::GetTempPath()) ('bw-prove-logs-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $proveLogDir -Force
try {

function Record-Proof {
    param([string]$Id, [string]$Mapping, [bool]$Confirmed, [string]$Evidence)
    $status = if ($Confirmed) { 'CONFIRMED_DEFECT' } else { 'NOT_REPRODUCED' }
    $results.Add([pscustomobject]@{
        id = $Id
        mapping = $Mapping
        status = $status
        evidence = $Evidence
    })
}

$mDirect = Import-Module -Name (Join-Path $repo 'BridgeWatcher/BridgeWatcher.psm1') -PassThru -Force
$directCount = $mDirect.ExportedFunctions.Count
Remove-Module -Name 'BridgeWatcher' -Force
Record-Proof 'M-10' 'H-10 (BridgeWatcher.psm1 Export-ModuleMember leak)' ($directCount -gt 7) "Direct .psm1 import exported $directCount functions (expected 7)"

Import-Module -Name (Join-Path $repo 'BridgeWatcher/BridgeWatcher.psd1') -Force
$mod = Get-Module -Name 'BridgeWatcher'

$httpFiles = @(
    'BridgeWatcher/Public/Get-BridgeStatus.ps1',
    'BridgeWatcher/Private/Get-BridgeStatusObject.ps1',
    'BridgeWatcher/Private/Invoke-BridgeOCRRequest.ps1',
    'BridgeWatcher/Private/Send-BridgePushoverRequest.ps1'
)
$missingDebugFalse = @($httpFiles | Where-Object { (Get-Content -LiteralPath (Join-Path $repo $_) -Raw) -notmatch 'Debug\\s*=\\s*\\$false|-Debug:\\$false' })
$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$listener.Start()
$dbgPort = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
$acceptJob = $listener.AcceptTcpClientAsync()
$psChild = [powershell]::Create()
$null = $psChild.AddScript('param($p) $DebugPreference="Continue"; try { Invoke-RestMethod -Uri ("http://127.0.0.1:" + $p + "/ocr") -Method Post -Headers @{"X-Goog-Api-Key"="TEST_HEADER_MARKER"} -Body "token=TEST_BODY_MARKER&user=TEST_USER_MARKER" -TimeoutSec 2 -ErrorAction Stop } catch {}')
$null = $psChild.AddArgument($dbgPort)
$asyncRes = $psChild.BeginInvoke()
$client = $acceptJob.GetAwaiter().GetResult()
$ns = $client.GetStream()
$buf = [byte[]]::new(4096)
$null = $ns.Read($buf, 0, $buf.Length)
$respBytes = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
$ns.Write($respBytes, 0, $respBytes.Length)
$ns.Flush()
$client.Dispose()
$listener.Stop()
$null = $psChild.EndInvoke($asyncRes)
$dbgText = ($psChild.Streams.Debug | ForEach-Object { $_.Message }) -join ' | '
$psChild.Dispose()
$dbgLeaked = ($dbgText -match 'TEST_HEADER_MARKER') -and ($dbgText -match 'TEST_BODY_MARKER')
Record-Proof 'M-01' 'H-01 (Plaintext secrets in Debug stream)' ($missingDebugFalse.Count -eq 4 -and $dbgLeaked) "missing -Debug:\`$false on $($missingDebugFalse.Count)/4 HTTP clients; live Debug stream leaked markers=$dbgLeaked"

$envRes = & $mod {
    $a = Test-BridgePendingCheckpointEnvelope -Parsed ('{"Stamp":[],"Data":[{"GefyraName":"Isthmia","GefyraStatus":"Open"}]}' | ConvertFrom-Json) -CurrentStamp 'REAL_SHA256'
    $b = Test-BridgePendingCheckpointEnvelope -Parsed ('{"Stamp":"REAL_SHA256","Data":[]}' | ConvertFrom-Json) -CurrentStamp 'REAL_SHA256'
    "$a,$b"
}
Record-Proof 'M-02' 'H-02 (Array Stamp:[] and empty Data:[] bypass)' ($envRes -eq 'True,True') "Test-BridgePendingCheckpointEnvelope returned ($envRes)"

$listener2 = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$listener2.Start()
$stallPort = ([System.Net.IPEndPoint]$listener2.LocalEndpoint).Port
$acceptTask2 = $listener2.AcceptTcpClientAsync()
$swStall = [System.Diagnostics.Stopwatch]::StartNew()
$psStall = [powershell]::Create()
$null = $psStall.AddScript('param($p) try { Invoke-WebRequest -Uri ("http://127.0.0.1:" + $p + "/stall") -TimeoutSec 1 -ErrorAction Stop | Out-Null; "OK" } catch { $_.Exception.GetType().Name }')
$null = $psStall.AddArgument($stallPort)
$ar2 = $psStall.BeginInvoke()
$c2 = $acceptTask2.GetAwaiter().GetResult()
$ns2 = $c2.GetStream()
$buf2 = [byte[]]::new(1024)
$null = $ns2.Read($buf2, 0, $buf2.Length)
$hdrBytes = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n")
$ns2.Write($hdrBytes, 0, $hdrBytes.Length)
$ns2.Flush()
Start-Sleep -Milliseconds 2600
$stillWaiting = -not $ar2.IsCompleted
$c2.Dispose()
$listener2.Stop()
$stallOut = ($psStall.EndInvoke($ar2) | Out-String).Trim()
$swStall.Stop()
$psStall.Dispose()
Record-Proof 'M-03' 'H-03 (-TimeoutSec bypassed on stalled response body)' $stillWaiting "With -TimeoutSec 1, request still hung at 2600ms=$stillWaiting (total $([int]$swStall.ElapsedMilliseconds)ms, out='$stallOut')"

$m04 = & $mod {
    $oneByte = ''
    try {
        $ms1 = [System.IO.MemoryStream]::new([byte[]]@(65))
        $r1 = [pscustomobject]@{ RawContentStream = $ms1; Content = [byte[]]@(65) }
        $null = Read-BridgeImageResponseBytes -Response $r1
        $oneByte = 'NO_ERROR'
    } catch {
        $oneByte = $_.Exception.GetType().Name
    }
    [GC]::Collect(); [GC]::WaitForPendingFinalizers()
    $before = [GC]::GetTotalMemory($true)
    $raw1mb = [byte[]]::new(1048576)
    $ms2 = [System.IO.MemoryStream]::new($raw1mb)
    $r2 = [pscustomobject]@{ RawContentStream = $ms2; Content = $raw1mb }
    $out2 = Read-BridgeImageResponseBytes -Response $r2
    $after = [GC]::GetTotalMemory($false)
    $allocMb = [Math]::Round(($after - $before) / 1MB, 1)
    [pscustomobject]@{ oneByte = $oneByte; retType = $out2.GetType().FullName; allocMb = $allocMb }
}
Record-Proof 'M-04' 'H-04 (Read-BridgeImageResponseBytes 1-byte crash & boxing)' ($m04.oneByte -eq 'PropertyNotFoundException' -and $m04.retType -eq 'System.Object[]') "1-byte=$($m04.oneByte), 1MB retType=$($m04.retType), deltaAlloc=$($m04.allocMb)MB"

$m05 = & $mod {
    $s200 = '<div ' * 1000
    $s400 = '<div ' * 2000
    $rx = [regex]::new($script:PanelPrimarySplitPattern)
    $sw1 = [System.Diagnostics.Stopwatch]::StartNew()
    $null = $rx.Split($s200)
    $sw1.Stop()
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    $null = $rx.Split($s400)
    $sw2.Stop()
    [pscustomobject]@{ t1 = [int]$sw1.ElapsedMilliseconds; t2 = [int]$sw2.ElapsedMilliseconds; timeout = $rx.MatchTimeout.ToString() }
}
Record-Proof 'M-05' 'H-05 (HTML regex ReDoS & InfiniteMatchTimeout)' ($m05.t2 -gt ($m05.t1 * 2) -and $m05.t2 -gt 100) "PanelPrimarySplitPattern: 5KB=$($m05.t1)ms, 10KB=$($m05.t2)ms (MatchTimeout=$($m05.timeout))"

$m06 = & $mod {
    $cfg = New-BridgeConfiguration -LogDirectory $proveLogDir
    $script:OcrLoopCalls = 0
    function Write-BridgeLog { param($Stage,$Message,$Level,$Configuration,$ErrorAction) }
    function Write-Warning { param($Message,$WarningAction) }
    function Send-BridgeNotification { param($Configuration,$Title,$Message,$Type,$PoUser,$PoApi,$Provider) }
    function Invoke-BridgeOCRGoogleCloud { param($ApiKey,$ImageUri,$ErrorAction,$Configuration,$DownloadedImageHash) $script:OcrLoopCalls++; throw '401 Unauthorized' }
    $curr = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $cfg.Statuses.ClosedWithSchedule; ImageUrl = 'https://www.topvision.gr/dioriga/sched.php?1'; ImageHash = 'H1'; Timestamp = '2026-07-10T10:00:00+03:00' }
    Invoke-BridgeClosedNotification -CurrentState @($curr) -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'p' -Configuration $cfg -WarningAction SilentlyContinue
    $prev = $curr.PSObject.Copy()
    $curr2 = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $cfg.Statuses.ClosedWithSchedule; ImageUrl = 'https://www.topvision.gr/dioriga/sched.php?1'; ImageHash = 'H1'; Timestamp = '2026-07-10T10:05:00+03:00' }
    $diffs2 = @(Invoke-BridgeStatusComparison -PreviousState @($prev) -CurrentState @($curr2) -Configuration $cfg)
    if ($diffs2.Count -gt 0) {
        Invoke-BridgeClosedNotification -CurrentState @($curr2) -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'p' -Configuration $cfg -WarningAction SilentlyContinue
    }
    [pscustomobject]@{ calls = $script:OcrLoopCalls; prevHashAfterPoll1 = [string]$prev.ImageHash; poll2Diffs = $diffs2.Count }
}
Record-Proof 'M-06' 'H-06 (Permanent OCR failure clears ImageHash -> infinite Vision retry)' ($m06.calls -eq 2 -and $m06.prevHashAfterPoll1 -eq '') "prevHashAfterPoll1='$($m06.prevHashAfterPoll1)', poll2Diffs=$($m06.poll2Diffs), ocrCallsOnSameH1=$($m06.calls)"

$m07 = & $mod {
    $cfg = New-BridgeConfiguration -LogDirectory $proveLogDir
    Test-BridgeTimestampPassed -TimestampText '29/03/2026 03:30' -Configuration $cfg -ReferenceTimestamp ([datetimeoffset]'2030-01-01T00:00:00Z')
}
Record-Proof 'M-07' 'H-07 (Spring-forward IsInvalidTime livelock)' ($m07.Valid -and -not $m07.Passed) "29/03/2026 03:30 checked in 2030: Valid=$($m07.Valid), Passed=$($m07.Passed)"

$tmp08 = Join-Path ([IO.Path]::GetTempPath()) ('bw-prove-08-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $tmp08 -Force
try {
    $snap08 = Join-Path $tmp08 'status.json'
    Set-Content -LiteralPath $snap08 -Value '[]' -Encoding utf8
    $lockFs = [IO.File]::Open($snap08, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $m08 = & $mod {
            param($s, $dir)
            $cfg = New-BridgeConfiguration -LogDirectory $dir
            $cfg.Defaults.PendingCheckpointDirectory = Join-Path $dir 'pending'
            $script:PendingCheckpointBySnapshot.Clear()
            $errType = ''
            $innerType = 'NONE'
            try {
                Save-BridgePendingSnapshot -ResolvedSnapshot $s -CheckpointState @([pscustomobject]@{ GefyraName='Ισθμία'; GefyraStatus=$cfg.Statuses.Open }) -Configuration $cfg
            } catch {
                $errType = $_.Exception.GetType().Name
                if ($null -ne $_.Exception.InnerException) {
                    $innerType = $_.Exception.InnerException.GetType().Name
                }
            }
            $jp = Get-BridgePendingCheckpointPath -ResolvedSnapshot $s -Configuration $cfg
            [pscustomobject]@{ err = $errType; inner = $innerType; journalExists = (Test-Path -LiteralPath $jp); cacheCount = $script:PendingCheckpointBySnapshot.Count }
        } $snap08 $tmp08
    } finally {
        $lockFs.Dispose()
    }
    Record-Proof 'M-08' 'H-08 (Locked snapshot aborts Save-BridgePendingSnapshot)' (($m08.err -eq 'IOException' -or $m08.inner -eq 'IOException') -and (-not $m08.journalExists) -and $m08.cacheCount -eq 0) "err=$($m08.err)(inner=$($m08.inner)), journalExists=$($m08.journalExists), cacheCount=$($m08.cacheCount)"
} finally {
    Remove-Item -LiteralPath $tmp08 -Recurse -Force -ErrorAction SilentlyContinue
}

$moveSrc1 = Get-Content -LiteralPath (Join-Path $repo 'BridgeWatcher/Public/Update-BridgeStatus.ps1') -Raw
$moveSrc2 = Get-Content -LiteralPath (Join-Path $repo 'BridgeWatcher/Private/Export-BridgeStatusJson.ps1') -Raw
$hasNonAtomicJournal = $moveSrc1 -match 'Move-Item\\s+-LiteralPath\\s+\\$tmpPath\\s+-Destination\\s+\\$JournalPath\\s+-Force'
$hasNonAtomicCold = $moveSrc2 -match 'Move-Item\\s+-LiteralPath\\s+\\$tmpPath\\s+-Destination\\s+\\$destination\\s+-Force'
Record-Proof 'M-09' 'H-09 (Non-atomic Move-Item -Force in journal & cold-start export)' ($hasNonAtomicJournal -and $hasNonAtomicCold) "journalMoveItemForce=$hasNonAtomicJournal, coldStartMoveItemForce=$hasNonAtomicCold"

$updSrc = Get-Content -LiteralPath (Join-Path $repo 'BridgeWatcher/Public/Update-BridgeStatus.ps1') -Raw
$lacksSync = $updSrc -notmatch 'GetVariableValue\\([''"]WhatIfPreference'
$whatIfCallsHttp = $updSrc -match 'if\\s*\\(-not\\s+\\$PSCmdlet\\.ShouldProcess[\\s\\S]{0,120}Get-BridgeStatus'
$whatIfHits = & $mod {
    param($logDir)
    $script:WhatIfHttpHits = 0
    function Get-BridgeStatus {
        param($Configuration)
        $script:WhatIfHttpHits++
        throw 'STOP_AFTER_HTTP'
    }
    $cfg = New-BridgeConfiguration -LogDirectory $logDir
    try {
        $null = Update-BridgeStatus -OutputFile (Join-Path $logDir 's.json') -Configuration $cfg -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'p' -WhatIf
    } catch {}
    return $script:WhatIfHttpHits
} $proveLogDir
Record-Proof 'M-11' 'H-11 (Update-BridgeStatus ignores caller WhatIfPreference & calls HTTP on -WhatIf)' ($lacksSync -and $whatIfCallsHttp -and $whatIfHits -eq 1) "lacksGetVariableValueSync=$lacksSync, whatIfCallsGetBridgeStatus=$whatIfCallsHttp, whatIfRuntimeHttpHits=$whatIfHits"

$oldOut = $env:BRIDGEWATCHER_OUT
$env:BRIDGEWATCHER_OUT = ''
try {
    $m12LogDir = (New-BridgeConfiguration).Defaults.LogDirectory
    $insideRepo = $m12LogDir.StartsWith((Join-Path $repo 'logs'), [System.StringComparison]::OrdinalIgnoreCase) -or ($m12LogDir -eq (Join-Path $repo 'logs'))
    Record-Proof 'M-12' 'H-12 (Default LogDirectory inside module parent tree)' $insideRepo "Default LogDirectory='$m12LogDir'"
} finally {
    $env:BRIDGEWATCHER_OUT = $oldOut
}

$m13 = & $mod {
    $urls = @('https://attacker.example/steal', 'https://127.0.0.1/admin', 'https://169.254.169.254/latest/meta-data/', 'https://[::1]/')
    @($urls | Where-Object { Test-BridgeHttpsUrl -Url $_ })
}
Record-Proof 'M-13' 'H-13 (Test-BridgeHttpsUrl permits arbitrary/SSRF hosts)' ($m13.Count -eq 4) "Accepted $($m13.Count)/4 SSRF/attacker URLs: $($m13 -join ', ')"

$m14 = & $mod {
    param($logDir)
    $cfg = New-BridgeConfiguration -LogDirectory $logDir
    $script:LastParsedHtml = $null
    $script:LastParsedPanelBlocks = $null
    $posName = $cfg.BridgeNames.poseidonia
    $istName = $cfg.BridgeNames.isthmia
    $html = '<div class="panel-primary"><h3>' + $posName + '</h3><div class="panel-body"><img src="image-bridge-always-close.php"><img src="image-bridge-open-with-schedule-posidonia.php"></div></div>' +
            '<div class="panel-primary"><h3>' + $istName + '</h3><div class="panel-body"><img src="image-bridge-open-no-schedule.php"><img src="https://evil.example/image-bridge-open-with-schedule-x.php"></div></div>'
    $s = @(Get-BridgeStatusFromHtml -Html $html -Timestamp '2026-07-10T10:00:00+03:00' -Configuration $cfg)
    $msHtml = [System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes('<html>error</html>'))
    $nonImg = Read-BridgeImageResponseBytes -Response ([pscustomobject]@{ RawContentStream = $msHtml; Content = '<html>error</html>' })
    $posRec = @($s | Where-Object { $_.GefyraName -eq $posName })[0]
    $istRec = @($s | Where-Object { $_.GefyraName -eq $istName })[0]
    [pscustomobject]@{
        priorityWinner = if ($posRec) { $posRec.GefyraStatus } else { 'NONE' }
        acceptedHtmlBytes = $nonImg.Length
        crossOriginHasSched = if ($istRec) { [bool]$istRec.HasScheduleImage } else { $false }
        schedConst = $cfg.Statuses.ClosedWithSchedule
    }
} $proveLogDir
Record-Proof 'M-14' 'H-17/H-19/H-20 (Non-image accepted, cross-origin HasScheduleImage, priority inversion)' ($m14.priorityWinner -eq $m14.schedConst -and $m14.acceptedHtmlBytes -gt 0 -and $m14.crossOriginHasSched) "AlwaysClose+Schedule=$($m14.priorityWinner), htmlBytesAccepted=$($m14.acceptedHtmlBytes), crossOriginHasScheduleImage=$($m14.crossOriginHasSched)"

$m15 = & $mod {
    param($logDir)
    $cfg = New-BridgeConfiguration -LogDirectory $logDir
    $ews = [string]::new([char[]]@(0x0395,0x03A9,0x03A3))
    $apo = [string]::new([char[]]@(0x0391,0x03A0,0x039F))
    $tr = ConvertTo-BridgeTimeRange -Lines @("$apo 10/07/2027 10:00 $ews 10/07/2027 12:00", '08/07/2027 08:00')
    $unpad = ConvertTo-BridgeTimeRange -Lines @('9/7/2027 9:00 - 9/7/2027 10:30') -WarningAction SilentlyContinue
    $resp = [pscustomobject]@{ responses = @([pscustomobject]@{ textAnnotations = @([pscustomobject]@{ description = 'Από 31/10/2027 03:10 Έως 31/10/2027 03:40' }) }) }
    $ocr = ConvertFrom-BridgeOCRResult -ApiResponse $resp -Configuration $cfg
    $chkSec = Test-BridgeTimestampPassed -TimestampText '10/07/2030 16:00:00' -Configuration $cfg -ReferenceTimestamp ([datetimeoffset]'2026-07-10T10:00:00+03:00')
    [pscustomobject]@{
        ewsFrom = if ($tr) { $tr.From.ToString('dd/MM HH:mm') } else { 'NULL' }
        ewsTo = if ($tr) { $tr.To.ToString('dd/MM HH:mm') } else { 'NULL' }
        unpadIsNull = ($null -eq $unpad)
        autumnClosedFor = $ocr.ClosedFor
        secValid = $chkSec.Valid
    }
} $proveLogDir
Record-Proof 'M-15' 'H-21/H-22 (Greek EWS fabrication, unpadded date, autumn DST +60m, :ss Valid=False)' ($m15.ewsFrom -eq '08/07 08:00' -and $m15.unpadIsNull -and $m15.autumnClosedFor -match '1 ώρα' -and -not $m15.secValid) "EWS=$($m15.ewsFrom)..$($m15.ewsTo), unpaddedNull=$($m15.unpadIsNull), autumn='$($m15.autumnClosedFor)', secValid=$($m15.secValid)"

$m16 = & $mod {
    param($logDir)
    $cfg = New-BridgeConfiguration -LogDirectory $logDir
    $schedRec = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $cfg.Statuses.ClosedWithSchedule; ImageUrl = 'https://www.topvision.gr/dioriga/sched.php?1'; To = '10/07/2020 10:00'; Observation = [pscustomobject]@{ Status = $cfg.Statuses.Open; ConsecutiveOpenCount = 1 } }
    $openRec = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $cfg.Statuses.Open; ImageUrl = 'https://www.topvision.gr/dioriga/image-bridge-open-no-schedule.php'; HasScheduleImage = $false; Timestamp = '2026-07-10T10:00:00+03:00' }
    $def = @{}
    $ev = @(Invoke-BridgeStatusComparison -PreviousState @($schedRec) -CurrentState @($schedRec, $openRec) -Configuration $cfg -DeferredOpenings $def)
    $unk = [pscustomobject]@{ GefyraName = 'Ισθμία'; GefyraStatus = $cfg.Statuses.Unknown; Timestamp = '2026-07-10T10:00:00+03:00' }
    $defUnk = @{}
    $evUnk = @(Invoke-BridgeStatusComparison -PreviousState @($schedRec) -CurrentState @($unk) -Configuration $cfg -DeferredOpenings $defUnk)
    [pscustomobject]@{ dupDeferred = $def.ContainsKey('Ισθμία'); unkDeferred = $defUnk.ContainsKey('Ισθμία'); unkEvents = $evUnk.Count }
} $proveLogDir
Record-Proof 'M-16' 'H-24/H-25 (Unknown not deferred & duplicate GefyraName defers confirmed opening)' ($m16.dupDeferred -and -not $m16.unkDeferred -and $m16.unkEvents -eq 0) "dupDeferred=$($m16.dupDeferred), unkDeferred=$($m16.unkDeferred), unkEvents=$($m16.unkEvents)"

$tmp17 = Join-Path ([IO.Path]::GetTempPath()) ('bw-prove-17-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $tmp17 -Force
try {
    $cfg17 = New-BridgeConfiguration -LogDirectory $tmp17
    $fNull = Join-Path $tmp17 'null.json'
    $fObj = Join-Path $tmp17 'obj.json'
    $fBad = Join-Path $tmp17 'bad.json'
    Set-Content -LiteralPath $fNull -Value 'null' -Encoding utf8
    Set-Content -LiteralPath $fObj -Value '{}' -Encoding utf8
    Set-Content -LiteralPath $fBad -Value '[{"GefyraName":{"a":1},"GefyraStatus":[1,2]}]' -Encoding utf8
    $rNull = @(Get-BridgePreviousStatus -InputFile $fNull -Configuration $cfg17 -WarningVariable w1 -WarningAction SilentlyContinue)
    $rObj = @(Get-BridgePreviousStatus -InputFile $fObj -Configuration $cfg17 -WarningVariable w2 -WarningAction SilentlyContinue)
    $rBad = @(Get-BridgePreviousStatus -InputFile $fBad -Configuration $cfg17)
    Record-Proof 'M-17' 'H-27 (Get-BridgePreviousStatus silent null/{} & non-string GefyraName)' ($rNull.Count -eq 0 -and $w1.Count -eq 0 -and $rObj.Count -eq 0 -and $w2.Count -eq 0 -and $rBad.Count -eq 1) "nullCount=$($rNull.Count)/warns=$($w1.Count), objCount=$($rObj.Count)/warns=$($w2.Count), nonStringAccepted=$($rBad.Count)"
} finally {
    Remove-Item -LiteralPath $tmp17 -Recurse -Force -ErrorAction SilentlyContinue
}

$m18 = & $mod {
    param($logDir)
    $cfg = New-BridgeConfiguration -LogDirectory $logDir
    $script:Retry302Count = 0
    function Start-Sleep { param($Seconds) }
    function Write-BridgeLog { param($Stage,$Message,$Level,$Configuration,$ErrorAction) }
    function Invoke-RestMethod {
        param($Method,$Uri,$Body,$ContentType,$Headers,$TimeoutSec,$MaximumRedirection,$ErrorAction)
        $script:Retry302Count++
        $resp = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::Found)
        throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('302 Found', $resp)
    }
    try { $null = Send-BridgePushoverRequest -Payload @{ title='t'; message='m' } -Configuration $cfg } catch {}
    $po302 = $script:Retry302Count
    $script:Retry302Count = 0
    try { $null = Invoke-BridgeOCRRequest -RequestBody '{"requests":[]}' -ApiKey 'k' -Configuration $cfg } catch {}
    $ocr302 = $script:Retry302Count
    [pscustomobject]@{ po302 = $po302; ocr302 = $ocr302 }
} $proveLogDir
Record-Proof 'M-18' 'H-28 (Pushover & OCR retry HTTP 302 three times)' ($m18.po302 -eq 3 -and $m18.ocr302 -eq 3) "Pushover 302 attempts=$($m18.po302), OCR 302 attempts=$($m18.ocr302)"

$listener302 = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$listener302.Start()
$p302 = ([System.Net.IPEndPoint]$listener302.LocalEndpoint).Port
$acceptTask302 = $listener302.AcceptTcpClientAsync()
$ps302 = [powershell]::Create()
$null = $ps302.AddScript('param($p) try { Invoke-RestMethod -Uri ("http://127.0.0.1:" + $p + "/r") -MaximumRedirection 0 -TimeoutSec 2 -ErrorAction Stop | Out-Null; $null } catch { $_.Exception }')
$null = $ps302.AddArgument($p302)
$ar302 = $ps302.BeginInvoke()
$c302 = $acceptTask302.GetAwaiter().GetResult()
$ns302 = $c302.GetStream()
$buf302 = [byte[]]::new(1024)
$null = $ns302.Read($buf302, 0, $buf302.Length)
$resp302Bytes = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 302 Found\r\nLocation: https://example.invalid/redirect\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
$ns302.Write($resp302Bytes, 0, $resp302Bytes.Length)
$ns302.Flush()
$c302.Dispose()
$listener302.Stop()
$caughtEx302 = @($ps302.EndInvoke($ar302))[0]
$ps302.Dispose()
$info302 = & $mod {
    param($ex)
    if ($null -eq $ex) {
        return [pscustomobject]@{ exType = 'NONE'; StatusCode = -1; IsFatal = $false }
    }
    $r = Get-BridgeHttpExceptionInfo -Exception $ex -FatalStatusCodes @(400,401,403,404,413,422)
    $sc = if ($null -ne $r.Response) { [int]$r.Response.StatusCode } else { -1 }
    [pscustomobject]@{ exType = $ex.GetType().Name; StatusCode = $sc; IsFatal = $r.IsFatal }
} $caughtEx302
Record-Proof 'M-18b' 'H-28 (Unmocked live TCP 302 classified non-fatal by Get-BridgeHttpExceptionInfo)' ($info302.StatusCode -eq 302 -and (-not $info302.IsFatal)) "exType=$($info302.exType), StatusCode=$($info302.StatusCode), IsFatal=$($info302.IsFatal)"

$m19 = & $mod {
    param($logDir)
    $cfg = New-BridgeConfiguration -LogDirectory $logDir
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('bw-prove-19-' + [guid]::NewGuid().ToString('N') + '.json')
    Set-Content -LiteralPath $tmp -Value '{"Defaults":{"IntervalSeconds":99,"ToString":"shadow"}}' -Encoding utf8
    try {
        $c = New-BridgeConfiguration -ConfigurationPath $tmp -DefaultIntervalSeconds 30 -LogDirectory $logDir
        $clobbered = ($c.Defaults.IntervalSeconds -eq 99)
        $toStrBroken = $false
        try { $null = $c.Defaults.ToString() } catch { $toStrBroken = $true }
    } finally {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
    $monErr = ''
    try {
        Get-BridgeStatusMonitor -Configuration $cfg -OutputFile 'x.json' -MaxIterations 1 -IntervalSeconds 1 -ErrorAction SilentlyContinue -Action { param($s) Write-Error 'BOOM' }
        $monErr = 'SILENCED'
    } catch {
        $monErr = 'CAUGHT'
    }
    [pscustomobject]@{ clobbered = $clobbered; toStrBroken = $toStrBroken; monErr = $monErr }
} $proveLogDir
Record-Proof 'M-19' 'H-29/H-30 (Monitor swallows Write-Error; ConfigPath clobbers CLI & shadows ToString)' ($m19.clobbered -and $m19.toStrBroken -and $m19.monErr -eq 'SILENCED') "cliClobbered=$($m19.clobbered), ToStringShadowed=$($m19.toStrBroken), monitorSilentlyContinue=$($m19.monErr)"

$m20 = & $mod {
    $wroDisp = [System.IDisposable].IsAssignableFrom([Microsoft.PowerShell.Commands.WebResponseObject])
    $httpMsgDisp = [System.IDisposable].IsAssignableFrom([System.Net.Http.HttpResponseMessage])
    $dictErr = ''
    try {
        $d = [System.Collections.Generic.Dictionary[string, object]]::new()
        $d['GefyraName'] = 'x'
        $null = Test-BridgeRecordHasProperty -InputObject $d -PropertyName 'GefyraName'
        $dictErr = 'OK'
    } catch {
        $dictErr = $_.Exception.GetType().Name
    }
    $httpReqEx = [System.Net.Http.HttpRequestException]::new('NotFound', $null, [System.Net.HttpStatusCode]::NotFound)
    $info = Get-BridgeHttpExceptionInfo -Exception $httpReqEx -FatalStatusCodes @(404)
    [pscustomobject]@{ wroDisp = $wroDisp; httpMsgDisp = $httpMsgDisp; dictErr = $dictErr; hreFatal = $info.IsFatal }
}
Record-Proof 'M-20' 'H-36/H-42 (WebResponseObject IDisposable=False, Dictionary crash, HttpRequestException 404)' ((-not $m20.wroDisp) -and $m20.httpMsgDisp -and $m20.dictErr -eq 'MethodException' -and (-not $m20.hreFatal)) "WebResponseObject.IDisposable=$($m20.wroDisp), HttpResponseMessage=$($m20.httpMsgDisp), Dictionary=$($m20.dictErr), HttpRequestException(404).IsFatal=$($m20.hreFatal)"

$m20c = & $mod {
    param($logDir)
    $prevW = $WarningPreference
    $WarningPreference = 'Stop'
    $script:SentFallback = 0
    try {
        function Write-BridgeLog { param($Stage,$Message,$Level,$Configuration,$ErrorAction) }
        function Send-BridgeNotification { param($Configuration,$Title,$Message,$Type,$PoUser,$PoApi,$Provider) $script:SentFallback++ }
        function Invoke-BridgeOCRGoogleCloud { param($ApiKey,$ImageUri,$ErrorAction,$Configuration,$DownloadedImageHash) throw 'OCR down' }
        $cfg = New-BridgeConfiguration -LogDirectory $logDir
        $entry = [pscustomobject]@{ GefyraName='Ισθμία'; GefyraStatus=$cfg.Statuses.ClosedWithSchedule; ImageUrl='https://www.topvision.gr/dioriga/s.php?1'; ImageHash='H1' }
        try { Invoke-BridgeClosedNotification -CurrentState @($entry) -ApiKey 'a' -PoUserKey 'u' -PoApiKey 'p' -Configuration $cfg } catch {}
        return $script:SentFallback
    } finally {
        $WarningPreference = $prevW
    }
} $proveLogDir
Record-Proof 'M-20c' 'H-39 (WarningPreference=Stop drops OCR fallback alert)' ($m20c -eq 0) "Fallback notifications sent under WarningPreference=Stop: $m20c"

$m20d = & $mod {
    $old = [System.Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('el-GR')
        $obj = [pscustomobject]@{ PSTypeName = 'Bridge.Status'; GefyraName = 'Ισθμία'; GefyraStatus = 'Ανοιχτή'; Timestamp = ([datetime]'2025-05-06T14:30:00').ToString([cultureinfo]::InvariantCulture) }
        $rendered = ($obj | Format-Table | Out-String)
        return $rendered -match '2025-06-05'
    } finally {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = $old
    }
}
Record-Proof 'M-20d' 'H-44 (el-GR Format-Table swaps month/day)' $m20d "05/06/2025 rendered as 2025-06-05 under el-GR: $m20d"

$tmp21 = Join-Path ([IO.Path]::GetTempPath()) ('bw-prove-21-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $tmp21 -Force
try {
    $clPath = Join-Path $tmp21 'CHANGELOG.md'
    [IO.File]::WriteAllText($clPath, (@('# Changelog', '', '## [1.0.9]', '- Last line without newline') -join [char]10), [Text.UTF8Encoding]::new($false))
    $rn = & (Join-Path $repo 'scripts/Get-ReleaseNotes.ps1') -Version '1.0.9' -Path $clPath -WarningAction SilentlyContinue
    $shKind = & {
        . (Join-Path $repo 'scripts/Test-NoCodeComments.ps1') 2>$null
        Get-RepoCommentFileKind -RelativePath 'Docker/start-filebeat.sh'
    }
    Record-Proof 'M-21b' 'Wave1 (Get-ReleaseNotes EOF bug & Test-NoCodeComments skips .sh)' ($rn -eq 'Release 1.0.9' -and $null -eq $shKind) "Get-ReleaseNotes(no-EOF-LF)='$rn', Get-RepoCommentFileKind('Docker/start-filebeat.sh')='$shKind'"
} finally {
    Remove-Item -LiteralPath $tmp21 -Recurse -Force -ErrorAction SilentlyContinue
}

$m21c = & {
    $emptyAst = [System.Management.Automation.Language.Parser]::ParseFile($null, [ref]$null, [ref]$null)
    $p1 = (Resolve-Path -LiteralPath (Join-Path $repo 'Tests/Review/ApiValidation.Tests.ps1')).Path
    $p2 = (Resolve-Path -LiteralPath (Join-Path $repo 'Tests/Review/HardcodedEndpoints.Tests.ps1')).Path
    $hits = [System.Collections.Generic.List[string]]::new()
    $bp1 = Set-PSBreakpoint -Script $p1 -Line 8 -Action { $hits.Add('API8:' + $(if ($null -eq $file) { 'NULL' } else { $file.Name })) }
    $bp2 = Set-PSBreakpoint -Script $p2 -Line 15 -Action { $hits.Add('HC15:' + $(if ($null -eq $file) { 'NULL' } else { $file.Name })) }
    try {
        $cfgObj = New-PesterConfiguration
        $cfgObj.Run.Path = @($p1, $p2)
        $cfgObj.Run.PassThru = $true
        $cfgObj.Output.Verbosity = 'None'
        $pr = Invoke-Pester -Configuration $cfgObj
        $apiNull = @($hits | Where-Object { $_ -eq 'API8:NULL' }).Count
        $hcNull = @($hits | Where-Object { $_ -eq 'HC15:NULL' }).Count
        [pscustomobject]@{
            extentLen = $emptyAst.Extent.Text.Length
            passed = $pr.PassedCount
            failed = $pr.FailedCount
            totalHits = $hits.Count
            apiNull = $apiNull
            hcNull = $hcNull
            totalNull = ($apiNull + $hcNull)
        }
    } finally {
        Remove-PSBreakpoint -Breakpoint $bp1, $bp2 -ErrorAction SilentlyContinue
    }
}
Record-Proof 'M-21c' 'Wave1 (ApiValidation & HardcodedEndpoints parse null and pass)' ($m21c.totalNull -eq 50 -and $m21c.passed -eq 75 -and $m21c.failed -eq 0 -and $m21c.extentLen -eq 0) "ParseFile(null).ExtentLen=$($m21c.extentLen); Pester passed=$($m21c.passed)/failed=$($m21c.failed); nullHits=$($m21c.totalNull)/$($m21c.totalHits) (ApiValidation=$($m21c.apiNull)/25, HardcodedEndpoints=$($m21c.hcNull)/25)"
} finally {
    Remove-Item -LiteralPath $proveLogDir -Recurse -Force -ErrorAction SilentlyContinue
}

$outJson = $results | ConvertTo-Json -Depth 4
Write-Output '___PROVE_JSON_BEGIN___'
Write-Output $outJson
Write-Output '___PROVE_JSON_END___'
`;

  const res = spawnSync(pwshBin, ['-NoLogo', '-NoProfile', '-NonInteractive', '-Command', pwshScript], {
    cwd: REPO_ROOT,
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe']
  });

  const combined = `${res.stdout || ''}`;
  const beginIdx = combined.indexOf('___PROVE_JSON_BEGIN___');
  const endIdx = combined.indexOf('___PROVE_JSON_END___');
  let items = [];
  if (beginIdx >= 0 && endIdx > beginIdx) {
    const rawJson = combined.slice(beginIdx + '___PROVE_JSON_BEGIN___'.length, endIdx).trim();
    items = JSON.parse(rawJson);
  } else {
    console.error('  FAIL  [PROVE] PowerShell proof harness did not emit JSON:');
    console.error(combined.slice(-1200));
    console.error((res.stderr || '').slice(-1200));
    return false;
  }

  const runColdCulture = (culture) => {
    const script = `
$ErrorActionPreference = 'Stop'
$tmpLog = Join-Path ([IO.Path]::GetTempPath()) ('bw-prove-cult-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $tmpLog -Force
try {
    [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('${culture}')
    Import-Module -Name (Join-Path '${repoLiteral}' 'BridgeWatcher/BridgeWatcher.psd1') -Force
    $mod = Get-Module -Name 'BridgeWatcher'
    & $mod {
        param($logDir)
        $cfg = New-BridgeConfiguration -LogDirectory $logDir
        $html = '<DIV CLASS="PANEL-PRIMARY"><H3>' + $cfg.BridgeNames.isthmia + '</H3><IMG SRC="image-bridge-open-no-schedule.php"></DIV>'
        try {
            $imgs = Get-BridgeImage -HtmlContent $html -Location 'isthmia' -Configuration $cfg
            Write-Output ('OK:' + @($imgs).Count)
        } catch {
            Write-Output ('ERR:' + $_.FullyQualifiedErrorId)
        }
    } $tmpLog
} finally {
    Remove-Item -LiteralPath $tmpLog -Recurse -Force -ErrorAction SilentlyContinue
}
`;
    const r = spawnSync(pwshBin, ['-NoLogo', '-NoProfile', '-NonInteractive', '-Command', script], {
      cwd: REPO_ROOT,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe']
    });
    const line = `${r.stdout || ''}`.trim().split(/\r?\n/).findLast((l) => l.startsWith('OK:') || l.startsWith('ERR:')) || `EXIT:${r.status}`;
    return line;
  };
  const trOut = runColdCulture('tr-TR');
  const enOut = runColdCulture('en-US');
  items.push({
    id: 'M-20b',
    mapping: 'H-40 (tr-TR breaks uppercase HTML regex in cold process)',
    status: trOut.startsWith('ERR:BridgeImageBlockNotFound') && enOut === 'OK:1' ? 'CONFIRMED_DEFECT' : 'NOT_REPRODUCED',
    evidence: `Cold pwsh Greek uppercase HTML: tr-TR='${trOut}', en-US='${enOut}'`
  });

  const tmpDir = mkdtempSync(join(tmpdir(), 'bw-prove-fb-'));
  try {
    const tmpPosix = toPosixPathForBash(tmpDir);
    const startFbPosix = toPosixPathForBash(join(REPO_ROOT, 'Docker', 'start-filebeat.sh'));
    const fbScript = `
set -euo pipefail
mkdir -p "${tmpPosix}/bin"
cat > "${tmpPosix}/bin/filebeat" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"export config"* ]]; then
  cat "$FB_CASE_YAML"
else
  printf 'STARTED_OK'
fi
EOF
chmod +x "${tmpPosix}/bin/filebeat"
printf 'output:\n  elasticsearch:\n    protocol: https\n    hosts: http://plain.example.test:9200\n' > "${tmpPosix}/scalar.yml"
out_scalar=$(PATH="${tmpPosix}/bin:$PATH" FB_CASE_YAML="${tmpPosix}/scalar.yml" ELASTICSEARCH_PROTOCOL=https bash "${startFbPosix}" 2>&1 || true)
printf 'output:\n  elasticsearch:\n    protocol: https\n    hosts:\n      - http://plain.example.test:9200\n' > "${tmpPosix}/indent6.yml"
out_indent6=$(PATH="${tmpPosix}/bin:$PATH" FB_CASE_YAML="${tmpPosix}/indent6.yml" ELASTICSEARCH_PROTOCOL=https bash "${startFbPosix}" 2>&1 || true)
printf '%s|%s' "$out_scalar" "$out_indent6"
`;
    const fbRes = spawnSync(bashBin, ['-c', fbScript], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
    const fbOut = (fbRes.stdout || '').trim();
    const bypassed = fbOut === 'STARTED_OK|STARTED_OK';
    items.push({
      id: 'M-21a',
      mapping: 'Wave1 (Docker/start-filebeat.sh scalar & 6-space HTTP bypass)',
      status: bypassed ? 'CONFIRMED_DEFECT' : 'NOT_REPRODUCED',
      evidence: `scalar+6-space http:// with protocol:https => '${fbOut}'`
    });
  } finally {
    rmSync(tmpDir, { recursive: true, force: true });
  }

  let confirmed = 0;
  for (const it of items) {
    if (it.status === 'CONFIRMED_DEFECT') confirmed++;
    console.log(`  [${it.status}] ${it.id} ${it.mapping}: ${it.evidence}`);
  }
  console.log(`Operational proofs summary: ${confirmed}/${items.length} defects reproduced live on unmodified HEAD.`);
  const outPath = process.env.PROVE_CLAIMS_OUT;
  if (outPath) {
    mkdirSync(dirname(resolve(outPath)), { recursive: true });
    writeFileSync(outPath, `${JSON.stringify({ total: items.length, confirmed, results: items }, null, 2)}\n`, 'utf8');
  }
  return items.length > 0;
}

function hashRepoFile(relPath) {
  const normalized = readFileSync(join(REPO_ROOT, relPath), 'utf8').replaceAll('\r\n', '\n');
  return createHash('sha256').update(normalized, 'utf8').digest('hex');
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
  console.log(`  PASS  [MANIFEST] Wrote spec/SYNC_MANIFEST.json (${COVERED_PATHS.length} covered production paths, LF-normalized)`);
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

const rawArgs = process.argv.slice(2);
const unknownFlags = rawArgs.filter((a) => !ALLOWED_FLAGS.has(a));
if (unknownFlags.length > 0) {
  console.error(`Unknown flag(s): ${unknownFlags.join(', ')}. Supported: ${[...ALLOWED_FLAGS].join(', ')}`);
  process.exit(1);
}

const args = new Set(rawArgs);
const doWriteManifest = args.has('--write-manifest');
const runAll = !doWriteManifest && (args.size === 0 || args.has('--all'));
const doTlc = runAll || args.has('--tlc');
const doMutants = runAll || args.has('--mutants');
const doLint = runAll || args.has('--lint');
const doTraceValidate = runAll || args.has('--trace-validate');
const doCode = runAll || args.has('--verify-code');
const doReplay = runAll || args.has('--replay-bug');
const doProve = args.has('--prove-claims');
const doDrift = runAll || args.has('--drift');

let ok = true;
if (doWriteManifest) {
  console.log('=== Writing SYNC_MANIFEST.json (--write-manifest) ===');
  ok = writeSyncManifest() && ok;
}
if (doLint) {
  console.log('=== TLA+ Structural Linter (--lint) ===');
  ok = runExecToStdout(process.execPath, [join(SPEC_DIR, 'lint-tla.mjs')]) && ok;
}
if (doTlc) {
  console.log('=== Formal TLA+ Model Checking (TLC v1.7.4) ===');
  ok = runTlc() && ok;
}
if (doMutants) {
  console.log('=== Parameterized Current-Code Mutant Verification (--mutants) ===');
  ok = runMutants() && ok;
}
if (doTraceValidate) {
  console.log('=== Production Trace-Level Refinement Validation (--trace-validate) ===');
  ok = runExecToStdout(process.execPath, [join(SPEC_DIR, 'trace-validate.mjs')]) && ok;
}
if (doCode) {
  console.log('=== Real-Code Conformance Guards (--verify-code) ===');
  ok = runVerifyCode() && ok;
}
if (doReplay) {
  console.log('=== Counterexample Deterministic Replays (--replay-bug) ===');
  ok = runReplayBug() && ok;
}
if (doProve) {
  console.log('=== Live Operational Defect Proofs (--prove-claims) ===');
  ok = runProveClaims() && ok;
}
if (doDrift) {
  console.log('=== SYNC_MANIFEST.json Drift Check (--drift) ===');
  ok = runDrift() && ok;
}

process.exit(ok ? 0 : 1);
