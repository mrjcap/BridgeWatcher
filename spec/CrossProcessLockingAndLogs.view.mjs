export const title = 'Cross-Process Locking, Atomic Replace and Log Batching';

export const colors = {
  idle: 'teal',
  wait: 'yellow',
  cs: 'blue',
  recover: 'orange'
};

const ACTIVE_LABELS = {
  Restoring: 'Restoring Snapshot Backup',
  WritingTmp: 'Staging Temp Snapshot',
  CS: 'Holding Lock',
  Done: 'Completed, Releasing Lock'
};

const STEP_LABELS = {
  ParentDirRemovedBetweenRuns: null,
  ParentDirBlockedBetweenRuns: null,
  RequestLock: 'worker requests lock',
  CreateMissingParentAndAcquire: 'create parent and lock',
  AcquireParentLock: 'acquire parent lock',
  FallbackTempLockWhenBlocked: 'fallback temp lock',
  StageTempSnapshot: 'write staged temp file',
  ColdStartNonAtomicRace: 'non-atomic Move-Item deletes snapshot',
  AtomicReplaceSuccess: 'atomic replace succeeds',
  AtomicReplaceFailLeavingBackup: 'replace fails, backup kept',
  RestoreBackupSnapshot: 'backup restored',
  AppendDailyLog: 'append daily log line',
  ReleaseLock: 'release lock and exit log batch',
  PruneExpiredLogsAfterRelease: 'unlocked prune deletes temp lock'
};

export const state = (v) => {
  if (v.parentLockHolder !== 'None' && v.tempLockHolder !== 'None') return 'Split-Brain Dual Lock';
  const holder = v.parentLockHolder !== 'None' ? v.parentLockHolder : v.tempLockHolder;
  if (holder !== 'None') {
    const phase = v.pc[holder];
    if (Object.hasOwn(ACTIVE_LABELS, phase)) return ACTIVE_LABELS[phase];
  }
  if (v.pc.w1 === 'Acquiring' || v.pc.w2 === 'Acquiring') return 'Waiting For Lock';
  return v.parentDirState === 'Missing' ? 'Idle (Parent Missing)' : 'Idle (Parent Ready)';
};

export const group = (v) => {
  if (v.parentLockHolder !== 'None' && v.tempLockHolder !== 'None') return 'recover';
  const holder = v.parentLockHolder !== 'None' ? v.parentLockHolder : v.tempLockHolder;
  if (holder !== 'None') {
    return v.pc[holder] === 'Restoring' ? 'recover' : 'cs';
  }
  if (v.pc.w1 === 'Acquiring' || v.pc.w2 === 'Acquiring') return 'wait';
  return 'idle';
};

export const step = (action) => (Object.hasOwn(STEP_LABELS, action) ? STEP_LABELS[action] : action);
