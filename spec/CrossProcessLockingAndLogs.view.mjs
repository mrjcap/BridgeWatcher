export const title = 'Cross-Process Locking and Atomic Snapshot Rollback';

export const colors = {
  idle: 'teal',
  wait: 'yellow',
  cs: 'blue',
  recover: 'orange'
};

export const state = (v) => {
  const active = v.lockHolder === 'None' ? null : v.pc[v.lockHolder];
  if (active === 'Restoring') return 'Restoring Snapshot Backup';
  if (active === 'WritingTmp') return 'Staging Temp Snapshot';
  if (active === 'CS') return 'Holding Lock';
  if (active === 'Done') return 'Completed, Releasing Lock';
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

export const step = (action) => {
  if (action === 'ParentDirRemovedBetweenRuns') return null;
  if (action === 'RequestLock') return 'worker requests lock';
  if (action === 'CreateMissingParentAndAcquire') return 'create parent and lock';
  if (action === 'AcquireParentLock') return 'acquire parent lock';
  if (action === 'FallbackTempLockWhenBlocked') return 'fallback temp lock';
  if (action === 'StageTempSnapshot') return 'write staged temp file';
  if (action === 'AtomicReplaceSuccess') return 'atomic replace succeeds';
  if (action === 'AtomicReplaceFailLeavingBackup') return 'replace fails, backup kept';
  if (action === 'RestoreBackupSnapshot') return 'backup restored';
  if (action === 'PruneExpiredLogsSafe') return 'prune expired logs safely';
  if (action === 'ReleaseLock') return 'release lock';
  return action;
};
