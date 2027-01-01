"use client";

import { useEffect, useRef, useState, type PointerEvent as ReactPointerEvent, type RefObject } from "react";
import type { DragHoverTarget } from "./pane-renderer";
import {
  computeDropPreview,
  computeDropZone,
  countPanes,
  findPane,
  ROOT_DROP_PANE_ID,
  type DropZone,
  type LayoutNode,
  type PaneTab,
} from "./pane-tree";

export type RailDragState = {
  sourcePaneId: string;
  targetPaneId: string;
  tab: PaneTab;
  insertIndex: number;
  railLeft: number;
  dragOffsetX: number;
  tabWidth: number;
  siblingOffsets: Record<string, number>;
};

export type ActiveTabDrag = {
  sourcePaneId: string;
  tab: PaneTab;
  x: number;
  y: number;
  rail: RailDragState | null;
};

type TabMetric = {
  id: string;
  domLeft: number;
  width: number;
};

type TabDragSession = {
  kind: "tab";
  pointerId: number;
  sourcePaneId: string;
  tab: PaneTab;
  startX: number;
  startY: number;
  grabOffsetX: number;
  tabWidth: number;
  sourceTabs: TabMetric[];
  sourceOwnLeft: number;
  railPaneId: string;
  railInsertIndex: number;
  activated: boolean;
  wasInRail: boolean;
};

type DividerDragSession = {
  kind: "divider";
  pointerId: number;
  splitId: string;
  axis: "horizontal" | "vertical";
  splitRect: DOMRect;
};

type DragSessionRef = TabDragSession | DividerDragSession;

type Params = {
  stageRef: RefObject<HTMLDivElement | null>;
  scale: number;
  activeLayout: LayoutNode | null;
  onUserInteract: () => void;
  onActivateTab: (paneId: string, tabId: string) => void;
  onCommitDrop: (
    sourcePaneId: string,
    tabId: string,
    targetPaneId: string,
    zone: DragHoverTarget["zone"],
    insertIndex?: number,
  ) => void;
  onResizeSplit: (splitId: string, ratio: number) => void;
};

const TAB_BAR_PAD_L = 4;
const TAB_BAR_GAP = 3;

function readTabMetrics(tabbarEl: HTMLElement): TabMetric[] {
  return Array.from(tabbarEl.querySelectorAll<HTMLElement>(".cm-tab[data-tab-id]")).map((el) => ({
    id: el.dataset.tabId ?? "",
    domLeft: el.offsetLeft,
    width: el.offsetWidth,
  }));
}

function readOtherTabMetrics(
  sess: TabDragSession,
  paneId: string,
  tabbarEl: HTMLElement,
): { ownMetric: TabMetric | undefined; others: TabMetric[] } {
  const domMetrics = readTabMetrics(tabbarEl);
  const isSourcePane = paneId === sess.sourcePaneId;
  const ownMetric = domMetrics.find((m) => m.id === sess.tab.id);
  const metrics = isSourcePane && !ownMetric ? sess.sourceTabs : domMetrics;
  return { ownMetric, others: metrics.filter((m) => m.id !== sess.tab.id) };
}

function getTabbarPadLeft(tabbarEl: HTMLElement): number {
  const parsed = Number.parseFloat(getComputedStyle(tabbarEl).paddingLeft);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : TAB_BAR_PAD_L;
}

function findHoveredRailPane(
  stage: HTMLElement,
  sess: TabDragSession,
  clientX: number,
  clientY: number,
  scale: number,
): { paneEl: HTMLElement; paneId: string; tabbarEl: HTMLElement; barRect: DOMRect } | null {
  const panes = stage.querySelectorAll<HTMLElement>("[data-pane-id]");
  for (const paneEl of panes) {
    const paneId = paneEl.dataset.paneId;
    const tabbarEl = paneEl.querySelector<HTMLElement>(".cm-tabbar");
    if (!paneId || !tabbarEl) continue;
    const barRect = tabbarEl.getBoundingClientRect();
    const isCurrentRail = sess.wasInRail && sess.railPaneId === paneId;
    const topPad = isCurrentRail ? 6 * scale : 0;
    const botPad = isCurrentRail ? 12 * scale : 0;
    if (clientY < barRect.top - topPad || clientY > barRect.bottom + botPad) continue;
    const padL = getTabbarPadLeft(tabbarEl);
    const { others } = readOtherTabMetrics(sess, paneId, tabbarEl);
    const lastSlotLeft = padL + widthBefore(others, others.length);
    const railMaxX = Math.min(tabbarEl.clientWidth, lastSlotLeft + sess.tabWidth + 24);
    const localX = (clientX - barRect.left) / scale;
    if (localX >= padL - 8 && localX <= railMaxX) {
      return { paneEl, paneId, tabbarEl, barRect };
    }
  }
  return null;
}

function widthBefore(others: TabMetric[], count: number): number {
  let total = 0;
  for (let i = 0; i < count; i += 1) {
    total += others[i].width + TAB_BAR_GAP;
  }
  return total;
}

function resolveRailInsertIndex(
  sess: TabDragSession,
  targetPaneId: string,
  others: TabMetric[],
  railLeft: number,
  pointerBarX: number,
  padL: number,
): number {
  if (sess.railPaneId !== targetPaneId) {
    let cursorX = padL;
    let idx = 0;
    for (const tab of others) {
      if (pointerBarX > cursorX + tab.width / 2) idx += 1;
      cursorX += tab.width + TAB_BAR_GAP;
    }
    sess.railPaneId = targetPaneId;
    sess.railInsertIndex = idx;
    return idx;
  }

  let idx = Math.max(0, Math.min(others.length, sess.railInsertIndex));
  const dragRight = railLeft + sess.tabWidth;

  // Symmetric edge-crossing swap: works for any unequal tab widths with a 4px anti-jitter deadband.
  while (idx < others.length) {
    const nextStart = padL + widthBefore(others, idx) + sess.tabWidth + TAB_BAR_GAP;
    if (dragRight > nextStart + others[idx].width / 2) {
      idx += 1;
    } else {
      break;
    }
  }
  while (idx > 0) {
    const prevStart = padL + widthBefore(others, idx - 1);
    if (railLeft < prevStart + others[idx - 1].width / 2) {
      idx -= 1;
    } else {
      break;
    }
  }

  sess.railInsertIndex = idx;
  return idx;
}

function buildRailDrag(
  sess: TabDragSession,
  targetPaneId: string,
  tabbarEl: HTMLElement,
  barRect: DOMRect,
  clientX: number,
  scale: number,
): RailDragState {
  const { ownMetric, others } = readOtherTabMetrics(sess, targetPaneId, tabbarEl);
  const isSourcePane = targetPaneId === sess.sourcePaneId;
  const padL = getTabbarPadLeft(tabbarEl);
  const barW = tabbarEl.clientWidth;
  const actionsEl = tabbarEl.querySelector<HTMLElement>(".cm-tabbar-actions");
  const rightReserved = actionsEl ? actionsEl.offsetWidth + 10 : TAB_BAR_PAD_L;
  const barMaxLeft = Math.max(padL, barW - rightReserved - sess.tabWidth);
  const lastSlotLeft = padL + widthBefore(others, others.length);
  const maxLeft = Math.min(barMaxLeft, lastSlotLeft + 12);
  const pointerBarX = (clientX - barRect.left) / scale;
  const rawLeft = pointerBarX - sess.grabOffsetX;
  const railLeft = Math.max(padL, Math.min(maxLeft, rawLeft));

  const insertIndex = resolveRailInsertIndex(sess, targetPaneId, others, railLeft, pointerBarX, padL);

  const siblingOffsets: Record<string, number> = {};
  let slotX = padL;
  for (let i = 0; i < others.length; i += 1) {
    if (i === insertIndex) slotX += sess.tabWidth + TAB_BAR_GAP;
    const dx = Math.round(slotX - others[i].domLeft);
    if (dx !== 0) siblingOffsets[others[i].id] = dx;
    slotX += others[i].width + TAB_BAR_GAP;
  }

  const ownLeft = isSourcePane ? (ownMetric?.domLeft ?? sess.sourceOwnLeft) : 0;
  const dragOffsetX = isSourcePane ? Math.round(railLeft - ownLeft) : Math.round(railLeft);
  return {
    sourcePaneId: sess.sourcePaneId,
    targetPaneId,
    tab: sess.tab,
    insertIndex,
    railLeft: Math.round(railLeft),
    dragOffsetX,
    tabWidth: sess.tabWidth,
    siblingOffsets,
  };
}

function resolveOuterEdgeDropTarget(
  stage: HTMLElement,
  layout: LayoutNode,
  clientX: number,
  clientY: number,
  scale: number,
  sourcePaneId: string,
  tabId: string,
): DragHoverTarget | null {
  if (countPanes(layout) <= 1) return null;
  const wsEl = stage.querySelector<HTMLElement>(".cm-workspace-area");
  if (!wsEl) return null;
  const wsRect = wsEl.getBoundingClientRect();
  if (clientY < wsRect.top - 3 || clientY > wsRect.bottom + 3) return null;
  const edgePx = Math.min(64 * scale, wsRect.width * 0.12);
  let zone: "left" | "right" | null = null;
  if (clientX >= wsRect.right - edgePx && clientX <= wsRect.right + 4) {
    zone = "right";
  } else if (clientX >= wsRect.left - 4 && clientX <= wsRect.left + edgePx) {
    zone = "left";
  }
  if (!zone) return null;
  return computeDropPreview(layout, sourcePaneId, tabId, ROOT_DROP_PANE_ID, zone)
    ? { paneId: ROOT_DROP_PANE_ID, zone }
    : null;
}

function paneEdgeTouchesWorkspace(
  paneRect: DOMRect,
  wsRect: DOMRect | null,
  zone: DropZone,
): boolean {
  if (!wsRect) return false;
  if (zone === "left") return Math.abs(paneRect.left - wsRect.left) <= 4;
  if (zone === "right") return Math.abs(paneRect.right - wsRect.right) <= 4;
  if (zone === "top") return Math.abs(paneRect.top - wsRect.top) <= 4;
  if (zone === "bottom") return Math.abs(paneRect.bottom - wsRect.bottom) <= 4;
  return false;
}

function resolveBodyDropTarget(
  stage: HTMLElement,
  layout: LayoutNode,
  clientX: number,
  clientY: number,
  scale: number,
  sourcePaneId: string,
  tabId: string,
): DragHoverTarget | null {
  const outerTarget = resolveOuterEdgeDropTarget(
    stage,
    layout,
    clientX,
    clientY,
    scale,
    sourcePaneId,
    tabId,
  );
  if (outerTarget) return outerTarget;

  const wsRect = stage.querySelector<HTMLElement>(".cm-workspace-area")?.getBoundingClientRect() ?? null;
  const panes = stage.querySelectorAll<HTMLElement>("[data-pane-id]");
  for (const el of panes) {
    const rect = el.getBoundingClientRect();
    if (
      clientX < rect.left - 3 ||
      clientX > rect.right + 3 ||
      clientY < rect.top - 3 ||
      clientY > rect.bottom + 3
    ) {
      continue;
    }
    const paneId = el.dataset.paneId;
    if (!paneId) continue;
    const rawZone = computeDropZone(clientX, clientY, rect, 42 * scale);
    const zone: DropZone =
      rawZone === "tabbar"
        ? (clientX - rect.left) / Math.max(1, rect.width) >= 0.72
          ? "right"
          : "center"
        : rawZone;
    if (paneId === sourcePaneId) {
      const sourcePane = findPane(layout, sourcePaneId);
      if (!sourcePane || zone === "center") return null;
      if (sourcePane.tabs.length <= 1) {
        if (countPanes(layout) <= 1 || !paneEdgeTouchesWorkspace(rect, wsRect, zone)) return null;
        return computeDropPreview(layout, sourcePaneId, tabId, ROOT_DROP_PANE_ID, zone)
          ? { paneId: ROOT_DROP_PANE_ID, zone }
          : null;
      }
    }
    return computeDropPreview(layout, sourcePaneId, tabId, paneId, zone)
      ? { paneId, zone }
      : null;
  }
  return null;
}

/**
 * Pointer-driven tab rail reordering, live cross-split tab transfer, tear-off pane splitting,
 * and divider resize controller matched to cmux NEXT's native tab strip behavior.
 */
export function usePaneDrag({
  stageRef,
  scale,
  activeLayout,
  onUserInteract,
  onActivateTab,
  onCommitDrop,
  onResizeSplit,
}: Params) {
  const [activeDrag, setActiveDrag] = useState<ActiveTabDrag | null>(null);
  const [dropTarget, setDropTarget] = useState<DragHoverTarget | null>(null);

  const sessionRef = useRef<DragSessionRef | null>(null);
  const dropRef = useRef<DragHoverTarget | null>(null);
  const layoutRef = useRef<LayoutNode | null>(activeLayout);
  const scaleRef = useRef<number>(scale);
  const activateRef = useRef(onActivateTab);
  const commitRef = useRef(onCommitDrop);
  const resizeRef = useRef(onResizeSplit);

  useEffect(() => {
    layoutRef.current = activeLayout;
    scaleRef.current = scale || 1;
    activateRef.current = onActivateTab;
    commitRef.current = onCommitDrop;
    resizeRef.current = onResizeSplit;
  }, [activeLayout, scale, onActivateTab, onCommitDrop, onResizeSplit]);

  useEffect(() => {
    const clearDrag = () => {
      sessionRef.current = null;
      dropRef.current = null;
      setActiveDrag(null);
      setDropTarget(null);
    };

    const onPointerUp = (e: PointerEvent) => {
      const sess = sessionRef.current;
      if (!sess || e.pointerId !== sess.pointerId) return;
      if (sess.kind === "tab" && sess.activated && dropRef.current) {
        commitRef.current(
          sess.sourcePaneId,
          sess.tab.id,
          dropRef.current.paneId,
          dropRef.current.zone,
          dropRef.current.insertIndex,
        );
      }
      clearDrag();
    };

    const onPointerCancel = (e: PointerEvent) => {
      const sess = sessionRef.current;
      if (!sess || e.pointerId !== sess.pointerId) return;
      clearDrag();
    };

    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape" && sessionRef.current) clearDrag();
    };

    const onPointerMove = (e: PointerEvent) => {
      const sess = sessionRef.current;
      if (!sess || e.pointerId !== sess.pointerId) return;
      if (e.pointerType === "mouse" && (e.buttons & 1) === 0) {
        clearDrag();
        return;
      }

      if (sess.kind === "divider") {
        e.preventDefault();
        const r = sess.splitRect;
        const ratio =
          sess.axis === "horizontal"
            ? (e.clientX - r.left) / Math.max(1, r.width)
            : (e.clientY - r.top) / Math.max(1, r.height);
        resizeRef.current(sess.splitId, ratio);
        return;
      }

      const dist = Math.hypot(e.clientX - sess.startX, e.clientY - sess.startY);
      if (!sess.activated && dist < 4) return;
      sess.activated = true;
      e.preventDefault();

      const stage = stageRef.current;
      const layout = layoutRef.current;
      if (!stage || !layout) return;
      const stageRect = stage.getBoundingClientRect();
      const s = scaleRef.current;
      const x = (e.clientX - stageRect.left) / s;
      const y = (e.clientY - stageRect.top) / s;

      // Outside the window the tab goes back to its own slot; letting go
      // there drops nothing, and coming back in picks the drag up again.
      const frame = stage.querySelector<HTMLElement>(".cm-window") ?? stage;
      const bounds = frame.getBoundingClientRect();
      if (
        e.clientX < bounds.left ||
        e.clientX > bounds.right ||
        e.clientY < bounds.top ||
        e.clientY > bounds.bottom
      ) {
        sess.wasInRail = false;
        sess.railPaneId = "";
        dropRef.current = null;
        setDropTarget(null);
        setActiveDrag(null);
        return;
      }

      const railHit = findHoveredRailPane(stage, sess, e.clientX, e.clientY, s);
      if (railHit) {
        sess.wasInRail = true;
        const rail = buildRailDrag(sess, railHit.paneId, railHit.tabbarEl, railHit.barRect, e.clientX, s);
        const nextTarget: DragHoverTarget = {
          paneId: railHit.paneId,
          zone: "tabbar",
          insertIndex: rail.insertIndex,
        };
        dropRef.current = nextTarget;
        setDropTarget(nextTarget);
        setActiveDrag({ sourcePaneId: sess.sourcePaneId, tab: sess.tab, x, y, rail });
        return;
      }

      sess.wasInRail = false;
      sess.railPaneId = "";
      const bodyTarget = resolveBodyDropTarget(
        stage,
        layout,
        e.clientX,
        e.clientY,
        s,
        sess.sourcePaneId,
        sess.tab.id,
      );
      dropRef.current = bodyTarget;
      setDropTarget(bodyTarget);
      setActiveDrag({ sourcePaneId: sess.sourcePaneId, tab: sess.tab, x, y, rail: null });
    };

    window.addEventListener("pointermove", onPointerMove);
    window.addEventListener("pointerup", onPointerUp);
    window.addEventListener("pointercancel", onPointerCancel);
    window.addEventListener("blur", clearDrag);
    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("pointermove", onPointerMove);
      window.removeEventListener("pointerup", onPointerUp);
      window.removeEventListener("pointercancel", onPointerCancel);
      window.removeEventListener("blur", clearDrag);
      window.removeEventListener("keydown", onKeyDown);
    };
  }, [stageRef]);

  const startTabDrag = (
    e: ReactPointerEvent<HTMLDivElement>,
    sourcePaneId: string,
    tab: PaneTab,
  ) => {
    if (e.button !== 0) return;
    onUserInteract();
    activateRef.current(sourcePaneId, tab.id);
    const s = scaleRef.current || 1;
    const tabEl = e.currentTarget;
    const tabRect = tabEl.getBoundingClientRect();
    const tabWidth = Math.max(64, Math.min(198, tabEl.offsetWidth || tabRect.width / s));
    const grabOffsetX = Math.max(10, Math.min(tabWidth - 10, (e.clientX - tabRect.left) / s));
    const tabbarEl = tabEl.closest<HTMLElement>(".cm-tabbar");
    const sourceTabs = tabbarEl ? readTabMetrics(tabbarEl) : [];
    const sourceIndex = Math.max(0, sourceTabs.findIndex((m) => m.id === tab.id));

    sessionRef.current = {
      kind: "tab",
      pointerId: e.pointerId,
      sourcePaneId,
      tab,
      startX: e.clientX,
      startY: e.clientY,
      grabOffsetX,
      tabWidth,
      sourceTabs,
      sourceOwnLeft: tabEl.offsetLeft,
      railPaneId: sourcePaneId,
      railInsertIndex: sourceIndex,
      activated: false,
      wasInRail: true,
    };
  };

  const startDividerDrag = (
    e: ReactPointerEvent<HTMLDivElement>,
    splitId: string,
    axis: "horizontal" | "vertical",
  ) => {
    if (e.button !== 0) return;
    e.preventDefault();
    onUserInteract();
    const splitEl = e.currentTarget.closest<HTMLElement>("[data-split-id]");
    if (!splitEl) return;
    sessionRef.current = {
      kind: "divider",
      pointerId: e.pointerId,
      splitId,
      axis,
      splitRect: splitEl.getBoundingClientRect(),
    };
  };

  return { activeDrag, dropTarget, startTabDrag, startDividerDrag };
}
