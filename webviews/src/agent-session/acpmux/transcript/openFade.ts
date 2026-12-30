// The fade a chat read cold opens with, for both transcript lists (VirtualTranscript.tsx, list/AnchoredList.tsx).
import { useCallback, useLayoutEffect, useState } from "react";
import { prefersReducedMotion } from "../../../ui/mediaQuery";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { MOTION_MS } from "../../../motion/scale.generated";
import { motionToken } from "../../../ui/motion/motionTokens";
import { entranceAllowed } from "../../shared/pageReveal";
import { DATE, LIVE_THINKING, THINKING, WORKED, WORKING } from "../conversation/turns";
import type { AcpmuxRow } from "../model";

/// Longest a cold-opened chat takes to fade in (Leo 2026-10-21: "a fast fade in").
const CHAT_OPEN_FADE_MS = 150; // motion-allow: ceiling on the host's fade-in token (micro, 120 ms)

/// Fades in a cold-opened chat's transcript over the host's fade-in token (motion scale's micro
/// step), at most CHAT_OPEN_FADE_MS: opacity only, from the frame rows first draw. None when motion
/// is off or the token is 0 (Reduce Motion, ui.animationSpeed off), or the page is away (entranceAllowed).
export function fadeInOpenedChat(node: HTMLElement | null): Animation | undefined {
  const doc = node?.ownerDocument;
  const view = doc?.defaultView;
  if (!node || !doc || !view || typeof node.animate !== "function" || isPageHidden(doc) || !entranceAllowed(doc))
    return undefined;
  if (prefersReducedMotion(view)) return undefined;
  const root = doc.documentElement;
  const token = motionToken(root, "--agent-motion-in", doc);
  const value = Number.parseFloat(token);
  const asked = !token || !Number.isFinite(value) ? MOTION_MS.micro : token.endsWith("ms") ? value : value * 1000;
  const duration = Math.min(asked, CHAT_OPEN_FADE_MS);
  if (!(duration > 0)) return undefined;
  const animation = node.animate([{ opacity: 0 }, { opacity: 1 }], {
    duration,
    easing: motionToken(root, "--agent-ease-out", doc) || "ease-out",
  });
  if (typeof doc.addEventListener === "function") {
    let stopVisibility: (() => void) | undefined;
    const clearVisibility = () => {
      stopVisibility?.();
      stopVisibility = undefined;
      animation.removeEventListener?.("finish", clearVisibility);
      animation.removeEventListener?.("cancel", clearVisibility);
    };
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden) return;
      clearVisibility();
      animation.cancel();
    }, doc);
    animation.addEventListener?.("finish", clearVisibility);
    animation.addEventListener?.("cancel", clearVisibility);
    if (animation.finished && typeof animation.finished.then === "function") {
      void animation.finished.then(clearVisibility, clearVisibility);
    }
  }
  return animation;
}

export type OpenedState = {
  shown?: string;
  open: number;
  cold: boolean;
  forkSwitching: boolean;
};

/// Whether `rows` only contains pending prompt(s) and their live/date/header lines (a brand-new
/// chat whose first prompt is already on screen and must not fade out and back in).
export function isPendingOnlyTranscript(rows: readonly AcpmuxRow[]): boolean {
  if (rows.length === 0) return false;
  let hasPendingPrompt = false;
  for (const row of rows) {
    if (row.pending === true) {
      if (row.kind === "user") hasPendingPrompt = true;
      continue;
    }
    if (
      row.id === LIVE_THINKING ||
      row.kind === DATE ||
      row.kind === THINKING ||
      row.kind === WORKING ||
      (row.kind === WORKED && row.turnPhase === "running")
    ) {
      continue;
    }
    return false;
  }
  return hasPendingPrompt;
}

/// Computes the next cold-open fade state for `App.tsx`. Suppresses cold fade-in when:
/// - adopting a session from an empty/sessionless new chat (`""` or `undefined`),
/// - completing an in-place account/model-switch fork (`forkSwitching` was true on the prior chat),
/// - rows were drawn from a kept tail (`drewKeptTail`),
/// - rows are already on screen before `chatRead`, or the chat is fresh / pending-prompt-only.
export function nextOpenedState(
  current: OpenedState,
  input: {
    shownSessionId: string | undefined;
    drewKeptTail: boolean;
    chatRead: boolean;
    freshView: boolean;
    rows: readonly AcpmuxRow[];
    forkSwitching: boolean;
  },
): OpenedState {
  const { shownSessionId, drewKeptTail, chatRead, freshView, rows, forkSwitching } = input;
  const emptyOrPending = freshView || isPendingOnlyTranscript(rows);
  if (current.shown !== shownSessionId) {
    const hadSession = Boolean(current.shown);
    const hasSession = Boolean(shownSessionId);
    const alreadyShown = drewKeptTail || (chatRead && emptyOrPending) || (!chatRead && rows.length > 0);
    return {
      shown: shownSessionId,
      open: current.open + 1,
      cold: hadSession && hasSession && !current.forkSwitching && !alreadyShown,
      forkSwitching,
    };
  }
  if (current.cold && (drewKeptTail || (chatRead && emptyOrPending) || (!chatRead && rows.length > 0))) {
    return { ...current, cold: false, forkSwitching };
  }
  if (current.forkSwitching !== forkSwitching) {
    return { ...current, forkSwitching };
  }
  return current;
}

class OpenedStateHolder {
  value: OpenedState;

  constructor(initial: OpenedState) {
    this.value = initial;
  }

  commit(next: OpenedState): void {
    this.value = next;
  }

  clearCold(open: number): void {
    if (this.value.open === open && this.value.cold) {
      this.value = { ...this.value, cold: false };
    }
  }
}

/// Commit-only hook wrapper around `nextOpenedState` so switching chats computes the next cold-open
/// fade state on the first render pass with zero render-phase `setState` retries.
export function useOpenedState(input: {
  shownSessionId: string | undefined;
  drewKeptTail: boolean;
  chatRead: boolean;
  freshView: boolean;
  rows: readonly AcpmuxRow[];
  forkSwitching: boolean;
}): { opened: OpenedState; coldOpenShown: (open: number) => void } {
  const { shownSessionId, drewKeptTail, chatRead, freshView, rows, forkSwitching } = input;
  const [holder] = useState(
    () =>
      new OpenedStateHolder({
        shown: shownSessionId,
        open: 0,
        cold: false,
        forkSwitching,
      }),
  );
  const [coldClearedOpen, setColdClearedOpen] = useState<number | undefined>(undefined);
  const base =
    coldClearedOpen !== undefined && holder.value.open === coldClearedOpen && holder.value.cold
      ? { ...holder.value, cold: false }
      : holder.value;
  const opened = nextOpenedState(base, {
    shownSessionId,
    drewKeptTail,
    chatRead,
    freshView,
    rows,
    forkSwitching,
  });
  useLayoutEffect(() => {
    holder.commit(opened);
  }, [holder, opened]);
  const coldOpenShown = useCallback(
    (open: number) => {
      holder.clearCold(open);
      setColdClearedOpen((current) => (current === open ? current : open));
    },
    [holder],
  );
  return { opened, coldOpenShown };
}
