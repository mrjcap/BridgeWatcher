export const title = 'Two-Bridge Checkpoint and Durable Journal';

export const colors = {
  idle: 'teal',
  partial: 'orange',
  journal: 'yellow',
  done: 'blue'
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

export const step = (action) => {
  if (action === 'ResetEpoch') return null;
  if (action === 'DeliverPosAndPersist') return 'Poseidonia alerted and saved';
  if (action === 'DeliverPosAndJournalFallback') return 'primary write fails, journal saved';
  if (action === 'DeliverIstAndPersist') return 'Isthmia alerted and saved';
  if (action === 'FlushPendingToPrimary') return 'pending journal flushed to primary';
  if (action === 'CrossDirReadProbe') return 'other pending dir stays isolated';
  if (action === 'EvictMemorySimulateRestart') return 'process restarts, memory cleared';
  if (action === 'WorkerRestartAndReload') return 'durable journal reloaded';
  if (action === 'GuardDiscardStaleJournal') return 'stale journal discarded';
  return action;
};
