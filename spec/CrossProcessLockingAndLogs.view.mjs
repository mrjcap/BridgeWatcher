export const title = 'Cross-Process Locking and Atomic Snapshot Rollback';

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
  AtomicReplaceSuccess: 'atomic replace succeeds',
  AtomicReplaceFailLeavingBackup: 'replace fails, backup kept',
  RestoreBackupSnapshot: 'backup restored',
  PruneExpiredLogsSafe: 'prune expired logs safely',
  ReleaseLock: 'release lock'
};

export const state = (v) => {
  const active = v.lockHolder === 'None' ? null : v.pc[v.lockHolder];
  if (active && Object.hasOwn(ACTIVE_LABELS, active)) {
    return ACTIVE_LABELS[active];
  }
  if (v.pc.w1 === 'Acquiring' || v.pc.w2 === 'Acquiring') return 'Waiting For Lock';
  return v.parentDirState === 'Missing' ? 'Idle (Parent Missing)' : 'Idle (Parent Ready)';
};

export const group = (v) => {
  const active = v.lockHolder === 'None' ? null : v.pc[v.lockHolder];
  if (active === 'Restoring') return 'recover';
  if (active) return 'cs';
  if (v.pc.w1 === 'Acquiring' || v.pc.w2 === 'Acquiring') return 'wait';
  return 'idle';
};

export const step = (action) => (Object.hasOwn(STEP_LABELS, action) ? STEP_LABELS[action] : action);
