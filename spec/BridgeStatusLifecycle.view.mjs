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
  DetectPermanentClosure: 'permanent closure detected',
  DetectMaintenanceClosure: 'maintenance closure detected',
  DetectOcrFailure: 'OCR fails, send fallback',
  RetryOcrOnUnchangedHash: 'OCR re-invoked on unchanged hash',
  RecoverOcrOnRetry: 'OCR recovers on retry',
  ObserveTransientUnknown: 'transient Unknown overwrites state',
  ObserveStrayScheduleImage: 'stray schedule image resets count',
  ClearStrayScheduleImage: 'stray image clears',
  GuardAbortUnexpiredOpenPoll: 'unexpired open poll ignored',
  AccumulateOpenConfirmation: 'open poll confirmed',
  ConfirmScheduledReopening: 'reopening confirmed, notify',
  ReopenFromUnguardedClosure: 'closure ended, notify'
};

export const state = (v) => {
  if (v.bridgeStatus === 'Open') return 'Open';
  if (v.bridgeStatus === 'Unknown') return 'Unknown Overwrite';
  if (v.bridgeStatus === 'ClosedPerm') return 'Permanently Closed';
  if (v.bridgeStatus === 'ClosedMaint') return 'Closed for Maintenance';
  if (v.ocrOutcome === 'PermFailed') return 'Closed, Perm OCR Failure';
  if (v.ocrOutcome === 'TransientFailed') return 'Closed, OCR Retry Pending';
  if (v.strayImage) return 'Closed, Stray Image Seen';
  if (v.scheduleBound === 'InvalidDst') return 'Scheduled Invalid DST';
  if (v.scheduleBound === 'Expired' && !v.minToGuard) {
    return v.openConfirmCount > 0 ? 'Reopening Confirmation' : 'Schedule Expired';
  }
  return v.scheduleBound === 'Future' ? 'Scheduled Future Closure' : 'Scheduled Active Closure';
};

export const group = (v) => {
  if (v.bridgeStatus === 'Open') return 'open';
  if (v.ocrOutcome === 'TransientFailed' || v.ocrOutcome === 'PermFailed') return 'ocr_retry';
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
