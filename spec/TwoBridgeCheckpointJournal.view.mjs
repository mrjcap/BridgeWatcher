export const title = 'Two-Bridge Checkpoint and Durable Journal';

export const colors = {
  idle: 'teal',
  partial: 'orange',
  journal: 'yellow',
  done: 'blue'
};

const STEP_LABELS = {
  ResetEpoch: null,
  ToggleSnapReadable: 'primary snapshot readability toggles',
  DeliverPosAndPersist: 'Poseidonia alerted and saved',
  DeliverPosAndJournalFallback: 'primary write fails, journal saved',
  UpdateJournalNonAtomicCrash: 'non-atomic Move-Item crash loses journal',
  DeliverIstAndPersist: 'Isthmia alerted and saved',
  QuietPollMissingIsthmia: 'quiet poll drops absent Isthmia',
  FlushPendingToPrimary: 'pending journal flushed to primary',
  EvictMemorySimulateRestart: 'process restarts, memory cleared',
  WorkerRestartAndReload: 'durable journal reloaded',
  TransientJournalReadFault: 'transient read IO deletes journal',
  ExternalPrimaryAdvance: 'external primary snapshot advances',
  ReceiveForgedArrayStampJournal: 'forged array-stamp journal appears',
  GuardDiscardStaleJournal: 'stale journal discarded'
};

export const state = (v) => {
  if (v.deliveredPos > 1 || v.deliveredIst > 1) return 'Duplicate Alert Sent';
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
