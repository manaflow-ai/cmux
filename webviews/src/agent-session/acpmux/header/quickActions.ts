import { useSyncExternalStore } from "react";

/// The chat header's quick actions (the buttons left of the Sources summary and "..." menu): which ones show,
/// in which order, and whether each one toggles its panel or opens another copy. This is the one model
/// the header reads (ChatHeaderTools). The default copies T3 Chat and ChatGPT: every button toggles,
/// so a second click closes what the first one opened. By default only the most-used show (Changes,
/// Terminal, Browser; Leo 2026-10-12: about four buttons with "..."). Browser always opens a blank
/// browser: it opened the chat's local page, a dev build's Tag Opener link among them
/// (https://github.com/manaflow-ai/cmux/issues/49623). Preview, [+] New tab, Files and Split Down stay
/// off until the person shows them here; Preview, New tab, Files and Split Down fold into the top of
/// the "..." chat menu meanwhile, each while it applies.
///
/// The user customizes it in `agent-pane/layout.json` next to `cmux.json` (the file the App watches and
/// pushes through `applyCustomization`):
///
///     {"quickActions": [{"id": "terminal", "mode": "open"}, "browser"]}
///
/// A bare id takes the default mode. Unknown ids and repeats are dropped; `[]` shows no quick actions;
/// a missing or malformed list keeps the default.
///
/// The page decides nothing about a split: Terminal, Browser and Changes send their mode with the app
/// action (`pane.action {id, mode}`), and the App opens the panel or closes the one this button opened
/// (CmuxNextApp AgentChatSplitToggles). Changes owns the diff viewer of the chat's folder, beside it as
/// an agent's diff (cx-00n1, Claude Code desktop's diff toggle); it shows only while the chat has changes
/// or its diff is open (hidden, not disabled, cx-qom0). The last turn's changes are also in Sources.
/// Preview owns a browser tab beside the chat on the local page the chat's last turn started or
/// mentioned (its preview card's address); it shows only while there is one or its page is open.
///
/// Split Down owns a terminal under the chat (cx-kk7lm): with Terminal, the chat's Split Right, it is
/// the Split Right and Split Down every pane's toolbar has.
///
/// Files owns a tree of the chat's folder beside it (cx-p4rt).
///
/// `newTab` is ChatGPT's [+] New tab: it opens a New Tab page in a column right of the chat, and the
/// same button then reads Hide tabs, which hides the panes beside the chat (the App zooms the chat,
/// closing nothing) and shows them again. It always toggles; its mode is ignored.

export type QuickActionId = "terminal" | "splitDown" | "browser" | "changes" | "files" | "preview" | "newTab";
/// `toggle`: a second click closes the split the first one opened. `open`: every click opens another.
export type QuickActionMode = "toggle" | "open";
export interface QuickAction {
  readonly id: QuickActionId;
  readonly mode: QuickActionMode;
}

const ids: readonly QuickActionId[] = ["changes", "preview", "terminal", "splitDown", "browser", "files", "newTab"];
const ID_RANK = new Map<QuickActionId, number>(ids.map((id, index) => [id, index]));
/// Not shown until a person adds them (in the chat menu meanwhile).
/// Preview too (Leo 2026-10-20, "these buttons are kind of weird"): the chat's page is a "..." row.
const OFF_BY_DEFAULT: ReadonlySet<QuickActionId> = new Set(["preview", "newTab", "files", "splitDown"]);
const isId = (value: unknown): value is QuickActionId =>
  typeof value === "string" && ID_RANK.has(value as QuickActionId);
const isMode = (value: unknown): value is QuickActionMode => value === "toggle" || value === "open";

export const QUICK_ACTION_DEFAULTS: readonly QuickAction[] = ids
  .filter((id) => !OFF_BY_DEFAULT.has(id))
  .map((id) => ({ id, mode: "toggle" }));

/// `layout.quickActions` as the header's list, or the default when it is missing or not a list.
export function readQuickActions(layout: Record<string, unknown> | undefined): readonly QuickAction[] {
  const list = layout?.quickActions;
  if (!Array.isArray(list)) return QUICK_ACTION_DEFAULTS;
  const actions: QuickAction[] = [];
  const seen = new Set<QuickActionId>();
  for (let i = 0; i < list.length; i += 1) {
    const entry = list[i];
    if (typeof entry === "string") {
      if (!isId(entry) || seen.has(entry)) continue;
      seen.add(entry);
      actions.push({ id: entry, mode: "toggle" });
      continue;
    }
    const raw = entry as { id?: unknown; mode?: unknown } | null;
    if (!raw || !isId(raw.id) || seen.has(raw.id)) continue;
    seen.add(raw.id);
    actions.push({ id: raw.id, mode: isMode(raw.mode) ? raw.mode : "toggle" });
  }
  return actions;
}

let current: readonly QuickAction[] = QUICK_ACTION_DEFAULTS;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

/// The host pushed `layout.json` (or `{}` when it was removed): the header follows at once.
function sameQuickActions(a: readonly QuickAction[], b: readonly QuickAction[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i]!.id !== b[i]!.id || a[i]!.mode !== b[i]!.mode) return false;
  }
  return true;
}

export function configureQuickActions(layout: Record<string, unknown> | undefined): void {
  const next = readQuickActions(layout);
  if (sameQuickActions(next, current)) return;
  current = next;
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      return;
    }
  }
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};
const snapshot = () => current;

/// The quick action list now.
export const quickActions = (): readonly QuickAction[] => current;

/// The live quick action list.
export const useQuickActions = (): readonly QuickAction[] => useSyncExternalStore(subscribe, snapshot, snapshot);

/// Every quick action, in the default order (the right-click menu lists them all).
export const QUICK_ACTION_IDS: readonly QuickActionId[] = ids;

/// `list` with `id` shown or hidden. A shown one takes its default place among the ones shown,
/// in its default mode.
export function withShown(list: readonly QuickAction[], id: QuickActionId, shown: boolean): readonly QuickAction[] {
  if (!shown) {
    let out: QuickAction[] | undefined;
    for (let i = 0; i < list.length; i += 1) {
      const action = list[i]!;
      if (action.id === id) {
        if (!out) out = list.slice(0, i);
      } else if (out) {
        out.push(action);
      }
    }
    return out ?? list;
  }
  const rank = ID_RANK.get(id) ?? -1;
  let at = list.length;
  for (let i = 0; i < list.length; i += 1) {
    const action = list[i]!;
    if (action.id === id) return list;
    if (at === list.length && (ID_RANK.get(action.id) ?? -1) > rank) at = i;
  }
  const next = list.slice();
  next.splice(at, 0, { id, mode: "toggle" });
  return next;
}

/// `list` with `id` moved one place left (`-1`) or right (`1`); unchanged at either end.
export function withMoved(list: readonly QuickAction[], id: QuickActionId, by: -1 | 1): readonly QuickAction[] {
  let from = -1;
  for (let i = 0; i < list.length; i += 1) {
    if (list[i]!.id === id) {
      from = i;
      break;
    }
  }
  const to = from + by;
  if (from < 0 || to < 0 || to >= list.length) return list;
  const next = list.slice();
  const tmp = next[from]!;
  next[from] = next[to]!;
  next[to] = tmp;
  return next;
}

/// `list` with `id` toggling its panel or opening another on each click.
export function withMode(
  list: readonly QuickAction[],
  id: QuickActionId,
  mode: QuickActionMode,
): readonly QuickAction[] {
  let next: QuickAction[] | undefined;
  for (let i = 0; i < list.length; i += 1) {
    const action = list[i]!;
    if (action.id === id && action.mode !== mode) {
      if (!next) next = list.slice();
      next[i] = { id, mode };
    }
  }
  return next ?? list;
}
