export const title = 'Pushover, Image and Vision Fail-Stop Boundaries';

export const colors = {
  idle: 'teal',
  pending: 'yellow',
  ok: 'blue',
  abort: 'orange'
};

export const state = (v) => {
  if (v.outcome === 'Idle') return 'Idle';
  if (v.outcome === 'Pending') return `${v.channel} In Flight`;
  if (v.outcome === 'FailStop') return `${v.channel} Fail-Stop`;
  return `${v.channel} ${v.outcome}`;
};

export const group = (v) => {
  if (v.outcome === 'Idle') return 'idle';
  if (v.outcome === 'Pending') return 'pending';
  if (v.outcome === 'FailStop') return 'abort';
  return 'ok';
};

export const step = (action, _from, to) => {
  if (action === 'ResetRequest') return null;
  if (action === 'StartRequest') return `start ${to.channel.toLowerCase()} request`;
  if (action === 'GuardRejectUrl') return 'reject non-HTTPS or credentialed URL';
  if (action === 'GuardRejectUntrustedImageOrigin') return 'reject untrusted image origin';
  if (action === 'DispatchPushover') {
    if (to.outcome === 'Delivered') return 'HTTP 200 with status=1';
    if (to.outcome === 'FailStop') return 'redirect, 4xx, or status=0 rejected';
    return 'retry transient failure';
  }
  if (action === 'DispatchImage') {
    if (to.outcome === 'Hashed') return 'non-empty image hashed';
    if (to.outcome === 'FailStop') return 'redirect, 4xx, or 0-byte body rejected';
    return 'retry transient or empty body';
  }
  if (action === 'DispatchVision') {
    if (to.outcome === 'Parsed') return 'schedule parsed';
    if (to.outcome === 'EmptyFallback') return 'unreadable text triggers fallback';
    if (to.outcome === 'FailStop') return 'API or image error rejected';
    return 'retry transient error';
  }
  return action;
};
