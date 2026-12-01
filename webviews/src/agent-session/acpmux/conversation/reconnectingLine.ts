// Reconnecting state for a running turn's live line (Thinking.tsx, WorkingFor.tsx): when a chat
// draws a running turn from a kept tail awaiting attach or while the pane's link to its machine is
// down, say "Reconnecting to <machine>…" instead of ticking a stale "Waiting on the model" timer.
import { createContext } from "react";
import { reconnectingWordsKey } from "../composerStatusModel";
import type { Translate } from "../i18n";
import type { MachineLink } from "../machineLink";

/// Machine name ("Reconnecting to cloud-chats-5…"), `true` for the local agent service
/// ("Reconnecting…"), or `undefined` when live/connected. Primitive so the context value never
/// churns object identity across renders.
export type LiveReconnecting = string | true | undefined;

export const LiveReconnectingContext = createContext<LiveReconnecting>(undefined);

const MACHINE_LINK_DOWN = new Set(["reconnecting", "disconnected", "offline"]);

/// True while the pane is not live-attached to a chat that draws a running turn (kept mid-turn tail
/// awaiting attach, lost/reconnecting wire, unresponsive daemon request, or carrier link down),
/// unless the Cloud machine is paused at rest.
export function liveTurnLinkDown(state: {
  cloudAsleep: boolean;
  linkDown: boolean;
  connection: string;
  sessionId?: string;
  chatAttached?: boolean;
  isWorking: boolean;
  tailMidTurn?: boolean;
  daemonWaitingSince?: number;
  machineLink: MachineLink | null;
}): boolean {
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

export function reconnectingLabel(t: Translate, reconnecting: Exclude<LiveReconnecting, undefined>): string {
  return typeof reconnecting === "string"
    ? t(reconnectingWordsKey(true), { subject: reconnecting })
    : t(reconnectingWordsKey(false));
}
