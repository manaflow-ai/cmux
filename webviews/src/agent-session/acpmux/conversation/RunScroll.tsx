// An opened run of calls (ToolRun.tsx, ToolGroupRow.tsx) as Codex draws it: a 224px
// scroll box, faded at the top and bottom where more is hidden
// (runScroll.experiment.ts; Lucas, 2026-11-11). A short run draws as before: no fade, nothing to scroll.
// When an inner step (tool call, command, diff, thought, or details) expands, the box adds only the
// opened body's rendered height (`--cv-run-scroll-open-extra`) to its 224px cap (clamped to 75vh)
// so the expansion is never clipped into nothing and collapsed rows above never flood into view;
// once every inner step closes, the compact 224px cap returns in one frame.
import { useCallback, useContext, useLayoutEffect, useRef, type MouseEvent, type ReactNode } from "react";
import { experimentArm } from "../../../experiments/experiment";
import { FindReveal } from "./chatFind";
import { ANCHORED_COLLAPSE_EVENT, FOLD_TOGGLE, opensBody } from "./foldAnchor";
import { runScroll } from "./runScroll.experiment";
import { ShimmerEnabledContext } from "./shimmerEnabledContext";

/// Descendants indicating an inner step is currently expanded — including while its close
/// exit-lead fade holds height (`.cv-anchored-collapse`, `fold.ts`), so `.cv-run-scroll` collapses
/// back to 224px in the exact same frame the body unmounts.
const OPEN_CHILD_SELECTOR = '[aria-expanded="true"]:not([aria-haspopup]), .cv-anchored-collapse, details[open]';
/// Default compact cap (`calc(var(--grid-base) * 56)` = 224px in conversation.css).
const BASE_CAP_PX = 224;
/// Edge fade height (`calc(var(--grid-base) * 6)` = 24px in conversation.css): kept clear when
/// bringing an opened body or restored collapsed header into view inside `.cv-run-scroll`.
const FADE_PX = 24;

function isOpenToggle(header: HTMLElement): boolean {
  if (header.getAttribute("aria-expanded") === "true") return true;
  if (header.tagName === "SUMMARY") return Boolean(header.parentElement?.hasAttribute("open"));
  const step = header.closest<HTMLElement>(".cv-step");
  return Boolean(step?.querySelector(OPEN_CHILD_SELECTOR));
}

function hasRelevantMutation(records: readonly MutationRecord[]): boolean {
  for (const record of records) {
    if (record.type === "attributes") return true;
    for (const added of record.addedNodes) {
      if (added.nodeType === 1) return true;
    }
    for (const removed of record.removedNodes) {
      if (removed.nodeType === 1) return true;
    }
  }
  return false;
}

function outerBoxHeight(element: HTMLElement): number {
  const height = element.getBoundingClientRect().height || element.offsetHeight;
  if (height <= 0) return 0;
  const view = element.ownerDocument.defaultView;
  if (!view) return height;
  const style = view.getComputedStyle(element);
  return height + (parseFloat(style.marginTop) || 0) + (parseFloat(style.marginBottom) || 0);
}

function isInsideAny(element: HTMLElement, parents: ReadonlySet<HTMLElement>): boolean {
  for (const parent of parents) {
    if (parent === element || parent.contains(element)) return true;
  }
  return false;
}

/// Exact total rendered height (in px) added by currently expanded child bodies inside `.cv-run-scroll`.
function measureOpenExtraPx(node: HTMLElement): number {
  let extra = 0;
  const counted = new Set<HTMLElement>();

  // 1. Anchored collapse bodies (CommandRow, ToolRow, McpCallRow, ToolGroupRow edits, StepThought).
  // `.cv-fold` is `display: flow-root`, so inner card margins are contained in its box height.
  for (const body of node.querySelectorAll<HTMLElement>(".cv-anchored-collapse")) {
    const ancestor = body.parentElement?.closest<HTMLElement>(".cv-anchored-collapse");
    if (ancestor && node.contains(ancestor)) continue;
    counted.add(body);
    extra += outerBoxHeight(body);
  }

  // 2. Native `<details open>` elements not already inside a counted collapse body.
  for (const details of node.querySelectorAll<HTMLElement>("details[open]")) {
    if (isInsideAny(details, counted)) continue;
    const summary = details.querySelector<HTMLElement>(":scope > summary");
    const total = outerBoxHeight(details);
    const head = summary ? outerBoxHeight(summary) : 0;
    extra += Math.max(0, total - head);
    counted.add(details);
  }

  // 3. Other non-popup disclosures (`aria-expanded="true"` controlling a sibling panel via
  //    `aria-controls`, e.g. WebSources list, not already wrapped in `.cv-anchored-collapse`).
  for (const toggle of node.querySelectorAll<HTMLElement>('[aria-expanded="true"]:not([aria-haspopup])')) {
    if (isInsideAny(toggle, counted)) continue;
    const controlsId = toggle.getAttribute("aria-controls");
    if (!controlsId) continue;
    const panel = node.ownerDocument.getElementById(controlsId);
    if (!panel || !node.contains(panel) || isInsideAny(panel, counted)) continue;
    counted.add(panel);
    extra += outerBoxHeight(panel);
  }

  return Math.ceil(extra);
}

/// The fades say where more is hidden: `data-fade-top` once scrolled down, `data-fade-bottom` while
/// more is under the box. Written on the box itself, so a scroll draws the run again never.
/// `follow`: while a call runs, a box at its end stays at its end as lines arrive.
function useScrollFades(follow: boolean) {
  const box = useRef<HTMLDivElement>(null);
  const content = useRef<HTMLDivElement>(null);
  const atEnd = useRef(true);
  const following = useRef(follow);
  const hadOpenChild = useRef(false);
  const lastExtraPx = useRef(0);
  const baseCapPx = useRef(BASE_CAP_PX);
  const pendingToggle = useRef<{ header: HTMLElement; opening: boolean } | undefined>(undefined);
  useLayoutEffect(() => {
    following.current = follow;
  }, [follow]);
  const mark = useCallback((clientHeightOverride?: number) => {
    const node = box.current;
    if (!node) return;
    const clientHeight = clientHeightOverride ?? node.clientHeight;
    const end = node.scrollHeight - clientHeight;
    node.toggleAttribute("data-fade-top", node.scrollTop > 1);
    node.toggleAttribute("data-fade-bottom", node.scrollTop < end - 1);
    atEnd.current = node.scrollTop >= end - 1;
  }, []);
  const reconcile = useCallback(() => {
    const node = box.current;
    if (!node) return;
    const wasOpen = hadOpenChild.current;
    const hasOpen = Boolean(node.querySelector(OPEN_CHILD_SELECTOR));
    const extraPx = hasOpen ? measureOpenExtraPx(node) : 0;

    // Remember the live compact cap (typically 224px) whenever the box is capped and closed.
    if (!wasOpen && node.clientHeight > 0 && node.scrollHeight > node.clientHeight + 1) {
      baseCapPx.current = node.clientHeight;
    }

    // Read all geometry before writing CSS custom properties so we never force a sync layout.
    const view = node.ownerDocument.defaultView;
    const vhCap = view && view.innerHeight > 0 ? Math.floor(view.innerHeight * 0.75) : Number.POSITIVE_INFINITY;
    const projectedCap = hasOpen ? Math.min(baseCapPx.current + extraPx, vhCap) : baseCapPx.current;
    const projectedClientHeight = node.scrollHeight > 0 ? Math.min(node.scrollHeight, projectedCap) : node.clientHeight;

    let nextScrollTop: number | undefined;
    const pending = pendingToggle.current;
    if (pending) {
      if (!pending.header.isConnected || !node.contains(pending.header)) {
        pendingToggle.current = undefined;
      } else if (pending.opening && hasOpen && isOpenToggle(pending.header)) {
        pendingToggle.current = undefined;
        // If the opened body still extends past the updated cap (e.g., hit 75vh or has rows below
        // under the bottom fade), scroll DOWN by only the minimal delta needed to reveal it — never
        // scrolling upward to expose hidden collapsed rows above.
        if (node.scrollHeight > projectedClientHeight + 1) {
          const step =
            pending.header.closest<HTMLElement>(".cv-step") ??
            pending.header.closest<HTMLElement>("details") ??
            pending.header.parentElement;
          if (step) {
            const boxRect = node.getBoundingClientRect();
            const headerRect = pending.header.getBoundingClientRect();
            const stepRect = step.getBoundingClientRect();
            if (boxRect.height > 0 && headerRect.height > 0) {
              const headerTop = headerRect.top - boxRect.top + node.scrollTop;
              const stepBottom = stepRect.bottom - boxRect.top + node.scrollTop;
              const bottomClear = node.scrollHeight - stepBottom > 1 ? FADE_PX : 0;
              if (stepBottom + bottomClear > node.scrollTop + projectedClientHeight + 1) {
                const wantTop = stepBottom + bottomClear - projectedClientHeight;
                const topClear = headerTop > FADE_PX ? FADE_PX : 0;
                const maxTop = Math.max(0, headerTop - topClear);
                const candidate = Math.min(wantTop, maxTop);
                if (candidate > node.scrollTop + 1) nextScrollTop = candidate;
              }
            }
          }
        }
      } else if (!pending.opening && wasOpen && !hasOpen) {
        pendingToggle.current = undefined;
        // When the last open item closes and the box returns to its 224px cap, keep the collapsed
        // header in view if the user scrolled while it was open.
        if (node.scrollHeight > projectedClientHeight + 1) {
          const boxRect = node.getBoundingClientRect();
          const headerRect = pending.header.getBoundingClientRect();
          if (boxRect.height > 0 && headerRect.height > 0) {
            const headerTop = headerRect.top - boxRect.top + node.scrollTop;
            const headerBottom = headerRect.bottom - boxRect.top + node.scrollTop;
            const bottomPad = node.scrollHeight - headerBottom > 1 ? FADE_PX : 0;
            const topPad = headerTop > FADE_PX ? FADE_PX : 0;
            if (headerBottom + bottomPad > node.scrollTop + projectedClientHeight + 1) {
              nextScrollTop = Math.max(0, headerBottom + bottomPad - projectedClientHeight);
            } else if (headerTop - topPad < node.scrollTop - 1) {
              nextScrollTop = Math.max(0, headerTop - topPad);
            }
          }
        }
      }
    }

    hadOpenChild.current = hasOpen;
    if (extraPx !== lastExtraPx.current) {
      lastExtraPx.current = extraPx;
      if (extraPx > 0) node.style.setProperty("--cv-run-scroll-open-extra", `${extraPx}px`);
      else node.style.removeProperty("--cv-run-scroll-open-extra");
    }
    node.toggleAttribute("data-has-open-child", hasOpen);
    if (nextScrollTop !== undefined) node.scrollTop = nextScrollTop;
    mark(projectedClientHeight);
  }, [mark]);
  // Lines arrive, or one inside opens/closes, without a scroll: watch both DOM disclosure state
  // (for the per-expansion cap delta + scroll reveal/restore) and content/box size (for fades +
  // live follow + inner body growth such as "Show all").
  useLayoutEffect(() => {
    const node = box.current;
    const inner = content.current;
    if (!node || !inner) return;
    reconcile();
    const onToggle = (event: Event) => {
      const header = event.target;
      if (!(header instanceof HTMLElement) || !node.contains(header)) return;
      const detail = (event as CustomEvent<unknown>).detail;
      if (typeof detail !== "boolean") return;
      atEnd.current = false;
      pendingToggle.current = { header, opening: detail };
    };
    const releasePending = () => {
      pendingToggle.current = undefined;
    };
    node.addEventListener(ANCHORED_COLLAPSE_EVENT, onToggle);
    node.addEventListener("wheel", releasePending, { passive: true });
    node.addEventListener("touchstart", releasePending, { passive: true });
    const mutations =
      typeof MutationObserver !== "undefined"
        ? new MutationObserver((records) => {
            if (hasRelevantMutation(records)) reconcile();
          })
        : undefined;
    mutations?.observe(inner, {
      subtree: true,
      childList: true,
      attributes: true,
      attributeFilter: ["aria-expanded", "open"],
    });
    const observer =
      typeof ResizeObserver !== "undefined"
        ? new ResizeObserver(() => {
            if (following.current && atEnd.current && !hadOpenChild.current) node.scrollTop = node.scrollHeight;
            reconcile();
          })
        : undefined;
    observer?.observe(inner);
    observer?.observe(node);
    return () => {
      node.removeEventListener(ANCHORED_COLLAPSE_EVENT, onToggle);
      node.removeEventListener("wheel", releasePending);
      node.removeEventListener("touchstart", releasePending);
      mutations?.disconnect();
      observer?.disconnect();
    };
  }, [reconcile]);
  // A click inside (a call or its output opened) is the reader at work there: the box stops following
  // the end, so the line they opened stays in sight, until they scroll back to the end (`mark`).
  const hold = useCallback((event: MouseEvent<HTMLDivElement>) => {
    atEnd.current = false;
    const node = box.current;
    const target = event.target;
    if (!node || !(target instanceof HTMLElement)) return;
    const toggle = target.closest<HTMLElement>(FOLD_TOGGLE);
    if (toggle && node.contains(toggle)) {
      pendingToggle.current = { header: toggle, opening: opensBody(toggle) };
    }
  }, []);
  // The running line's count names a call (FindReveal `toolId`, WorkingFor.tsx): the transcript
  // scrolls its row in, and the box scrolls the call in, a third down, as Find does a match. A text
  // match scrolls itself in through the boxes around it (VirtualTranscript.tsx `scrollRangeInBoxes`).
  const toolId = useContext(FindReveal)?.toolId;
  useLayoutEffect(() => {
    const node = box.current;
    if (!node || toolId === undefined) return;
    // Every call's step carries its id (`data-step-call`, ToolRunSteps.tsx, ToolGroupRow.tsx), an MCP
    // or edit call's too, whose own line has no `data-tool-id`.
    const call = [...node.querySelectorAll<HTMLElement>("[data-step-call], [data-tool-id]")].find(
      (element) => (element.dataset.stepCall ?? element.dataset.toolId) === toolId,
    );
    if (!call) return;
    const top = call.getBoundingClientRect().top - node.getBoundingClientRect().top + node.scrollTop;
    node.scrollTop = Math.max(0, top - node.clientHeight / 3);
    mark();
  }, [mark, toolId]);
  return { box, content, mark, hold };
}

export function RunScroll({ running = false, children }: { running?: boolean; children: ReactNode }) {
  const { box, content, mark, hold } = useScrollFades(running);
  if (experimentArm(runScroll) !== "box")
    return <ShimmerEnabledContext value={false}>{children}</ShimmerEnabledContext>;
  return (
    <div ref={box} className="cv-run-scroll" onScroll={() => mark()} onClickCapture={hold}>
      <div ref={content}>
        <ShimmerEnabledContext value={false}>{children}</ShimmerEnabledContext>
      </div>
    </div>
  );
}
