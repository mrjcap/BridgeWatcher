export const title = 'Daemon Resilience, Config Schema and Filebeat Guard';

export const colors = {
  init: 'teal',
  run: 'blue',
  halt: 'orange',
  warn: 'yellow'
};

export const state = (v) => ({
  Daemon: v.configState === 'Rejected'
    ? 'Config Rejected'
    : v.daemonState === 'Running'
      ? (v.consecutiveFailures > 0 ? 'Running (Retrying)' : 'Running Healthy')
      : v.daemonState === 'Halted'
        ? 'Halted and Crash Alerted'
        : 'Unloaded',
  Filebeat: v.fbState === 'Stopped'
    ? 'Stopped'
    : v.fbState === 'Rejected'
      ? 'Rejected Plaintext ES'
      : 'Started Safely'
});

export const group = (v) => {
  if (v.configState === 'Rejected' || v.daemonState === 'Halted' || v.fbState === 'Rejected') return 'halt';
  if (v.consecutiveFailures > 0) return 'warn';
  if (v.daemonState === 'Running') return 'run';
  return 'init';
};

export const step = (action, _from, to) => {
  if (action === 'ResetAll') return null;
  if (action === 'LoadConfig') {
    if (to.configState === 'Valid') return 'valid HTTPS config loaded';
    return to.configTopKeys === 'UnknownKey' ? 'unknown JSON section rejected' : 'plaintext URL rejected';
  }
  if (action === 'PollSuccess') return 'poll succeeds, reset failures';
  if (action === 'PollTransientFailure') {
    return to.daemonState === 'Halted' ? 'failure threshold halts and alerts' : 'transient poll error logged';
  }
  if (action === 'PollParameterBindingFailure') return 'parameter binding error halts immediately';
  if (action === 'StartFilebeat') {
    return to.fbState === 'Rejected' ? 'plaintext Elasticsearch blocked' : 'Filebeat sidecar starts';
  }
  return action;
};
