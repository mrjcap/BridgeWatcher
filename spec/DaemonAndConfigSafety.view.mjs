export const title = 'Daemon Resilience, Config Schema and Filebeat Guard';

export const colors = {
  init: 'teal',
  run: 'blue',
  halt: 'orange',
  warn: 'yellow'
};

function formatDaemonState(v) {
  if (v.configState === 'Rejected') return 'Config Rejected';
  if (v.daemonState === 'Running') {
    if (v.sideEffectState === 'Mutated') return 'WhatIf Mutated State';
    return v.consecutiveFailures > 0 ? 'Running (Retrying)' : 'Running Healthy';
  }
  if (v.daemonState === 'Halted') return 'Halted and Crash Alerted';
  return 'Unloaded';
}

function formatFilebeatState(v) {
  if (v.fbState === 'Stopped') return 'Stopped';
  if (v.fbState === 'Rejected') return 'Rejected Plaintext ES';
  return 'Started Safely';
}

export const state = (v) => ({
  Daemon: formatDaemonState(v),
  Filebeat: formatFilebeatState(v)
});

export const group = (v) => {
  if (v.configState === 'Rejected' || v.daemonState === 'Halted' || v.fbState === 'Rejected' || v.sideEffectState === 'Mutated') return 'halt';
  if (v.consecutiveFailures > 0) return 'warn';
  if (v.daemonState === 'Running') return 'run';
  return 'init';
};

const STEP_HANDLERS = {
  ResetAll: () => null,
  LoadConfig: (to) => {
    if (to.configState === 'Valid') return 'valid HTTPS config loaded';
    return 'invalid or SSRF config rejected';
  },
  PollSuccess: () => 'poll succeeds, reset failures',
  PollTransientFailure: (to) => (to.daemonState === 'Halted' ? 'failure threshold halts and alerts' : 'transient poll error logged'),
  PollSilentNonTermError: () => 'non-terminating error captured',
  PollFatalAuthFailure: (to) => (to.daemonState === 'Halted' ? 'fatal auth halts immediately' : 'fatal auth missed'),
  PollParameterBindingFailure: () => 'parameter binding error halts immediately',
  InvokeUpdateWithWhatIf: (to) => (to.sideEffectState === 'Mutated' ? 'WhatIf bypassed and mutated' : 'WhatIf honored cleanly'),
  StartFilebeat: (to) => (to.fbState === 'Rejected' ? 'plaintext Elasticsearch blocked' : 'Filebeat sidecar starts')
};

export const step = (action, _from, to) => {
  if (Object.hasOwn(STEP_LABELS_FALLBACK, action)) {
    return STEP_LABELS_FALLBACK[action];
  }
  if (Object.hasOwn(STEP_HANDLERS, action)) {
    return STEP_HANDLERS[action](to);
  }
  return action;
};

const STEP_LABELS_FALLBACK = {};
