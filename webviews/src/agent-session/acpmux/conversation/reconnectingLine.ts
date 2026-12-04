// Reconnecting state for a running turn's live line (Thinking.tsx, WorkingFor.tsx): when a chat
// draws a running turn from a kept tail awaiting attach or while the pane's link to its machine is
// down, say "Reconnecting to <machine>… <why>" instead of ticking a stale "Waiting on the model" timer.
//
// A chat on this Mac never says it reconnects to this Mac (Leo, 2026-12-04: "idk why Reconnecting to
// [this Mac]... is appearing"): its acpmux is a local socket, so a slow attach or a request the busy
// daemon answers late is not a reconnect. Only a connect to this Mac's acpmux that really failed
// (`linkDown`) is, and the line names acpmux on this Mac and why.
import { createContext } from "react";
import { useLinkDownSaid } from "../afterDelay";
import { reconnectingWordsKey } from "../composerStatusModel";
import type { StringKey, Translate } from "../i18n";
import type { MachineLink } from "../machineLink";

/// Localized reconnecting label for the live thinking/working line ("Reconnecting to cloud-chats-5…
/// the connection dropped" or "Reconnecting…"), or `undefined` when live/connected or still within
/// the quiet bound. Primitive so the context value never churns object identity across renders.
export type LiveReconnecting = string | undefined;

export const LiveReconnectingContext = createContext<LiveReconnecting>(undefined);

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

/// Localized reconnecting copy for a running turn's live line, gated by `useLinkDownSaid`
/// (`LINK_DOWN_SAID_MS` = 10 s): undefined until the link has stayed down that long, so normal opens
/// and brief blips never show.
export function useLiveReconnectingLabel(
  state: LiveTurnLinkState & { machineName?: string },
  t: Translate,
): LiveReconnecting {
  const cause = liveTurnDownCause(state);
  const said = useLinkDownSaid(cause !== undefined, state.onThisMac ? undefined : state.daemonWaitingSince);
  if (!said || cause === undefined) return undefined;
  return liveReconnectingWords(cause, state.machineName, t);
}
