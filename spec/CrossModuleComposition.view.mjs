export const title = 'Cross-Module Composition (Lock, Journal, OCR, Monitor, Batch)';

export const colors = {
  idle: 'teal',
  active: 'blue',
  alert: 'yellow',
  fault: 'orange'
};

const STEP_LABELS = {
  ResetComposition: null,
  ToggleSnapLocked: 'primary snapshot lock state toggles',
  BeginPoll: 'poll enters log batch and acquires lock',
  DeliverClosureAlert: 'closure Pushover alert delivered',
  PersistAfterAlert: 'snapshot or pending journal persisted',
  TriggerPermanentOcrFailure: 'Vision OCR permanent failure',
  CompleteOcrFailPoll: 'monitor classifies OCR failure',
  FinishPollClean: 'lock disposed and log batch exited',
  FinishPollDisposeFault: 'lock Dispose throws in finally'
};

export const state = (v) => {
  if (v.deliveredAlerts > 1) return 'Duplicate Alert After Lock Fault';
  if (v.ocrCalls > 1) return 'Permanent OCR Loop';
  if (v.pollPhase === 'Idle' && v.batchDepth > 0) return 'Leaked Log Batch Depth';
  if (v.monitorState === 'Halted') return 'Monitor Halted Safely';
  if (v.pollPhase !== 'Idle') return `Poll: ${v.pollPhase}`;
  return v.bridgeStatus === 'Open' ? 'Idle (Open)' : 'Idle (Closed)';
};

export const group = (v) => {
  if (v.deliveredAlerts > 1 || v.ocrCalls > 1 || (v.pollPhase === 'Idle' && v.batchDepth > 0)) return 'fault';
  if (v.monitorState === 'Halted') return 'alert';
  if (v.pollPhase !== 'Idle') return 'active';
  return 'idle';
};

export const step = (action) => (Object.hasOwn(STEP_LABELS, action) ? STEP_LABELS[action] : action);
