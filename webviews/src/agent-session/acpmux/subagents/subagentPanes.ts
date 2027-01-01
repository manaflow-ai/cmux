// Subagents in agent panes of their own, right of the chat (cx-1933q). The app opens them
// (`chat.subagentPane {subagent, focus}`, AgentSubagentPanes.swift): a tab on the chat's own
// session, in a new split right of the chat or below the newest subagent pane, that opens on the
// subagent's view (a `revealTurn` of `subagent:<id>`). A host that opens none (the gallery, the
// floating chat, an older app) shows the subagent in this pane instead.
//
// A subagent the person opens (a group line, a card or Session Info row, the agents pill, a "Sent
// to" chip) opens in its pane right of the chat, whatever the switch says (Leo, 2026-11-02: "WHEN I
// OPEN A SUBAGENT IT SHOULD GO TO THE RIGHT SPLIT AREA"); the chat's pane and its Session Info stay
// on the chat. Only a host that opens no pane shows it in the chat's own pane.
//
// The summary card's switch (kept in localStorage, off by default) governs the opens nobody asked
// for: while it is on, a chat pane opens a pane by itself for each subagent its chat starts while
// the pane shows it. It is off by default: agent work starts many subagents, and a split for each
// crowded the workspace. The subagents a chat already had when the pane first showed it open none:
// they are history.
import { useEffect, useRef, useSyncExternalStore } from "react";
import type { AcpmuxRow } from "../model";
import type { Subagent } from "./subagentFold";
import { foreignHarness } from "./agentIdentityModel";
import { subagentsIn } from "./subagentRows";
import type { SenderIconBadge } from "./senderIconLook";

/// The `revealTurn` prefix that opens a pane on a subagent's view.
export const SUBAGENT_REVEAL = "subagent:";

/// The subagent a reveal names, or undefined for a turn.
export const revealedSubagent = (value: string) =>
  value.startsWith(SUBAGENT_REVEAL) ? value.slice(SUBAGENT_REVEAL.length) || undefined : undefined;

/// The subagent reveal a page's handshake opens the pane on: the app's open (`revealTurn`, the tab's
/// first page only) first; for a fresh page (never a reconnect, which keeps what it shows), the subagent
/// its wake state says the released page showed (`woken`), else the one the host says this tab's last
/// page showed (`shown`: handshake `subagentPane`, AgentPaneShownSubagent.swift), so a page built again
/// while it shows (a crash, a reload) never comes back as the chat. Undefined for a chat's own pane.
export function paneReveal(revealTurn: unknown, fresh?: { woken?: string; shown?: unknown }): string | undefined {
  if (typeof revealTurn === "string" && revealedSubagent(revealTurn) !== undefined) return revealTurn;
  const id = fresh?.woken || (typeof fresh?.shown === "string" ? fresh.shown : undefined);
  return id ? SUBAGENT_REVEAL + id : undefined;
}

const KEY = "cmux.acpmux.subagentPanes";
/// A subagent that started this long before the pane showed its chat still counts as new: the
/// snapshot that names it can trail its start.
const HISTORY_SLACK_MS = 3_000;
const listeners = new Set<() => void>();
const EMPTY_PARAMS: Record<string, unknown> = {};
const read = () => {
  try {
    return globalThis.localStorage?.getItem(KEY) === "on";
  } catch {
    return false;
  }
};

const setAutoOpen = (next: boolean) => {
  try {
    const store = globalThis.localStorage;
    if (store) {
      if (next) {
        if (store.getItem(KEY) !== "on") store.setItem(KEY, "on");
      } else if (store.getItem(KEY) !== null) store.removeItem(KEY);
    }
  } catch {
    // No storage: the choice holds until the page reloads.
  }
  if (listeners.size === 0) return;
  if (listeners.size === 1) {
    listeners.values().next().value!();
    return;
  }
  for (const listener of listeners) listener();
};

function subscribeAutoOpen(listener: () => void): () => void {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

/// Whether new subagents open in panes of their own (off unless turned on).
export function useAutoOpenSubagents(): [boolean, (on: boolean) => void] {
  const on = useSyncExternalStore(subscribeAutoOpen, read, read);
  return [on, setAutoOpen];
}

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;

function firstNonEmptyLine(text: string | undefined): string | undefined {
  if (!text) return undefined;
  const len = text.length;
  let start = 0;
  for (let i = 0; i <= len; i += 1) {
    if (i < len && text.charCodeAt(i) !== 10) continue;
    const trimmed = text.slice(start, i).trim();
    if (trimmed) return trimmed;
    start = i + 1;
  }
  return undefined;
}

/// The name subagent `agent`'s pane tab shows: its own, else its task (the Agent call's
/// description, its first line), else `fallback`, a plain "Subagent". Never the chat it came from
/// (Leo, 2026-11-22: "the metadata about provenance or whatever like subagent of something. we
/// shouldn't have those.").
export function subagentTabTitle(agent: Pick<Subagent, "id" | "name" | "task"> | undefined, fallback: string): string {
  const own = agent?.name?.trim();
  if (own && own !== agent?.id) return own;
  return firstNonEmptyLine(agent?.task) || fallback;
}

/// A pane's header: a chat's names the chat, renamable; a subagent's own pane names the subagent and
/// says whose it is (`of`, "Subagent of <chat>") beside the name, on the same one line, so its header
/// is as tall as a chat's (Leo, 2026-11-22: "it is prob ok to somehow denote the \"subagent of\"...
/// at the top i feel like"; SubagentHeaderOf.gallery.tsx).
export function paneHeading(
  subagent: { title: string; of?: string } | undefined,
  chat: { title: string },
): { title: string; of?: string; renamable: boolean } {
  if (subagent !== undefined)
    return subagent.of
      ? { title: subagent.title, of: subagent.of, renamable: false }
      : { title: subagent.title, renamable: false };
  return { title: chat.title, renamable: true };
}

/// The harness whose mark subagent `agent`'s row draws (SubagentDoneLine.tsx, the tray: AgentIdentity
/// with `foreignHarness`), or undefined for the subagent mark (`task.ai`). Its pane's tab draws the
/// same (`chat.subagentPane` / `chat.subagentShown` `mark`; SubagentTabTitles.swift `icon(ofTab:)`).
/// Leo, 2026-11-12, on a subagent tab with its chat's mark beside the row's sparkle: "ICON ISN'T THE
/// SAME".
export function subagentRowMark(
  agent: Pick<Subagent, "harness"> | undefined,
  chatHarness: string | undefined,
  badge: SenderIconBadge,
): string | undefined {
  return foreignHarness(agent?.harness, chatHarness, badge);
}

/// Asks the app for subagent `id`'s pane; false when it opened none. `title` is the subagent's own
/// name, which the pane's tab shows instead of the chat's (Leo 2026-10-30: "subagents shouldn't be
/// tab-named the exact same as the parent").
export async function openSubagentPane(
  call: Call,
  id: string,
  focus: boolean,
  title?: string,
  tone?: number,
  mark?: string,
  handOver?: unknown,
): Promise<boolean> {
  try {
    const params: Record<string, unknown> = { subagent: id, focus };
    if (title) params.title = title;
    if (tone !== undefined) params.tone = tone;
    if (mark) params.mark = mark;
    // The chat's tail, kept by the host before it opens the pane (tailCache.ts `TailHandOver`).
    if (handOver && typeof handOver === "object") params.handOver = handOver;
    const reply = await call("chat.subagentPane", params);
    return (reply as { opened?: unknown } | null)?.opened === true;
  } catch {
    return false;
  }
}

/// From a subagent's own pane, back to the chat (Lucas, 2026-11-06: "if it were opened as a split/through
/// the main chat, then clicking on it, should take them back to the chat they were in (close the
/// subagent tab, and bring them back to the open chat instead)"): the app focuses the chat tab that
/// opened this pane and closes this one (`chat.subagentBack`). False when it did neither (a pane no
/// chat opened, that chat's tab gone, an older app): the pane then shows the chat in place.
export async function backToOpeningChat(call: Call): Promise<boolean> {
  try {
    const reply = await call("chat.subagentBack", EMPTY_PARAMS);
    return (reply as { back?: unknown } | null)?.back === true;
  } catch {
    return false;
  }
}

/// Shows subagent `id` from the chat's pane in a pane of its own right of the chat: always when the
/// person asked (`focus`), and by itself (unfocused) only while `panes` (the switch) is on. A
/// subagent's pane (`inSubagentPane`) shows it in place, never in more panes. A host that opens no
/// pane shows it here (`here`) when the person asked. Settles once it has shown it.
export async function showSubagent(
  call: Call,
  id: string,
  focus: boolean,
  options: {
    panes: boolean;
    inSubagentPane: boolean;
    here: (id: string) => void;
    /// Runs before the pane is asked for; what it returns (the chat's tail, `TailHandOver`) rides on
    /// the request.
    beforeOpen?: () => unknown;
    title?: string;
    tone?: number;
    mark?: string;
  },
): Promise<void> {
  if (options.inSubagentPane) return options.here(id);
  if (!focus && !options.panes) return;
  const handOver = options.beforeOpen?.();
  const opened = await openSubagentPane(call, id, focus, options.title, options.tone, options.mark, handOver);
  if (!opened && focus) options.here(id);
}

/// Opens a pane for each subagent the chat `sessionId` starts from now on (its own, not nested
/// ones), while `enabled`.
export function useOpenNewSubagents(
  sessionId: string | undefined,
  rows: readonly AcpmuxRow[],
  views: Record<string, AcpmuxRow[]> | undefined,
  enabled: boolean,
  open: (id: string) => void,
  /// The snapshot's `clockOffsetMs`: this computer's clock minus the session's.
  clockOffset = 0,
) {
  // Per chat: when this pane first showed it, and the subagents already handled. A subagent that
  // started before that is history (its rows can come after the first snapshot).
  const seen = useRef<Map<string, { since: number; known: Set<string> }> | null>(null);
  useEffect(() => {
    if (!sessionId) return;
    let map = seen.current;
    if (!map) seen.current = map = new Map();
    let chat = map.get(sessionId);
    if (!chat) map.set(sessionId, (chat = { since: Date.now() - HISTORY_SLACK_MS, known: new Set() }));
    for (const agent of subagentsIn(rows, views).values()) {
      if (chat.known.has(agent.id)) continue;
      chat.known.add(agent.id);
      if (enabled && agent.parent === null && agent.state === "running" && agent.startedAt + clockOffset >= chat.since)
        open(agent.id);
    }
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- `open` changes each render; rows drive it
  }, [sessionId, rows, views, enabled, clockOffset]);
}
