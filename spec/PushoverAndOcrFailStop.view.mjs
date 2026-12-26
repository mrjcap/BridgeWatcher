export const title = 'Pushover, Image and Vision Fail-Stop Boundaries';

export const colors = {
  idle: 'teal',
  pending: 'yellow',
  ok: 'blue',
  abort: 'orange'
};

const PUSHOVER_OUTCOMES = {
  Delivered: 'HTTP 200 with status=1',
  FailStop: 'redirect, 4xx, or status=0 rejected'
};

const IMAGE_OUTCOMES = {
  Hashed: 'non-empty image hashed',
  FailStop: 'redirect, 4xx, or 0-byte body rejected'
};

const VISION_OUTCOMES = {
  Parsed: 'schedule parsed',
  EmptyFallback: 'unreadable text triggers fallback',
  FailStop: 'API or image error rejected'
};

const STEP_HANDLERS = {
  ResetRequest: () => null,
  StartRequest: (to) => `start ${to.channel.toLowerCase()} request`,
  GuardRejectUrl: () => 'reject non-HTTPS or credentialed URL',
  GuardRejectUntrustedImageOrigin: () => 'reject untrusted image origin',
  DispatchPushover: (to) => PUSHOVER_OUTCOMES[to.outcome] || 'retry transient failure',
  DispatchImage: (to) => IMAGE_OUTCOMES[to.outcome] || 'retry transient or empty body',
  DispatchVision: (to) => VISION_OUTCOMES[to.outcome] || 'retry transient error'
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

export const step = (action, _from, to) => (
  Object.hasOwn(STEP_HANDLERS, action) ? STEP_HANDLERS[action](to) : action
);
