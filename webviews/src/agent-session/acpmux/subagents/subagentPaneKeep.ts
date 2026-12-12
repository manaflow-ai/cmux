// A pane opened on a subagent (`subagent:<id>` reveal, subagentPanes.ts) shows that subagent, never
// its parent chat, whatever the link does. On a loaded Mac the page's chat goes away and comes back:
// a dropped socket, an attach that timed out or was refused, a reopen that failed (direct.ts sets
// the selected session to none, then selects the chat again). The page closes a subagent's view on
// every chat change (App.tsx `subagentChat`), and the reveal was taken once, so the pane came back
// on the chat: Leo, 2026-12-11, "only displaying the original gui chat right now instead of the
// subagent's transcript at super high load".

/// The subagent a subagent pane keeps showing across a chat change, or undefined to show the chat.
/// `shown`: the subagent it shows now (or still waits to show); `home`: the chat that subagent
/// showed under (undefined before it first showed); `next`: the chat the page shows now.
///
/// - no chat yet (the link went away): keep it, the pane waits on its subagent;
/// - its own chat back, or the first chat it shows under: keep it;
/// - another chat: the reader moved there (a "Subagent of" link, a harness switch), show that chat.
export function keptPaneSubagent(
  shown: string | undefined,
  home: string | undefined,
  next: string | undefined,
): string | undefined {
  if (shown === undefined) return undefined;
  if (next === undefined || home === undefined || next === home) return shown;
  return undefined;
}

/// Wait before reading a subagent's own records again after a failed read (`attempt` failures so
/// far): a loaded daemon gets room, the pane never stays on a dead read.
export function ownLogRetryDelay(attempt: number): number {
  return Math.min(1_000 * 2 ** Math.max(0, attempt - 1), 15_000);
}
