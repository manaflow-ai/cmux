// A variant's held requests (`pendingCalls`, format.ts): the agent pane host never answers them, so the page
// stays in the loading state it draws while one is out (ChatLoading.gallery.ts). Apart from agentPane.ts,
// which imports the whole pane, so a test reads the rule alone.
import type { AgentPaneVariant } from "../format";

/** Whether a variant holds METHOD's request pending: the page waits on it for the whole shot. */
export function holds(state: Pick<AgentPaneVariant, "pendingCalls">, method: string | undefined): boolean {
  return method !== undefined && (state.pendingCalls?.includes(method) ?? false);
}
