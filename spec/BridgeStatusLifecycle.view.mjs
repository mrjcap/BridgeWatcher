export const title = 'Bridge Status Lifecycle';

export const colors = {
  open: 'teal',
  closed: 'orange',
  reopening: 'blue',
  ocr_retry: 'yellow'
};

const STEP_LABELS = {
  ResetCycle: null,
  DetectScheduledClosure: 'closure schedule detected',
  DetectMaintenanceClosure: 'maintenance closure detected',
  DetectOcrFailureFirstFallback: 'OCR fails, send fallback',
  GuardAbortDuplicateFallback: 'same failed image suppressed',
  RecoverOcrOnRetry: 'OCR recovers on retry',
  ObserveStrayScheduleImage: 'stray schedule image resets count',
  ClearStrayScheduleImage: 'stray image clears',
  GuardAbortUnexpiredOpenPoll: 'unexpired open poll ignored',
  AccumulateOpenConfirmation: 'open poll confirmed',
  ConfirmScheduledReopening: 'reopening confirmed, notify',
  ReopenFromMaintenance: 'maintenance ended, notify'
};

export const state = (v) => {
  if (v.bridgeStatus === 'Open') return 'Open';
  if (v.bridgeStatus === 'ClosedMaint') return 'Closed for Maintenance';
  if (v.ocrOutcome === 'Failed') return 'Closed, OCR Retry Pending';
  if (v.strayImage) return 'Closed, Stray Image Seen';
  if (v.scheduleBound === 'Expired' && !v.minToGuard) {
    return v.openConfirmCount > 0 ? 'Reopening Confirmation' : 'Schedule Expired';
  }
  return v.scheduleBound === 'Future' ? 'Scheduled Future Closure' : 'Scheduled Active Closure';
};

export const group = (v) => {
  if (v.bridgeStatus === 'Open') return 'open';
  if (v.ocrOutcome === 'Failed') return 'ocr_retry';
  if (v.scheduleBound === 'Expired' && !v.minToGuard) return 'reopening';
  return 'closed';
};

export const step = (action, _from, to) => {
  if (action === 'AdvanceScheduleBound') {
    return to.scheduleBound === 'Active' ? 'closure window starts' : 'closure window expires';
  }
  if (Object.hasOwn(STEP_LABELS, action)) {
    return STEP_LABELS[action];
  }
  return action;
};
