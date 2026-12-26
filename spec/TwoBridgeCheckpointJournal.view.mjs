export const title = 'Two-Bridge Checkpoint and Durable Journal';

export const colors = {
  idle: 'teal',
  partial: 'orange',
  journal: 'yellow',
  done: 'blue'
};

const STEP_LABELS = {
  ResetEpoch: null,
  DeliverPosAndPersist: 'Poseidonia alerted and saved',
  DeliverPosAndJournalFallback: 'primary write fails, journal saved',
  DeliverIstAndPersist: 'Isthmia alerted and saved',
  FlushPendingToPrimary: 'pending journal flushed to primary',
  CrossDirReadProbe: 'other pending dir stays isolated',
  EvictMemorySimulateRestart: 'process restarts, memory cleared',
  WorkerRestartAndReload: 'durable journal reloaded',
  ExternalPrimaryAdvance: 'external primary snapshot advances',
  GuardDiscardStaleJournal: 'stale journal discarded'
};

export const state = (v) => {
  if (v.primaryPos === 'Open' && v.primaryIst === 'Open') return 'Both Persisted Open';
  if (v.journalDirA.present && !v.memCache.present) return 'Restarted, Journal On Disk';
  if (v.journalDirA.present && v.memCache.present) return 'Pending Journal and Cache';
  if (v.primaryPos === 'Open' || v.primaryIst === 'Open') return 'One Bridge Persisted';
  return 'Both Closed';
};

export const group = (v) => {
  if (v.primaryPos === 'Open' && v.primaryIst === 'Open') return 'done';
  if (v.journalDirA.present) return 'journal';
  if (v.primaryPos === 'Open' || v.primaryIst === 'Open') return 'partial';
  return 'idle';
};

export const step = (action) => (Object.hasOwn(STEP_LABELS, action) ? STEP_LABELS[action] : action);
