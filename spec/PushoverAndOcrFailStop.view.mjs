export const title = 'Pushover, Image, Status and Vision Fail-Stop Boundaries';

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
  Hashed: 'validated image hashed',
  FailStop: 'redirect, 4xx, 0-byte, or non-image rejected'
};

const VISION_OUTCOMES = {
  Parsed: 'schedule parsed',
  EmptyFallback: 'unreadable text triggers fallback',
  FailStop: 'redirect, 4xx, or API/image error rejected'
};

const STEP_HANDLERS = {
  ResetRequest: () => null,
  StartRequest: (to) => `start ${to.channel.toLowerCase()} request`,
  GuardRejectUrl: () => 'reject non-HTTPS or credentialed URL',
  GuardRejectUntrustedImageOrigin: () => 'reject untrusted image origin',
  DispatchStatusHtml: (to) => (to.outcome === 'Parsed' ? 'HTTP 200 HTML fetched' : 'status redirect, error, or body stall'),
  WaitStalledBody: (to) => (to.outcome === 'FailStop' ? 'total body timeout aborts stall' : 'body stall hangs'),
  DispatchPushover: (to) => PUSHOVER_OUTCOMES[to.outcome] || 'retry transient failure',
  DispatchImage: (to) => IMAGE_OUTCOMES[to.outcome] || 'retry transient failure',
  DispatchVision: (to) => VISION_OUTCOMES[to.outcome] || 'retry transient error'
};

export const state = (v) => {
  if (v.debugStreamContent === 'Credentials') return 'Secret Leaked To Debug';
  if (v.fallbackMsgUrl === 'RawCreds') return 'Raw Cred URL In Fallback';
  if (v.cachedHash === 'InvalidMimeHash') return 'Poisoned Non-Image Cache';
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
