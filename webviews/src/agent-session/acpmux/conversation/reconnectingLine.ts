// Reconnecting state for a running turn's live line (Thinking.tsx, WorkingFor.tsx): when a chat
// draws a running turn from a kept tail awaiting attach or while the pane's link to its machine is
// down, say "Reconnecting to <machine>… <why>" instead of ticking a stale "Waiting on the model" timer.
//
// A chat on this Mac never says it reconnects to this Mac (Leo, 2026-12-04: "idk why Reconnecting to
// [this Mac]... is appearing"): its acpmux is a local socket, so a slow attach or a request the busy
// daemon answers late is not a reconnect. Only a connect to this Mac's acpmux that really failed
// (`linkDown`) is, and the line names cmux on this Mac and why.
//
// The line never says it reconnects when nothing does (cmux#74023: a Cloud chat read "Reconnecting to
// cloud-chats-11…" for hours while the app's link had ended for good and its machine's daemon kept
// crashing). A machine the app knows paused says it is asleep and, once a send or a keystroke woke it,
// that it is waking; a link on its way says how long it has tried; a link the app ended, or one down
// past ``LIVE_LINK_DEADLINE_MS``, says it cannot reach the machine, why, and when the app tries again
// on its own (AgentPaneMachineLink.swift `EndedLinkRetry`): never a Retry the person must click.
import { createContext, useEffect, useMemo, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useLinkDownSaid } from "../afterDelay";
import { reconnectingWordsKey } from "../composerStatusModel";
import { PEER_LINK_DEADLINE_MS } from "../hostLine";
import type { StringKey, Translate } from "../i18n";
import type { MachineLink } from "../machineLink";
import { formatDuration } from "./turns";

/// Localized reconnecting label for the live thinking/working line ("Reconnecting to cloud-chats-5…
/// the connection dropped" or "Reconnecting…"), or `undefined` when live/connected or still within
/// the quiet bound. Primitive so the context value never churns object identity across renders.
export type LiveReconnecting = string | undefined;

export const LiveReconnectingContext = createContext<LiveReconnecting>(undefined);

/// What the live line shows beside its words (LiveLinkLine.tsx): `since`, when the link went down, for
/// the elapsed time of a link still on its way; `failed` for a link that ended (the line says why it
/// cannot reach the machine, without the shimmer of something on its way), with `retryAt`, when the
/// app connects it again, as a countdown in `retryWords` (`liveLinkRetryWords`).
/// `detail` is why the link ended, the failed line's tooltip.
export type LiveLinkProgress = {
  since?: number;
  failed?: boolean;
  retryAt?: number;
  retryWords?: (leftMs: number) => string;
  detail?: string;
};

export const LiveLinkProgressContext = createContext<LiveLinkProgress | undefined>(undefined);

/// How long a link may stay on its way before the line stops saying it reconnects and says it cannot
/// reach the machine, with Retry: hostLine.ts's same two minutes, after which the pane says a peer is
/// gone (a slow link is never a failure before it).
export const LIVE_LINK_DEADLINE_MS = PEER_LINK_DEADLINE_MS;

/// The app's machine statuses (`SidebarMachine.Status`) of a link that ended and waits for a Connect:
/// the app retries nothing on its own, so the line must not say it reconnects.
const LINK_ENDED_STATUSES = new Set(["failed", "disconnected", "unreachable"]);

const MACHINE_LINK_DOWN = new Set(["reconnecting", "disconnected", "offline"]);

export type LiveTurnLinkState = {
  cloudAsleep: boolean;
  linkDown: boolean;
  connection: string;
  sessionId?: string;
  chatAttached?: boolean;
  isWorking: boolean;
  tailMidTurn?: boolean;
  daemonWaitingSince?: number;
  machineLink: MachineLink | null;
  /// The chat runs on this Mac's own acpmux (not a peer's, SSH or Cloud): only a failed connect to
  /// that daemon (`linkDown`) is a reconnect.
  onThisMac?: boolean;
  /// A send or a keystroke woke the chat's paused Cloud machine and its wake is on its way
  /// (cloudWake.ts): the line says the machine is asleep and that it wakes it.
  waking?: boolean;
};

/// Why the live line says it reconnects, in the order the line names it:
/// - `thisMac`: a connect to this Mac's acpmux failed (a chat on this Mac; nothing else counts there),
/// - `linkLost`: the pane's wire dropped, failed or is connecting again, or the machine's carrier link is down,
/// - `notAnswering`: a request went unanswered past its probe,
/// - `notAttached`: the pane draws a running turn it has not attached to yet.
export type LiveTurnDownCause = "thisMac" | "linkLost" | "notAnswering" | "notAttached";

/// Why the pane is not live-attached to a chat that draws a running turn, or undefined while it is
/// (and while its Cloud machine is paused at rest). A chat on this Mac answers only `thisMac`.
export function liveTurnDownCause(state: LiveTurnLinkState): LiveTurnDownCause | undefined {
  if (state.cloudAsleep) return undefined;
  if (state.onThisMac) return state.linkDown ? "thisMac" : undefined;
  const wireDown =
    state.linkDown ||
    state.connection === "disconnected" ||
    state.connection === "failed" ||
    state.connection.startsWith("connecting:");
  const carrierDown = state.machineLink !== null && MACHINE_LINK_DOWN.has(state.machineLink.link);
  if (wireDown || carrierDown) return "linkLost";
  if (state.daemonWaitingSince !== undefined) return "notAnswering";
  const unattachedMidTurn =
    state.sessionId !== undefined && state.chatAttached !== true && (state.tailMidTurn === true || state.isWorking);
  return unattachedMidTurn ? "notAttached" : undefined;
}

/// True while the live line would say it reconnects (`liveTurnDownCause`).
export function liveTurnLinkDown(state: LiveTurnLinkState): boolean {
  return liveTurnDownCause(state) !== undefined;
}

const WHY_WORDS: Record<Exclude<LiveTurnDownCause, "thisMac">, StringKey> = {
  linkLost: "liveLine.reconnecting.linkLost",
  notAnswering: "liveLine.reconnecting.notAnswering",
  notAttached: "liveLine.reconnecting.notAttached",
};

/// The live line's words for `cause`: this Mac's acpmux by name, another machine by its name with
/// why, else the bare agent-service words.
export function liveReconnectingWords(cause: LiveTurnDownCause, machineName: string | undefined, t: Translate): string {
  if (cause === "thisMac") return t("liveLine.reconnecting.thisMac");
  if (!machineName) return t(reconnectingWordsKey(false));
  return t(WHY_WORDS[cause], { subject: machineName });
}

/// What the live line says about the chat's machine link (cmux#74023):
/// - `waking`: its Cloud machine is asleep and a send or a keystroke is waking it (or the app resumes it),
/// - `reconnecting`: the link is down and on its way back (`cause` says why),
/// - `failed`: the link ended and the app retries nothing on its own (a link status that waits for a
///   Connect), or it has been down past ``LIVE_LINK_DEADLINE_MS``; `detail` is the app's reason.
export type LiveLinkLine =
  | { kind: "waking" }
  | { kind: "reconnecting"; cause: LiveTurnDownCause }
  | { kind: "failed"; detail?: string };

/// The live line's link state, from the facts the pane has and how long the link has been down
/// (`downForMs`, undefined while it is up). Undefined: the line says nothing about the link.
export function liveLinkLine(state: LiveTurnLinkState, downForMs: number | undefined): LiveLinkLine | undefined {
  const link = state.machineLink;
  // A paused Cloud machine at rest says nothing (the chat rests on it); one a send woke says so.
  if (state.cloudAsleep) return state.waking ? { kind: "waking" } : undefined;
  if (!state.onThisMac && link?.status === "resuming") return { kind: "waking" };
  const cause = liveTurnDownCause(state);
  if (cause === undefined) return undefined;
  if (cause === "thisMac") return { kind: "reconnecting", cause };
  const ended =
    link !== null && link.link === "offline" && link.status !== undefined && LINK_ENDED_STATUSES.has(link.status);
  if (ended || (downForMs !== undefined && downForMs >= LIVE_LINK_DEADLINE_MS)) {
    return link?.detail ? { kind: "failed", detail: link.detail } : { kind: "failed" };
  }
  return { kind: "reconnecting", cause };
}

/// The live line's words for `line` on machine `machineName`.
export function liveLinkWords(line: LiveLinkLine, machineName: string | undefined, t: Translate): string {
  switch (line.kind) {
    case "waking":
      return machineName ? t("liveLine.waking", { subject: machineName }) : t("liveLine.waking.unnamed");
    case "failed":
      // Why (the app's reason, which names a click the app now makes itself) is the line's tooltip.
      return machineName ? t("liveLine.unreachable", { subject: machineName }) : t("liveLine.unreachable.unnamed");
    case "reconnecting":
      return liveReconnectingWords(line.cause, machineName, t);
  }
}

/// The failed line's countdown to the app's own retry, `leftMs` from now ("Retrying in 25s", then
/// "Retrying…" in its last second).
export function liveLinkRetryWords(leftMs: number, t: Translate): string {
  return leftMs >= 1000 ? t("liveLine.retryingIn", { time: formatDuration(leftMs) }) : t("liveLine.retrying");
}

/// Whether the live line says `line` now. A waking machine shows at once: a send or the app woke it,
/// and the line says it wakes. A link on its way and one the app ended show once the link has been down
/// the shared bound (`said`: `useLinkDownSaid`, LINK_DOWN_SAID_MS), so a link the app ends and connects
/// again within it never shows (connection-state-with-no-action-or-bound: neither has a person action).
export function liveLinkShows(line: LiveLinkLine | undefined, said: boolean): boolean {
  return line !== undefined && (line.kind === "waking" || said);
}

/// When the current stretch of `down` began: the earliest of when the pane saw it go down and
/// acpmux's `since`, kept until the link is up again. Undefined while up.
function useDownSince(down: boolean, since: number | undefined): number | undefined {
  const [start, setStart] = useState<number | undefined>(undefined);
  if (!down && start !== undefined) setStart(undefined);
  const startRef = useRef<number | undefined>(undefined);
  useEffect(() => {
    if (!down) {
      startRef.current = undefined;
      return;
    }
    const now = Date.now();
    const next = Math.min(startRef.current ?? now, since !== undefined && since <= now ? since : now);
    startRef.current = next;
    setStart(next);
  }, [down, since]);
  return down ? start : undefined;
}

/// True once `start` is `ms` in the past: one timer per stretch, nothing at idle.
function usePast(start: number | undefined, ms: number): boolean {
  const [past, setPast] = useState(false);
  if (start === undefined && past) setPast(false);
  useEffect(() => {
    if (start === undefined) return;
    const now = Date.now();
    const dueAt = start + ms;
    if (dueAt <= now) {
      setPast(true);
      return;
    }
    setPast(false);
    let timer: ReturnType<typeof setTimeout> | undefined;
    let unsubscribe: (() => void) | undefined;
    let done = false;
    const clear = () => {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
    };
    const stop = () => {
      done = true;
      clear();
      unsubscribe?.();
      unsubscribe = undefined;
    };
    const finish = () => {
      timer = undefined;
      if (done) return;
      stop();
      setPast(true);
    };
    const arm = (at: number) => {
      if (done || timer !== undefined) return;
      const left = dueAt - at;
      if (left <= 0) {
        finish();
        return;
      }
      // timeout: link-down elapsed deadline timer; hibernates while hidden.
      timer = setTimeout(finish, left);
    };
    if (!isPageHidden()) arm(now);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (done) return;
        if (hidden) clear();
        else arm(Date.now());
      });
    }
    return stop;
  }, [start, ms]);
  return start !== undefined && past;
}

/// The live line's link words and progress: the words for the live line's context
/// (`LiveReconnectingContext`), and `progress` for its time or Retry (`LiveLinkProgressContext`).
export type LiveLinkShown = { label: LiveReconnecting; progress: LiveLinkProgress | undefined };

/// Localized link copy for a running turn's live line. A link on its way and a link the app ended are
/// gated by `useLinkDownSaid` (`LINK_DOWN_SAID_MS` = 10 s), so normal opens, brief blips and a link the
/// app ends and connects again never show (`liveLinkShows`); a waking machine shows at once.
export function useLiveReconnectingLabel(
  state: LiveTurnLinkState & { machineName?: string },
  t: Translate,
): LiveLinkShown {
  const cause = liveTurnDownCause(state);
  const since = state.onThisMac ? undefined : state.daemonWaitingSince;
  const said = useLinkDownSaid(cause !== undefined, since);
  const downSince = useDownSince(cause !== undefined, since);
  const pastDeadline = usePast(downSince, LIVE_LINK_DEADLINE_MS);
  const line = liveLinkLine(state, downSince === undefined ? undefined : pastDeadline ? LIVE_LINK_DEADLINE_MS : 0);
  const shows = liveLinkShows(line, said);
  const label = shows && line ? liveLinkWords(line, state.machineName, t) : undefined;
  const failed = shows && line?.kind === "failed";
  const progressSince = shows && line?.kind === "reconnecting" && line.cause !== "thisMac" ? downSince : undefined;
  const retryAt = failed ? state.machineLink?.retryAt : undefined;
  const detail = failed && line?.kind === "failed" ? line.detail : undefined;
  const progress = useMemo<LiveLinkProgress | undefined>(() => {
    if (failed) {
      const out: { failed: true; retryAt?: number; retryWords?: (leftMs: number) => string; detail?: string } = {
        failed: true,
      };
      if (retryAt !== undefined) {
        out.retryAt = retryAt;
        out.retryWords = (leftMs: number) => liveLinkRetryWords(leftMs, t);
      }
      if (detail) out.detail = detail;
      return out;
    }
    return progressSince !== undefined ? { since: progressSince } : undefined;
  }, [failed, retryAt, detail, progressSince, t]);
  return { label, progress };
}
