// Reconnecting state for a running turn's live line (Thinking.tsx, WorkingFor.tsx): when a chat
// draws a running turn from a kept tail awaiting attach or while the pane's link to its machine is
// down, say "Reconnecting to <machine>…" instead of ticking a stale "Waiting on the model" timer.
import { createContext } from "react";
import { useLinkDownSaid } from "../afterDelay";
import { reconnectingWordsKey } from "../composerStatusModel";
import type { Translate } from "../i18n";
import type { MachineLink } from "../machineLink";

/// Localized reconnecting label for the live thinking/working line ("Reconnecting to cloud-chats-5…"
/// or "Reconnecting…"), or `undefined` when live/connected or still within the quiet bound.
/// Primitive so the context value never churns object identity across renders.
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
};

/// True while the pane is not live-attached to a chat that draws a running turn (kept mid-turn tail
/// awaiting attach, lost/reconnecting wire, unresponsive daemon request, or carrier link down),
/// unless the Cloud machine is paused at rest.
export function liveTurnLinkDown(state: LiveTurnLinkState): boolean {
  if (state.cloudAsleep) return false;
  const wireDown =
    state.linkDown ||
    state.connection === "disconnected" ||
    state.connection === "failed" ||
    state.connection.startsWith("connecting:");
  const unattachedMidTurn =
    state.sessionId !== undefined && state.chatAttached !== true && (state.tailMidTurn === true || state.isWorking);
  const daemonUnresponsive = state.daemonWaitingSince !== undefined;
  const carrierDown = state.machineLink !== null && MACHINE_LINK_DOWN.has(state.machineLink.link);
  return wireDown || unattachedMidTurn || daemonUnresponsive || carrierDown;
}

/// Localized reconnecting copy for a running turn's live line, gated by `useLinkDownSaid`
/// (`LINK_DOWN_SAID_MS` = 10 s): undefined until the link has stayed down that long, so normal opens
/// and brief blips never show.
export function useLiveReconnectingLabel(
  state: LiveTurnLinkState & { machineName?: string },
  t: Translate,
): LiveReconnecting {
  const down = liveTurnLinkDown(state);
  const said = useLinkDownSaid(down, state.daemonWaitingSince);
  if (!said) return undefined;
  return state.machineName
    ? t(reconnectingWordsKey(true), { subject: state.machineName })
    : t(reconnectingWordsKey(false));
}
