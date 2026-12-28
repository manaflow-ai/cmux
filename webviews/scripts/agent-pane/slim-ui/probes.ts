// Browser-side and pure invariant probes for `bun run slim-ui`:
//   1. Zero DOM row remounts (MutationObserver + DOM Element identity tracking on committed
//      `.acpmux-row[data-row-id]` elements, ignoring ephemeral trailing indicators like `thinking-live`)
//   2. Zero blank / flash frames (painted-frame inspection via `window.cmuxAfterPaint`)
//   3. Zero layout jolt (painted-frame `getBoundingClientRect().top` stability matching cmux's own
//      no-drop invariant in `agent-chat-hat-no-jump-browser.test.ts`, plus anchored popover top/bottom
//      stability for `.cv-annotation-editor`, `.cv-annotation-toolbar`, and `.cv-annotation-marker`)
import type { Page } from "playwright";
import { TRANSCRIPT_ROW } from "../../../src/agent-session/acpmux/transcriptSelectors";
import { installPaintedFrames } from "../../../test/support/paintedFrames";

export type RowRemountViolation = {
  rowId: string;
  phase: string;
  reason: "node-replaced" | "node-removed";
  atMs: number;
};

export type BlankFrameViolation = {
  frameIndex: number;
  phase: string;
  reason: "empty-transcript" | "surface-blank" | "empty-text";
  rowCount: number;
  shellOpacity: number;
  textLength: number;
};

export type LayoutJoltViolation = {
  target: string;
  phase: string;
  frameIndex: number;
  deltaPx: number;
  prevTop: number;
  nextTop: number;
};

export type SlimUiMetrics = {
  framesObserved: number;
  trackedRows: number;
  rowRemounts: RowRemountViolation[];
  blankFrames: BlankFrameViolation[];
  layoutJolts: LayoutJoltViolation[];
  horizontalOverflowPx: number;
};

export type SlimUiBudgets = {
  maxRowRemounts?: number;
  maxBlankFrames?: number;
  maxLayoutJolts?: number;
  maxHorizontalOverflowPx?: number;
};

export type SlimUiEvaluation = {
  passed: boolean;
  failures: string[];
  summary: string;
};

/** Pure evaluator for collected slim-ui probe metrics. */
export function evaluateSlimUiMetrics(metrics: SlimUiMetrics, budgets: SlimUiBudgets = {}): SlimUiEvaluation {
  const maxRemounts = budgets.maxRowRemounts ?? 0;
  const maxBlank = budgets.maxBlankFrames ?? 0;
  const maxJolts = budgets.maxLayoutJolts ?? 0;
  const maxOverflow = budgets.maxHorizontalOverflowPx ?? 2;

  const failures: string[] = [];
  if (metrics.rowRemounts.length > maxRemounts) {
    const sample = metrics.rowRemounts
      .slice(0, 3)
      .map((v) => `${v.rowId} (${v.reason} in ${v.phase})`)
      .join(", ");
    failures.push(`row remounts: ${metrics.rowRemounts.length} > ${maxRemounts} [${sample}]`);
  }
  if (metrics.blankFrames.length > maxBlank) {
    const sample = metrics.blankFrames
      .slice(0, 3)
      .map((v) => `frame#${v.frameIndex} ${v.reason} in ${v.phase}`)
      .join(", ");
    failures.push(`blank/flash frames: ${metrics.blankFrames.length} > ${maxBlank} [${sample}]`);
  }
  if (metrics.layoutJolts.length > maxJolts) {
    const sample = metrics.layoutJolts
      .slice(0, 3)
      .map((v) => `${v.target} Δ${v.deltaPx.toFixed(1)}px in ${v.phase}`)
      .join(", ");
    failures.push(`layout jolts: ${metrics.layoutJolts.length} > ${maxJolts} [${sample}]`);
  }
  if (metrics.horizontalOverflowPx > maxOverflow) {
    failures.push(`horizontal overflow: ${metrics.horizontalOverflowPx.toFixed(1)}px > ${maxOverflow}px`);
  }

  const passed = failures.length === 0;
  const summary = passed
    ? `PASS (${metrics.framesObserved} frames, ${metrics.trackedRows} tracked rows, 0 remounts, 0 blank frames, 0 jolts)`
    : `FAIL (${failures.join("; ")})`;

  return { passed, failures, summary };
}

export type SlimProbeController = {
  setPhase(phase: string): Promise<void>;
  /** Snapshots current visible rows + anchored popovers as baseline after a phase transition. */
  snapshotTracked(): Promise<void>;
  /** Waits for `count` painted frames via `window.cmuxPaintFrame`. */
  paintFrames(count?: number): Promise<void>;
  /** Stops probes and returns collected metrics. */
  finish(): Promise<SlimUiMetrics>;
};

const POPOVER_SELECTORS = [".cv-annotation-editor", ".cv-annotation-toolbar", ".cv-annotation-marker"];

/**
 * Installs row-remount, blank-frame, and layout-jolt probes on a Playwright `Page`.
 * Uses `window.cmuxAfterPaint` / `window.cmuxPaintFrame` (`test/support/paintedFrames.ts`) so
 * every layout read runs on actual painted frames (compliant with `check-frame-reads`).
 */
export async function startSlimUiProbes(
  page: Page,
  options: { maxJoltPx?: number } = {},
): Promise<SlimProbeController> {
  const maxJoltPx = options.maxJoltPx ?? 2.5;
  await installPaintedFrames(page);

  await page.evaluate(
    ({ rowSelector, popoverSelectors, joltLimit }) => {
      const scope = window as unknown as Record<string, unknown>;
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll") ?? document.body;

      let phase = "before";
      let frameIndex = 0;
      let seenNonEmptyRows = false;
      let seenNonEmptyText = false;
      let lastScrollTop = scroller.scrollTop;
      let lastDockTop: number | undefined = document
        .querySelector<HTMLElement>(".acpmux-dock")
        ?.getBoundingClientRect().top;
      let maxOverflowPx = 0;

      const trackedRowNodes = new Map<string, HTMLElement>();
      const trackedRowTop = new Map<string, number>();
      const trackedPopoverPos = new Map<string, { top: number; bottom: number }>();

      const rowRemounts: Array<{
        rowId: string;
        phase: string;
        reason: "node-replaced" | "node-removed";
        atMs: number;
      }> = [];
      const blankFrames: Array<{
        frameIndex: number;
        phase: string;
        reason: "empty-transcript" | "surface-blank" | "empty-text";
        rowCount: number;
        shellOpacity: number;
        textLength: number;
      }> = [];
      const layoutJolts: Array<{
        target: string;
        phase: string;
        frameIndex: number;
        deltaPx: number;
        prevTop: number;
        nextTop: number;
      }> = [];

      /** Ephemeral trailing indicators (`thinking-live`, `working-live`, `pending-*`) intentionally ride below new rows and unmount on turn end. */
      const isEphemeralRow = (id: string, el?: HTMLElement): boolean =>
        id === "thinking-live" ||
        id === "working-live" ||
        id.startsWith("pending-") ||
        Boolean(el?.classList.contains("acpmux-thinking-live"));

      const isVisibleInScroller = (el: HTMLElement): boolean => {
        const box = el.getBoundingClientRect();
        if (box.width <= 0 || box.height <= 0) return false;
        const sBox = scroller.getBoundingClientRect();
        return box.bottom > sBox.top && box.top < sBox.bottom;
      };

      const snapshotTracked = () => {
        const rows = Array.from(document.querySelectorAll<HTMLElement>(rowSelector));
        for (const row of rows) {
          const id = row.getAttribute("data-row-id");
          if (!id || isEphemeralRow(id, row)) continue;
          if (!trackedRowNodes.has(id)) {
            trackedRowNodes.set(id, row);
          }
          if (isVisibleInScroller(row)) {
            trackedRowTop.set(id, row.getBoundingClientRect().top);
          }
        }
        for (const selector of popoverSelectors) {
          const el = document.querySelector<HTMLElement>(selector);
          if (!el) continue;
          if (el.getAnimations().some((a) => a.playState === "running")) continue;
          const rect = el.getBoundingClientRect();
          if (rect.width > 0 && rect.height > 0) {
            trackedPopoverPos.set(selector, { top: rect.top, bottom: rect.bottom });
          }
        }
        if (rows.length > 0) seenNonEmptyRows = true;
        const textLen = (scroller.textContent ?? "").trim().length;
        if (textLen > 0) seenNonEmptyText = true;
        lastScrollTop = scroller.scrollTop;
        lastDockTop = document.querySelector<HTMLElement>(".acpmux-dock")?.getBoundingClientRect().top;
      };

      snapshotTracked();

      const recordedRemountKeys = new Set<string>();
      const recordRemount = (rowId: string, reason: "node-replaced" | "node-removed") => {
        const key = `${phase}:${rowId}:${reason}`;
        if (recordedRemountKeys.has(key)) return;
        recordedRemountKeys.add(key);
        rowRemounts.push({ rowId, phase, reason, atMs: Math.round(performance.now()) });
      };

      const observer = new MutationObserver((records) => {
        const scrollDelta = Math.abs(scroller.scrollTop - lastScrollTop);
        for (const record of records) {
          for (const removed of Array.from(record.removedNodes)) {
            if (!(removed instanceof HTMLElement)) continue;
            const candidates = removed.matches(rowSelector)
              ? [removed]
              : Array.from(removed.querySelectorAll<HTMLElement>(rowSelector));
            for (const el of candidates) {
              const id = el.getAttribute("data-row-id");
              if (!id || isEphemeralRow(id, el)) continue;
              const tracked = trackedRowNodes.get(id);
              if (!tracked || tracked !== el) continue;
              const current = document.querySelector<HTMLElement>(`[data-row-id="${CSS.escape(id)}"]`);
              if (current && current !== tracked) {
                recordRemount(id, "node-replaced");
                trackedRowNodes.set(id, current);
              } else if (!current && scrollDelta < 40) {
                recordRemount(id, "node-removed");
              }
            }
          }
          for (const added of Array.from(record.addedNodes)) {
            if (!(added instanceof HTMLElement)) continue;
            const candidates = added.matches(rowSelector)
              ? [added]
              : Array.from(added.querySelectorAll<HTMLElement>(rowSelector));
            for (const el of candidates) {
              const id = el.getAttribute("data-row-id");
              if (!id || isEphemeralRow(id, el)) continue;
              const tracked = trackedRowNodes.get(id);
              if (tracked && tracked !== el) {
                recordRemount(id, "node-replaced");
                trackedRowNodes.set(id, el);
              }
            }
          }
        }
      });
      observer.observe(scroller, { childList: true, subtree: true });

      const stopFrames = window.cmuxAfterPaint(() => {
        frameIndex += 1;
        const rows = Array.from(document.querySelectorAll<HTMLElement>(rowSelector));
        const shell = document.querySelector<HTMLElement>(".acpmux-shell") ?? document.body;
        const shellStyle = getComputedStyle(shell);
        const shellOpacity = Number.parseFloat(shellStyle.opacity || "1");
        const textLength = (scroller.textContent ?? "").trim().length;

        if (rows.length > 0) seenNonEmptyRows = true;
        if (textLength > 0) seenNonEmptyText = true;

        // 1. Blank / flash frame checks
        if (seenNonEmptyRows && rows.length === 0) {
          blankFrames.push({
            frameIndex,
            phase,
            reason: "empty-transcript",
            rowCount: 0,
            shellOpacity,
            textLength,
          });
        } else if (
          seenNonEmptyRows &&
          (shellOpacity < 0.15 || shellStyle.visibility === "hidden" || shellStyle.display === "none")
        ) {
          blankFrames.push({
            frameIndex,
            phase,
            reason: "surface-blank",
            rowCount: rows.length,
            shellOpacity,
            textLength,
          });
        } else if (seenNonEmptyText && textLength === 0) {
          blankFrames.push({
            frameIndex,
            phase,
            reason: "empty-text",
            rowCount: rows.length,
            shellOpacity,
            textLength: 0,
          });
        }

        // 2. Horizontal overflow check (document viewport; .acpmux-shell intentionally uses overflow:clip for narrow hat outset)
        const docOverflow = Math.max(0, document.documentElement.scrollWidth - document.documentElement.clientWidth);
        maxOverflowPx = Math.max(maxOverflowPx, docOverflow);

        // 3. Row identity & painted viewport `top` stability checks
        // Matches `agent-chat-hat-no-jump-browser.test.ts`: new content may grow at the bottom and
        // smoothly push the view up (`top <= prevTop`), while any committed row dropping downward
        // (`top - prevTop > joltLimit`) is a user-visible layout jolt.
        const byId = new Map<string, HTMLElement>();
        for (const row of rows) {
          const id = row.getAttribute("data-row-id");
          if (id && !isEphemeralRow(id, row)) byId.set(id, row);
        }

        const sScroll = scroller.scrollTop;
        const dockTop = document.querySelector<HTMLElement>(".acpmux-dock")?.getBoundingClientRect().top;
        // When a turn ends and collapses its live running tray/hat or tool fold, the browser clamps
        // scrollTop downward and/or the bottom dock shrinks downward; compensate for both so only
        // genuine uncompensated downward jolts are flagged.
        const scrollDrop = Math.max(0, lastScrollTop - sScroll);
        const dockDrop = dockTop !== undefined && lastDockTop !== undefined ? Math.max(0, dockTop - lastDockTop) : 0;
        for (const [id, tracked] of trackedRowNodes) {
          const current = byId.get(id);
          if (current && current !== tracked) {
            recordRemount(id, "node-replaced");
            trackedRowNodes.set(id, current);
          }
          if (!current || !isVisibleInScroller(current)) {
            trackedRowTop.delete(id);
            continue;
          }
          const nextTop = current.getBoundingClientRect().top;
          const prevTop = trackedRowTop.get(id);
          if (prevTop !== undefined) {
            const delta = nextTop - prevTop - scrollDrop - dockDrop;
            if (delta > joltLimit) {
              layoutJolts.push({
                target: `row:${id}`,
                phase,
                frameIndex,
                deltaPx: Math.round(delta * 10) / 10,
                prevTop: Math.round(prevTop * 10) / 10,
                nextTop: Math.round(nextTop * 10) / 10,
              });
            }
          }
          trackedRowTop.set(id, nextTop);
        }

        // 4. Anchored popover `top` / `bottom` jolt checks (allows downward or upward growth, flags full shifts)
        for (const selector of popoverSelectors) {
          const el = document.querySelector<HTMLElement>(selector);
          if (!el) {
            trackedPopoverPos.delete(selector);
            continue;
          }
          if (el.getAnimations().some((a) => a.playState === "running")) continue;
          const rect = el.getBoundingClientRect();
          if (rect.width <= 0 || rect.height <= 0) continue;
          const next = { top: rect.top, bottom: rect.bottom };
          const prev = trackedPopoverPos.get(selector);
          if (prev) {
            const dTop = next.top - prev.top;
            const dBottom = next.bottom - prev.bottom;
            // If an editor grows downward, dTop ≈ 0; if flipped above and grows upward, dBottom ≈ 0.
            // A true jolt shifts both edges together.
            const anchoredDelta = Math.abs(dTop) <= Math.abs(dBottom) ? dTop : dBottom;
            if (Math.abs(anchoredDelta) > joltLimit) {
              layoutJolts.push({
                target: `popover:${selector}`,
                phase,
                frameIndex,
                deltaPx: Math.round(anchoredDelta * 10) / 10,
                prevTop: Math.round(prev.top * 10) / 10,
                nextTop: Math.round(next.top * 10) / 10,
              });
            }
          }
          trackedPopoverPos.set(selector, next);
        }

        lastScrollTop = sScroll;
        lastDockTop = dockTop;
      });

      scope.__cmuxSlimProbes = {
        setPhase(next: string) {
          phase = next;
        },
        snapshotTracked,
        finish() {
          stopFrames();
          observer.disconnect();
          return {
            framesObserved: frameIndex,
            trackedRows: trackedRowNodes.size,
            rowRemounts,
            blankFrames,
            layoutJolts,
            horizontalOverflowPx: Math.round(maxOverflowPx * 10) / 10,
          };
        },
      };
    },
    { rowSelector: TRANSCRIPT_ROW, popoverSelectors: POPOVER_SELECTORS, joltLimit: maxJoltPx },
  );

  return {
    async setPhase(phase: string) {
      await page.evaluate((next) => {
        (window as unknown as { __cmuxSlimProbes?: { setPhase(v: string): void } }).__cmuxSlimProbes?.setPhase(next);
      }, phase);
    },
    async snapshotTracked() {
      await page.evaluate(() => {
        (window as unknown as { __cmuxSlimProbes?: { snapshotTracked(): void } }).__cmuxSlimProbes?.snapshotTracked();
      });
    },
    async paintFrames(count = 2) {
      await page.evaluate(async (n) => {
        for (let i = 0; i < n; i++) await window.cmuxPaintFrame();
      }, count);
    },
    async finish() {
      return page.evaluate(() => {
        const api = (window as unknown as { __cmuxSlimProbes?: { finish(): SlimUiMetrics } }).__cmuxSlimProbes;
        if (!api) throw new Error("slim-ui probes were not installed");
        return api.finish();
      });
    },
  };
}
