// The permission mode picked for a new chat whose first send starts it on a Cloud machine (the chat
// composer with Cloud picked). The chip shows it (`AcpmuxSnapshot.cloudStartMode`) and that send
// carries it to the machine (`CloudStart.mode`), which starts the chat in it when the machine is the
// person's own (cmux-tui agent_session_start.rs). Leo, 2026-11-10: "but shouldnt the user be allowed
// to just go through with stuff?". One page holds one pick; every Cloud send from it carries it.
// Each pick is also Cloud's last one (newChatMode.ts, the bucket Cloud and Auto share, cmux#57157): a
// page that holds none, such as the next workspace's, tab's or split's, starts on it.
import { useSyncExternalStore } from "react";

import { cloudStartAgent } from "./harnessModes";
import { newChatModeFor, rememberNewChatMode, useNewChatMode } from "./newChatMode";

type Pick = { harness: string | undefined; mode: string };

let held: Pick | undefined;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
/// One subscribe for every render: a new one each render made React resubscribe on every commit.
function subscribeListeners(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

const getHeldSnapshot = (): Pick | undefined => held;

function emit() {
  if (listeners.size === 0) return;
  if (listeners.size === 1) {
    listeners.values().next().value!();
    return;
  }
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

/** Holds `mode` as the pick for the next Cloud start on `harness`. */
export function holdCloudModePick(harness: string | undefined, mode: string): void {
  const unchanged = held !== undefined && held.harness === harness && held.mode === mode;
  rememberNewChatMode("cloud", harness, mode);
  if (unchanged) return;
  held = { harness, mode };
  emit();
}

/** The held pick's mode for `harness`, else Cloud's last pick for it; none when neither names one.
 *  Pass `rememberedMode` (from `useNewChatModes`, `null` when none) to keep an open page isolated
 *  from another tab's later localStorage writes. */
export function cloudModePickFor(
  pick: Pick | undefined,
  harness: string | undefined,
  rememberedMode?: string | null,
): string | undefined {
  if (pick && pick.harness === harness) return pick.mode;
  return rememberedMode !== undefined ? (rememberedMode ?? undefined) : newChatModeFor("cloud", harness);
}

/** The Cloud send's `mode` for `harness`. The pick stays held: a send that is refused, held for a
 * check or a sign-in, or retried goes again in the same mode. A start that opens its chat closes
 * this page, and a pick on another harness or a move back to this Mac never applies it. */
export function cloudStartModePick(harness: string | undefined, rememberedMode?: string | null): { mode?: string } {
  const mode = cloudModePickFor(held, harness, rememberedMode);
  return mode ? { mode } : {};
}

/** Drops this page's pick: a page another tab adopts (App.tsx adoption). Cloud's last pick stays, so
 * the adopting tab starts on it. */
export function clearCloudModePick(): void {
  if (held === undefined) return;
  held = undefined;
  emit();
}

/** The mode a Cloud start on `harness` from this page goes in (`cloudModePickFor`), drawn again when
 * this page holds a pick or any page remembers one. */
export function useCloudModePick(harness: string | undefined): string | undefined {
  const pick = useSyncExternalStore(subscribeListeners, getHeldSnapshot, getHeldSnapshot);
  const remembered = useNewChatMode("cloud", harness);
  return pick && pick.harness === harness ? pick.mode : remembered;
}

/** What a Cloud send says about its agent for a chat the composer shows on `harness`: the harness
 * and model when the machine runs that agent, else neither (the machine starts its default, Claude,
 * which the Mode chip names: cloudStartAgent), and the mode picked on the chip either way. */
export function cloudSendAgent(
  family: string | undefined,
  harness: string,
  model: string | undefined,
  cloudOnly = false,
  rememberedMode?: string | null,
): { harness?: string; model?: string; mode?: string; cloudOnly?: true } {
  const mode = cloudModePickFor(held, harness, rememberedMode);
  const agent = cloudStartAgent(family, harness);
  const out: { harness?: string; model?: string; mode?: string; cloudOnly?: true } = {};
  if (agent.named) {
    // The agent the machine runs: a Mac-only profile (claude-sr2) starts its base agent there, with its model.
    out.harness = agent.harness ?? harness;
    if (model) out.model = model;
  }
  if (mode) out.mode = mode;
  if (cloudOnly) out.cloudOnly = true;
  return out;
}
