export const title = 'Bridge Status Lifecycle';

export const colors = {
  open: 'teal',
  closed: 'orange',
  reopening: 'blue',
  ocr_retry: 'yellow'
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

export const step = (action, from, to) => {
  if (action === 'ResetCycle') return null;
  if (action === 'DetectScheduledClosure') return 'closure schedule detected';
  if (action === 'DetectMaintenanceClosure') return 'maintenance closure detected';
  if (action === 'DetectOcrFailureFirstFallback') return 'OCR fails, send fallback';
  if (action === 'GuardAbortDuplicateFallback') return 'same failed image suppressed';
  if (action === 'RecoverOcrOnRetry') return 'OCR recovers on retry';
  if (action === 'AdvanceScheduleBound') {
    return to.scheduleBound === 'Active' ? 'closure window starts' : 'closure window expires';
  }
  if (action === 'ObserveStrayScheduleImage') return 'stray schedule image resets count';
  if (action === 'ClearStrayScheduleImage') return 'stray image clears';
  if (action === 'GuardAbortUnexpiredOpenPoll') return 'unexpired open poll ignored';
  if (action === 'AccumulateOpenConfirmation') return 'open poll confirmed';
  if (action === 'ConfirmScheduledReopening') return 'reopening confirmed, notify';
  if (action === 'ReopenFromMaintenance') return 'maintenance ended, notify';
  return action;
};
