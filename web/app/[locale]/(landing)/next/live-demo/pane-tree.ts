import {
  DEFAULT_DEMO_MODEL,
  GLASS_DIFF_LINES,
  MODEL_CATALOG,
  PRIME_DIFF_LINES,
  type BrowserTabKind,
  type ChatMessage,
  type DemoWorkspace,
  type DiffLine,
  type ModelOption,
} from "./interactive-data";

export type TabKind = "chat" | "browser" | "terminal" | "newtab";

export type PaneTab = {
  id: string;
  kind: TabKind;
  title: string;
  agentProvider?: ModelOption["provider"];
  browserTab?: BrowserTabKind;
  messages?: ChatMessage[];
  diffLines?: DiffLine[];
  promptMode?: boolean;
  typedCommand?: string;
  /** A typed address the preview has no page for (BrowserPane shows a card). */
  browserUrl?: string;
  /** Pages behind and ahead of this browser tab, for the toolbar arrows. */
  browserBack?: BrowserStop[];
  browserForward?: BrowserStop[];
};

export type BrowserStop = { browserTab: BrowserTabKind; browserUrl?: string };

export type PaneLeaf = {
  type: "pane";
  id: string;
  tabs: PaneTab[];
  activeTabId: string;
};

export type SplitBranch = {
  type: "split";
  id: string;
  axis: "horizontal" | "vertical";
  ratio: number;
  first: LayoutNode;
  second: LayoutNode;
};

export type LayoutNode = PaneLeaf | SplitBranch;

export type DropZone = "tabbar" | "center" | "left" | "right" | "top" | "bottom";

/** Synthetic drop target ID for splitting the entire workspace along an outer edge. */
export const ROOT_DROP_PANE_ID = "__workspace-root__";

let idCounter = 100;
export function nextLayoutId(prefix: string): string {
  idCounter += 1;
  return `${prefix}-${idCounter}`;
}

export function createNewTabItem(id?: string): PaneTab {
  return {
    id: id ?? nextLayoutId("tab"),
    kind: "newtab",
    title: "New Tab",
  };
}

export function createBrowserTabItem(browserTab: BrowserTabKind, id?: string): PaneTab {
  const title =
    browserTab === "github-pr"
      ? "PR #418 · rate-limit"
      : browserTab === "x-home"
        ? "Home / X"
        : "Pull requests";
  return {
    id: id ?? nextLayoutId("tab"),
    kind: "browser",
    title,
    browserTab,
  };
}

export function createTerminalTabItem(
  title = "zsh",
  diffLines: DiffLine[] = PRIME_DIFF_LINES,
  id?: string,
  opts?: { promptMode?: boolean; typedCommand?: string },
): PaneTab {
  return {
    id: id ?? nextLayoutId("tab"),
    kind: "terminal",
    title,
    diffLines,
    ...(opts?.promptMode ? { promptMode: true, typedCommand: opts.typedCommand ?? "" } : {}),
  };
}

export function createChatTabItem(
  title: string,
  messages: ChatMessage[],
  id?: string,
  agentProvider: ModelOption["provider"] = "claude",
): PaneTab {
  return {
    id: id ?? nextLayoutId("tab"),
    kind: "chat",
    title,
    agentProvider,
    messages,
  };
}

/** Build the default pixel-matched 3-pane layout (or single New Tab pane) for a workspace. */
export function createWorkspaceLayout(ws: DemoWorkspace): LayoutNode {
  if (ws.kind === "newtab") {
    const tab = createNewTabItem(`nt-${ws.id}`);
    return {
      type: "pane",
      id: `pane-nt-${ws.id}`,
      tabs: [tab],
      activeTabId: tab.id,
    };
  }

  const wsProvider =
    MODEL_CATALOG.find((m) => m.id === ws.modelId)?.provider ?? DEFAULT_DEMO_MODEL.provider;
  const chatTab = createChatTabItem(ws.chatTabTitle, ws.messages, `chat-${ws.id}`, wsProvider);
  const ghTab = createBrowserTabItem("github-pr", `br-gh-${ws.id}`);
  const xTab = createBrowserTabItem("x-home", `br-x-${ws.id}`);
  const activeBrId = ws.browserTab === "x-home" ? xTab.id : ghTab.id;
  const termTab = createTerminalTabItem("zsh", ws.diffLines, `term-${ws.id}`);

  const rightSplit: SplitBranch = {
    type: "split",
    id: `split-r-${ws.id}`,
    axis: "vertical",
    ratio: 0.535,
    first: {
      type: "pane",
      id: `pane-browser-${ws.id}`,
      tabs: [ghTab, xTab],
      activeTabId: activeBrId,
    },
    second: {
      type: "pane",
      id: `pane-term-${ws.id}`,
      tabs: [termTab],
      activeTabId: termTab.id,
    },
  };

  return {
    type: "split",
    id: `split-root-${ws.id}`,
    axis: "horizontal",
    ratio: 0.505,
    first: {
      type: "pane",
      id: `pane-chat-${ws.id}`,
      tabs: [chatTab],
      activeTabId: chatTab.id,
    },
    second: rightSplit,
  };
}

export function countPanes(node: LayoutNode): number {
  if (node.type === "pane") return 1;
  return countPanes(node.first) + countPanes(node.second);
}

export function findPane(node: LayoutNode, paneId: string): PaneLeaf | null {
  if (node.type === "pane") return node.id === paneId ? node : null;
  return findPane(node.first, paneId) ?? findPane(node.second, paneId);
}

export function findPaneByTabId(node: LayoutNode, tabId: string): PaneLeaf | null {
  if (node.type === "pane") return node.tabs.some((t) => t.id === tabId) ? node : null;
  return findPaneByTabId(node.first, tabId) ?? findPaneByTabId(node.second, tabId);
}

export function mapPanes(node: LayoutNode, fn: (pane: PaneLeaf) => PaneLeaf): LayoutNode {
  if (node.type === "pane") return fn(node);
  return {
    ...node,
    first: mapPanes(node.first, fn),
    second: mapPanes(node.second, fn),
  };
}

export function selectTabInPane(root: LayoutNode, paneId: string, tabId: string): LayoutNode {
  return mapPanes(root, (p) => (p.id === paneId ? { ...p, activeTabId: tabId } : p));
}

export function addTabToPane(root: LayoutNode, paneId: string, tab: PaneTab): LayoutNode {
  return mapPanes(root, (p) =>
    p.id === paneId ? { ...p, tabs: [...p.tabs, tab], activeTabId: tab.id } : p,
  );
}

export function updateTabInPane(
  root: LayoutNode,
  paneId: string,
  tabId: string,
  updater: (tab: PaneTab) => PaneTab,
): LayoutNode {
  return mapPanes(root, (p) => {
    if (p.id !== paneId) return p;
    return {
      ...p,
      tabs: p.tabs.map((t) => (t.id === tabId ? updater(t) : t)),
    };
  });
}

export function updateSplitRatio(root: LayoutNode, splitId: string, ratio: number): LayoutNode {
  if (root.type === "pane") return root;
  const clamped = Math.max(0.22, Math.min(0.78, ratio));
  if (root.id === splitId) {
    return { ...root, ratio: clamped };
  }
  return {
    ...root,
    first: updateSplitRatio(root.first, splitId, clamped),
    second: updateSplitRatio(root.second, splitId, clamped),
  };
}

/** How many panes sit side by side along `axis` inside `node`. */
function spanAlong(node: LayoutNode, axis: "horizontal" | "vertical"): number {
  if (node.type !== "split" || node.axis !== axis) return 1;
  return spanAlong(node.first, axis) + spanAlong(node.second, axis);
}

/**
 * Equal panes after a split, a drop or a close, as cmux NEXT lays them out:
 * every run of same-axis splits shares its length evenly, so a third column
 * makes three thirds instead of a half and two quarters.
 */
export function equalizeSplits(node: LayoutNode): LayoutNode {
  if (node.type !== "split") return node;
  const first = equalizeSplits(node.first);
  const second = equalizeSplits(node.second);
  const a = spanAlong(first, node.axis);
  const b = spanAlong(second, node.axis);
  return { ...node, first, second, ratio: a / (a + b) };
}

function removeTabAndCollapse(
  node: LayoutNode,
  paneId: string,
  tabId: string,
): { node: LayoutNode | null; removed: PaneTab | null } {
  if (node.type === "pane") {
    if (node.id !== paneId) return { node, removed: null };
    const idx = node.tabs.findIndex((t) => t.id === tabId);
    if (idx === -1) return { node, removed: null };
    const removed = node.tabs[idx];
    const remaining = node.tabs.filter((t) => t.id !== tabId);
    if (remaining.length === 0) {
      return { node: null, removed };
    }
    const nextActive =
      node.activeTabId === tabId
        ? remaining[Math.min(idx, remaining.length - 1)].id
        : node.activeTabId;
    return { node: { ...node, tabs: remaining, activeTabId: nextActive }, removed };
  }

  const left = removeTabAndCollapse(node.first, paneId, tabId);
  if (left.removed) {
    if (!left.node) return { node: node.second, removed: left.removed };
    return { node: { ...node, first: left.node }, removed: left.removed };
  }
  const right = removeTabAndCollapse(node.second, paneId, tabId);
  if (right.removed) {
    if (!right.node) return { node: node.first, removed: right.removed };
    return { node: { ...node, second: right.node }, removed: right.removed };
  }
  return { node, removed: null };
}

export function closeTabInPane(root: LayoutNode, paneId: string, tabId: string): LayoutNode {
  const pane = findPane(root, paneId);
  if (!pane) return root;
  // Never leave a workspace with zero panes: closing the very last tab opens a fresh New Tab.
  if (countPanes(root) === 1 && pane.tabs.length <= 1) {
    const fresh = createNewTabItem();
    return { ...pane, tabs: [fresh], activeTabId: fresh.id };
  }
  const res = removeTabAndCollapse(root, paneId, tabId);
  if (!res.node) return root;
  return countPanes(res.node) === countPanes(root) ? res.node : equalizeSplits(res.node);
}

function insertTabAtRoot(
  node: LayoutNode,
  tab: PaneTab,
  zone: Exclude<DropZone, "center" | "tabbar">,
  ids?: { paneId: string; splitId: string },
): LayoutNode {
  const newPane: PaneLeaf = {
    type: "pane",
    id: ids?.paneId ?? nextLayoutId("pane"),
    tabs: [tab],
    activeTabId: tab.id,
  };
  const axis: "horizontal" | "vertical" =
    zone === "left" || zone === "right" ? "horizontal" : "vertical";
  const placeFirst = zone === "left" || zone === "top";
  return {
    type: "split",
    id: ids?.splitId ?? nextLayoutId("split"),
    axis,
    ratio: 0.5,
    first: placeFirst ? newPane : node,
    second: placeFirst ? node : newPane,
  };
}

function insertTabAtTarget(
  node: LayoutNode,
  targetPaneId: string,
  tab: PaneTab,
  zone: DropZone,
  insertIndex?: number,
  ids?: { paneId: string; splitId: string },
): LayoutNode {
  if (targetPaneId === ROOT_DROP_PANE_ID) {
    if (zone === "center" || zone === "tabbar") return node;
    return insertTabAtRoot(node, tab, zone, ids);
  }
  if (node.type === "pane") {
    if (node.id !== targetPaneId) return node;
    if (zone === "center" || zone === "tabbar") {
      const idx =
        insertIndex === undefined
          ? node.tabs.length
          : Math.max(0, Math.min(node.tabs.length, insertIndex));
      return {
        ...node,
        tabs: [...node.tabs.slice(0, idx), tab, ...node.tabs.slice(idx)],
        activeTabId: tab.id,
      };
    }
    const newPane: PaneLeaf = {
      type: "pane",
      id: ids?.paneId ?? nextLayoutId("pane"),
      tabs: [tab],
      activeTabId: tab.id,
    };
    const axis: "horizontal" | "vertical" =
      zone === "left" || zone === "right" ? "horizontal" : "vertical";
    const placeFirst = zone === "left" || zone === "top";
    return {
      type: "split",
      id: ids?.splitId ?? nextLayoutId("split"),
      axis,
      ratio: 0.5,
      first: placeFirst ? newPane : node,
      second: placeFirst ? node : newPane,
    };
  }
  return {
    ...node,
    first: insertTabAtTarget(node.first, targetPaneId, tab, zone, insertIndex, ids),
    second: insertTabAtTarget(node.second, targetPaneId, tab, zone, insertIndex, ids),
  };
}

/**
 * Move any tab from sourcePaneId onto targetPaneId:
 * - tabbar: reorder within the same pane or insert at an exact slot in another pane's tab strip
 * - center: merge into the target pane's tab strip
 * - left/right/top/bottom: create a live split right where the outline preview showed
 */
export function moveTabWithDrop(
  root: LayoutNode,
  sourcePaneId: string,
  tabId: string,
  targetPaneId: string,
  zone: DropZone,
  insertIndex?: number,
): LayoutNode {
  const sourcePane = findPane(root, sourcePaneId);
  if (!sourcePane) return root;
  if (sourcePaneId === targetPaneId) {
    if (zone === "tabbar") {
      if (sourcePane.tabs.length <= 1) return root;
      const tab = sourcePane.tabs.find((t) => t.id === tabId);
      if (!tab) return root;
      const remaining = sourcePane.tabs.filter((t) => t.id !== tabId);
      const idx =
        insertIndex === undefined
          ? remaining.length
          : Math.max(0, Math.min(remaining.length, insertIndex));
      const reordered = [...remaining.slice(0, idx), tab, ...remaining.slice(idx)];
      return mapPanes(root, (p) =>
        p.id === sourcePaneId ? { ...p, tabs: reordered, activeTabId: tab.id } : p,
      );
    }
    if (zone === "center" || sourcePane.tabs.length <= 1) return root;
  }
  if (targetPaneId === ROOT_DROP_PANE_ID && (zone === "center" || zone === "tabbar")) {
    return root;
  }
  const { node: pruned, removed } = removeTabAndCollapse(root, sourcePaneId, tabId);
  if (!pruned || !removed) return root;
  if (targetPaneId !== ROOT_DROP_PANE_ID && !findPane(pruned, targetPaneId)) return root;
  const next = insertTabAtTarget(pruned, targetPaneId, removed, zone, insertIndex);
  // A tab moved between existing panes keeps the sizes; a new split or a pane
  // that emptied out re-shares the space evenly.
  const reshaped = zone !== "center" && zone !== "tabbar";
  return reshaped || countPanes(next) !== countPanes(root) ? equalizeSplits(next) : next;
}

export type NormalizedRect = {
  x: number;
  y: number;
  w: number;
  h: number;
};

export type DropPreviewFrames = {
  target: NormalizedRect;
  companions: Array<{ id: string; rect: NormalizedRect }>;
  /** Center drops target the pane body below its 42px tab bar; edge drops span the full pane cell. */
  targetBelowTabbar?: boolean;
};

const PREVIEW_PANE_ID = "__drop-preview__";
const PREVIEW_SPLIT_ID = "__drop-preview-split__";

export function computePaneRects(
  node: LayoutNode,
  bounds: NormalizedRect = { x: 0, y: 0, w: 1, h: 1 },
  out: Record<string, NormalizedRect> = {},
): Record<string, NormalizedRect> {
  if (node.type === "pane") {
    out[node.id] = bounds;
    return out;
  }
  if (node.axis === "horizontal") {
    const w1 = bounds.w * node.ratio;
    computePaneRects(node.first, { x: bounds.x, y: bounds.y, w: w1, h: bounds.h }, out);
    computePaneRects(
      node.second,
      { x: bounds.x + w1, y: bounds.y, w: bounds.w - w1, h: bounds.h },
      out,
    );
  } else {
    const h1 = bounds.h * node.ratio;
    computePaneRects(node.first, { x: bounds.x, y: bounds.y, w: bounds.w, h: h1 }, out);
    computePaneRects(
      node.second,
      { x: bounds.x, y: bounds.y + h1, w: bounds.w, h: bounds.h - h1 },
      out,
    );
  }
  return out;
}

function rectMoved(a: NormalizedRect | undefined, b: NormalizedRect): boolean {
  if (!a) return true;
  return (
    Math.abs(a.x - b.x) +
      Math.abs(a.y - b.y) +
      Math.abs(a.w - b.w) +
      Math.abs(a.h - b.h) >
    0.002
  );
}

function isNoOpSolePaneSplit(
  root: LayoutNode,
  sourcePaneId: string,
  afterRects: Record<string, NormalizedRect>,
  target: NormalizedRect,
): boolean {
  const equalizedBefore = computePaneRects(equalizeSplits(root));
  if (rectMoved(equalizedBefore[sourcePaneId], target)) return false;
  for (const [id, rect] of Object.entries(afterRects)) {
    if (id === PREVIEW_PANE_ID) continue;
    if (rectMoved(equalizedBefore[id], rect)) return false;
  }
  return true;
}

/**
 * Predict the exact post-drop frames for the highlight ring and every pane the split
 * resizes or moves (matching cmux NEXT's `finalLayoutPreview`).
 */
export function computeDropPreview(
  root: LayoutNode,
  sourcePaneId: string,
  tabId: string,
  targetPaneId: string,
  zone: DropZone,
): DropPreviewFrames | null {
  if (zone === "tabbar") return null;
  const sourcePane = findPane(root, sourcePaneId);
  if (!sourcePane) return null;
  if (sourcePaneId === targetPaneId && (zone === "center" || sourcePane.tabs.length <= 1)) {
    return null;
  }
  const beforeRects = computePaneRects(root);
  if (zone === "center") {
    if (targetPaneId === ROOT_DROP_PANE_ID) return null;
    const target = beforeRects[targetPaneId];
    return target ? { target, companions: [], targetBelowTabbar: true } : null;
  }

  const { node: pruned, removed } = removeTabAndCollapse(root, sourcePaneId, tabId);
  if (!pruned || !removed) return null;
  if (targetPaneId !== ROOT_DROP_PANE_ID && !findPane(pruned, targetPaneId)) return null;
  const inserted = insertTabAtTarget(pruned, targetPaneId, removed, zone, undefined, {
    paneId: PREVIEW_PANE_ID,
    splitId: PREVIEW_SPLIT_ID,
  });
  const after = equalizeSplits(inserted);
  const afterRects = computePaneRects(after);
  const target = afterRects[PREVIEW_PANE_ID];
  if (!target) return null;
  if (sourcePane.tabs.length <= 1 && isNoOpSolePaneSplit(root, sourcePaneId, afterRects, target)) {
    return null;
  }

  const companions: Array<{ id: string; rect: NormalizedRect }> = [];
  for (const [id, rect] of Object.entries(afterRects)) {
    if (id === PREVIEW_PANE_ID) continue;
    if (rectMoved(beforeRects[id], rect)) {
      companions.push({ id, rect });
    }
  }
  return { target, companions };
}

/** Split a new tab directly beside targetPaneId (used by toolbar split buttons). */
export function splitPaneWithTab(
  root: LayoutNode,
  targetPaneId: string,
  tab: PaneTab,
  zone: Exclude<DropZone, "center" | "tabbar">,
): LayoutNode {
  return equalizeSplits(insertTabAtTarget(root, targetPaneId, tab, zone));
}

/**
 * Compute cmux NEXT's PaneDropZone from pointer coordinates inside a pane rect.
 * Over the tab bar (top headerPx) -> tabbar (reorders or inserts at cursor slot).
 * Outer 28% edges of the pane body -> left / right / top / bottom split half.
 * Middle 44% -> center (merge tab into pane).
 */
export function computeDropZone(
  clientX: number,
  clientY: number,
  rect: DOMRect,
  headerPx = 42,
): DropZone {
  const relY = clientY - rect.top;
  if (relY <= headerPx) return "tabbar";
  const bodyH = Math.max(1, rect.height - headerPx);
  const nx = Math.max(0, Math.min(1, (clientX - rect.left) / Math.max(1, rect.width)));
  const ny = Math.max(0, Math.min(1, (relY - headerPx) / bodyH));

  const edge = 0.28;
  const dLeft = nx;
  const dRight = 1 - nx;
  const dTop = ny;
  const dBottom = 1 - ny;
  const minDist = Math.min(dLeft, dRight, dTop, dBottom);

  if (minDist > edge) return "center";
  if (minDist === dLeft) return "left";
  if (minDist === dRight) return "right";
  if (minDist === dTop) return "top";
  return "bottom";
}

export function activeBrowserTabInTree(node: LayoutNode): BrowserTabKind | null {
  if (node.type === "pane") {
    const active = node.tabs.find((t) => t.id === node.activeTabId);
    if (active?.kind === "browser" && active.browserTab) return active.browserTab;
    return null;
  }
  return activeBrowserTabInTree(node.first) ?? activeBrowserTabInTree(node.second);
}

export function defaultSampleDiff(isGlass: boolean): DiffLine[] {
  return isGlass ? GLASS_DIFF_LINES : PRIME_DIFF_LINES;
}
