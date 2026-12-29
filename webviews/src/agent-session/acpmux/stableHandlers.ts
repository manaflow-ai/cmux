// A memoized component's event props hold their identity across its parent's renders. The pane builds
// most of the composer's handlers inline (App.tsx), so each pane render, a tool call's among them,
// handed the composer new functions that do the same thing and drew it again for nothing. Each `on*`
// function prop is replaced by one function per prop name that calls the latest one passed, so a
// `memo` around the component sees the same handler until the prop comes or goes.
import { useEffect, useInsertionEffect, useRef, useState } from "react";

type Handler = (...args: unknown[]) => unknown;

/// An event prop: `on` and a capital, as React names them.
function isHandlerKey(key: string): boolean {
  if (key.length < 3) return false;
  const third = key.charCodeAt(2);
  return key.charCodeAt(0) === 111 && key.charCodeAt(1) === 110 && third >= 65 && third <= 90;
}

/// `props` with each `on*` function replaced by a stable one that calls the latest `props[key]`.
/// The handlers are for events: they read the props of the parent's last committed render. `callTime` names
/// other function props that are only called from an event (a send's `holdsSend`), held the same way;
/// a prop read while drawing must not be named there, or the memo would draw with its stale result.
function createStableHandlersStore<P extends object>(initial: P) {
  let latest: P = initial;
  const handlers = new Map<string, Handler>();
  return {
    publish(next: P) {
      latest = next;
    },
    wrap(props: P, callTime: readonly (keyof P & string)[]): P {
      const source = props as Record<string, unknown>;
      const stable = { ...source };
      const callTimeList = callTime as readonly string[];
      const hasCallTime = callTimeList.length > 0;
      for (const key in source) {
        if (!Object.prototype.hasOwnProperty.call(source, key) || key === "__proto__") continue;
        const value = source[key];
        if (typeof value !== "function" || !(isHandlerKey(key) || (hasCallTime && callTimeList.includes(key))))
          continue;
        let handler = handlers.get(key);
        if (!handler) {
          handler = (...args: unknown[]) =>
            ((latest as Record<string, unknown>)[key] as Handler | undefined)?.(...args);
          handlers.set(key, handler);
        }
        stable[key] = handler;
      }
      return stable as P;
    },
  };
}

export function useStableHandlers<P extends object>(props: P, callTime: readonly (keyof P & string)[] = []): P {
  const [store] = useState(() => createStableHandlersStore(props));
  // An interrupted or suspended render must not retarget the handlers of the still-visible
  // composer. Publish the new callbacks during commit, before layout effects can call them.
  useInsertionEffect(() => {
    store.publish(props);
  });
  return store.wrap(props, callTime);
}

/// Counts, under `name.prop:KEY` in acpmuxPerf's renders, each prop of a memoized component whose
/// identity changed since the last render of its parent: the props that draw it again. Inert until a
/// debug call turns measurement on (`cmuxAcpmuxDebug.renders()`), so a test can name what churned.
export function usePropChurn(name: string, props: object, enabled: boolean, count: (key: string) => void): void {
  const last = useRef<Record<string, unknown> | undefined>(undefined);
  // Compared after each render, in an effect with no dependencies: a ref written while rendering makes
  // the React Compiler skip the hook.
  useEffect(() => {
    const now = props as Record<string, unknown>;
    const before = last.current;
    last.current = now;
    if (enabled && before) countChurn(name, before, now, count);
  });
}

function countObjectMemberChurn(
  prefix: string,
  was: Record<string, unknown>,
  is: Record<string, unknown>,
  count: (key: string) => void,
): void {
  for (const member in was) {
    if (!Object.prototype.hasOwnProperty.call(was, member)) continue;
    if (!Object.is(was[member], is[member])) count(`${prefix}.${member}`);
  }
  for (const member in is) {
    if (!Object.prototype.hasOwnProperty.call(is, member) || Object.prototype.hasOwnProperty.call(was, member))
      continue;
    if (!Object.is(was[member], is[member])) count(`${prefix}.${member}`);
  }
}

function countChurn(
  name: string,
  before: Record<string, unknown>,
  now: Record<string, unknown>,
  count: (key: string) => void,
): void {
  const check = (key: string) => {
    const was = before[key];
    const is = now[key];
    if (Object.is(was, is)) return;
    const prefix = `${name}.prop:${key}`;
    count(prefix);
    // An object prop names the members that changed too (`snapshot.summary`), one level down.
    if (was && is && typeof was === "object" && typeof is === "object" && !Array.isArray(was)) {
      countObjectMemberChurn(prefix, was as Record<string, unknown>, is as Record<string, unknown>, count);
    }
  };
  for (const key in before) {
    if (Object.prototype.hasOwnProperty.call(before, key)) check(key);
  }
  for (const key in now) {
    if (Object.prototype.hasOwnProperty.call(now, key) && !Object.prototype.hasOwnProperty.call(before, key)) {
      check(key);
    }
  }
}
