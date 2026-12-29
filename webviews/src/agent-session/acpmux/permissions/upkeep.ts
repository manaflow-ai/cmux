// The grouped permissions' chat-wide work, apart from the panel that draws them (Panel.tsx): the
// app's Check and retry, Revoke and Refresh actions (page events `cmux-acpmux-permission*`), and the
// read that failed, asked again on its own (autoRetry.ts). The panel draws only while a group waits
// or a line has to show, so this runs in the pane for as long as the chat does: a Revoke after
// Always, with nothing left to draw, still revokes, and a read that keeps failing keeps its backoff
// and its quiet line instead of starting over each time a retry clears the error.
import { useEffect, useRef } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useAutoRetry } from "../autoRetry";
import type { PermissionClientState } from "./protocol";

type Actions = { onRetry(): void; onRevoke(): void; onRefresh(): void };

/// The chat's permission requests are being read: `ready` false, nothing in doubt, and a read
/// failed or runs. `failed` when the last read failed.
export function permissionReading(state: PermissionClientState | undefined) {
  const reading = !!state?.supported && !state.ready && !state.uncertain && (!!state.error || state.loading);
  return { reading, failed: reading && !!state?.error };
}

/// Runs the chat-wide work for `state` and says whether a failed read has lasted past the deadline
/// (the panel's one quiet line). `enabled` false runs nothing, for a panel whose pane runs it.
/// `attached` false holds auto-retry and the quiet line until the chat's own attach answers on a
/// live link, so a restarting or blank unattached pane never flashes a permission-read banner.
export function usePermissionUpkeep(
  state: PermissionClientState | undefined,
  actions: Actions,
  enabled = true,
  attached = true,
): boolean {
  const stateRef = useRef(state);
  const actionsRef = useRef(actions);
  useEffect(() => {
    stateRef.current = state;
    actionsRef.current = actions;
  });
  useEffect(() => {
    if (!enabled) return;
    const usable = () => {
      const current = stateRef.current;
      return current?.supported && !current.busy && !current.loading ? current : undefined;
    };
    const handlers: [string, EventListener][] = [
      [
        "cmux-acpmux-permissionRetry",
        () => {
          if (usable()?.uncertain) actionsRef.current.onRetry();
        },
      ],
      [
        "cmux-acpmux-permissionRevoke",
        () => {
          const current = usable();
          if (current?.chatAllowance && current.ready !== false && !current.uncertain) actionsRef.current.onRevoke();
        },
      ],
      [
        "cmux-acpmux-permissionRefresh",
        () => {
          if (usable()?.error) actionsRef.current.onRefresh();
        },
      ],
    ];
    let listening = false;
    const attach = () => {
      if (listening) return;
      listening = true;
      for (let i = 0; i < handlers.length; i += 1) {
        const [eventName, handler] = handlers[i]!;
        window.addEventListener(eventName, handler);
      }
    };
    const detach = () => {
      if (!listening) return;
      listening = false;
      for (let i = 0; i < handlers.length; i += 1) {
        const [eventName, handler] = handlers[i]!;
        window.removeEventListener(eventName, handler);
      }
    };
    if (!isPageHidden()) attach();
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else attach();
    });
    return () => {
      stopVisibility();
      detach();
    };
  }, [enabled]);
  const { reading, failed } = permissionReading(state);
  const active = enabled && attached;
  const { stillTrying } = useAutoRetry(
    active && failed ? state?.error : undefined,
    () => actionsRef.current.onRefresh(),
    { busy: active && (!!state?.loading || !!state?.busy) },
  );
  return active && reading && stillTrying;
}
