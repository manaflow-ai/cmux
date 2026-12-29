// The chat header's top-right layouts (Debug Settings `agentChat.topRight.consolidate`,
// CmuxNextAgentPane AgentPaneTopRightLayout): the top-right thunderdome's consolidate-and-morph
// direction (Leo 2026-11-05: "the top right icons and what they do and when they appear"). The
// pure part: which layout the App asked for, which panes this chat opened most recently, the
// glyph the morph control wears, and the dock's sections. TopRightLayouts.tsx draws them.
import type { HeaderQuickTool } from "./headerQuickTools";
import type { QuickActionId } from "./quickActions";

/// `row` is today's row of buttons; the rest replace it only while chosen.
export type TopRightLayout = "row" | "morph" | "tabStrip" | "dock";

export const TOP_RIGHT_LAYOUTS: readonly TopRightLayout[] = ["row", "morph", "tabStrip", "dock"];

/// The App's value, or undefined for anything else (an older App sends none: the page keeps its own).
export function readTopRightLayout(value: unknown): TopRightLayout | undefined {
  return value === "row" || value === "morph" || value === "tabStrip" || value === "dock" ? value : undefined;
}

/// How many panes the dock remembers.
const RECENT_LIMIT = 6;
const EMPTY_RECENT: readonly QuickActionId[] = [];

let recent: readonly QuickActionId[] = EMPTY_RECENT;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  if (listeners.size === 0) return;
  listenersSnapshot ??= Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

/// The panes this chat's header opened, most recent first (one page is one chat).
export const recentPanes = (): readonly QuickActionId[] => recent;

export function subscribeRecentPanes(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/// A header pick ran `id`: it moves to the front.
export function notePaneOpened(id: QuickActionId): void {
  if (recent[0] === id) return;
  const next: QuickActionId[] = [id];
  for (let i = 0; i < recent.length && next.length < RECENT_LIMIT; i += 1) {
    const other = recent[i]!;
    if (other !== id) next.push(other);
  }
  recent = next;
  notifyListeners();
}

/// Tests and the gallery start from no history.
export function resetRecentPanes(ids: readonly QuickActionId[] = EMPTY_RECENT): void {
  recent = ids.length > 0 ? ids.slice(0, RECENT_LIMIT) : EMPTY_RECENT;
  notifyListeners();
}

/// The open panes (pressed tools), the most recently picked first; a pane opened some other way
/// (its own tab, a shortcut) follows in the header's order.
export function openTools(tools: readonly HeaderQuickTool[], order: readonly QuickActionId[]): HeaderQuickTool[] {
  const pressed: Array<{ tool: HeaderQuickTool; rank: number }> = [];
  let orderRank: Map<QuickActionId, number> | undefined;
  for (let i = 0; i < tools.length; i += 1) {
    const tool = tools[i]!;
    if (!tool.pressed) continue;
    if (!orderRank && order.length > 0) {
      orderRank = new Map();
      for (let j = 0; j < order.length; j += 1) {
        const id = order[j]!;
        if (!orderRank.has(id)) orderRank.set(id, j);
      }
    }
    const at = orderRank?.get(tool.id);
    pressed.push({ tool, rank: at === undefined ? order.length + i : at });
  }
  if (pressed.length > 1) pressed.sort((a, b) => a.rank - b.rank);
  const out: HeaderQuickTool[] = [];
  for (let i = 0; i < pressed.length; i += 1) out.push(pressed[i]!.tool);
  return out;
}

/// The glyph the morph control wears: the pane picked last that is still open, else none (the
/// control's own glyph). The icon you click becomes the control, as it becomes the pane's tab.
export function morphFace(
  tools: readonly HeaderQuickTool[],
  order: readonly QuickActionId[],
): HeaderQuickTool | undefined {
  let orderRank: Map<QuickActionId, number> | undefined;
  let best: HeaderQuickTool | undefined;
  let bestRank = Number.POSITIVE_INFINITY;
  for (let i = 0; i < tools.length; i += 1) {
    const tool = tools[i]!;
    if (!tool.pressed) continue;
    if (!orderRank && order.length > 0) {
      orderRank = new Map();
      for (let j = 0; j < order.length; j += 1) {
        const id = order[j]!;
        if (!orderRank.has(id)) orderRank.set(id, j);
      }
    }
    const at = orderRank?.get(tool.id);
    const rank = at === undefined ? order.length + i : at;
    if (rank < bestRank) {
      bestRank = rank;
      best = tool;
    }
  }
  return best;
}

export interface DockSections {
  /// Open beside the chat now; a pick closes a toggle's pane, as its button does.
  open: HeaderQuickTool[];
  /// Opened from this header before and closed since, most recent first.
  recent: HeaderQuickTool[];
  /// Everything else, in the header's order.
  more: HeaderQuickTool[];
}

/// The dock's menu: open panes first, then recent ones, then the rest (a browser's recent tabs).
export function dockSections(tools: readonly HeaderQuickTool[], order: readonly QuickActionId[]): DockSections {
  const open = openTools(tools, order);
  const shown = new Set<QuickActionId>();
  for (let i = 0; i < open.length; i += 1) shown.add(open[i]!.id);
  const byId = new Map<QuickActionId, HeaderQuickTool>();
  for (let i = 0; i < tools.length; i += 1) {
    const tool = tools[i]!;
    if (!byId.has(tool.id)) byId.set(tool.id, tool);
  }
  const recentTools: HeaderQuickTool[] = [];
  for (let i = 0; i < order.length; i += 1) {
    const id = order[i]!;
    if (shown.has(id)) continue;
    const tool = byId.get(id);
    if (tool) {
      recentTools.push(tool);
      shown.add(id);
    }
  }
  const more: HeaderQuickTool[] = [];
  for (let i = 0; i < tools.length; i += 1) {
    const tool = tools[i]!;
    if (!shown.has(tool.id)) more.push(tool);
  }
  return { open, recent: recentTools, more };
}
