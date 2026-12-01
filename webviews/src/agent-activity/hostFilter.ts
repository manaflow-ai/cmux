/** How long the filter field must sit still before the host hears it. The page filters its own list at
 * once (model.ts `groups`); the host keeps the value only for its own copy, and every change it hears
 * notifies the model and pushes the whole Activity state back (AgentActivityPageProvider `schedulePush`):
 * every session and every event, serialized there and parsed and folded here. Typing "claude" was six of
 * those pushes; after the person stops typing it is one. */
export const FILTER_SEND_QUIET_MS = 200;

type Timers = {
  setTimeout(run: () => void, ms: number): unknown;
  clearTimeout(id: unknown): void;
};

const globalTimers: Timers = {
  setTimeout: (run, ms) => globalThis.setTimeout(run, ms),
  clearTimeout: (id) => globalThis.clearTimeout(id as ReturnType<typeof setTimeout>),
};

/** A trailing-edge debounce of the filter's host request (TanStack Pacer `debounce`, trailing): a burst
 * of keystrokes sends only its last value, `quietMs` after the last key. `flush` sends a pending value now
 * (the page hiding), `cancel` drops it. Equal consecutive values are not sent twice. */
export function hostFilterSender(
  send: (value: string) => void,
  quietMs = FILTER_SEND_QUIET_MS,
  timers: Timers = globalTimers,
) {
  let pending: string | undefined;
  let sent: string | undefined;
  let timer: unknown;
  const fire = () => {
    timer = undefined;
    const value = pending;
    pending = undefined;
    if (value === undefined || value === sent) return;
    sent = value;
    send(value);
  };
  return {
    update(value: string) {
      pending = value;
      if (timer !== undefined) timers.clearTimeout(timer);
      timer = timers.setTimeout(fire, quietMs);
    },
    flush() {
      if (timer !== undefined) timers.clearTimeout(timer);
      fire();
    },
    cancel() {
      if (timer !== undefined) timers.clearTimeout(timer);
      timer = undefined;
      pending = undefined;
    },
  };
}
