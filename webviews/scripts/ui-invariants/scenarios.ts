/// <reference types="bun" />
import { readFileSync } from "node:fs";
import path from "node:path";
import type { Page } from "playwright";
import { evaluateHitTestSamples, evaluateLayoutShifts, evaluateRuntimeHygiene, evaluateScrollFsl } from "./engine";
import type {
  AnchorRectDelta,
  HitTestPointSample,
  LayoutShiftEntrySample,
  MediaAuditEntry,
  RuntimeEvent,
  ScenarioResult,
  ScrollFslEvent,
  VisibleTextSample,
} from "./types";

export type BuiltinScenarioName =
  | "floating-toolbar-non-occlusion"
  | "status-transition-zero-cls"
  | "scroll-120hz-zero-fsl"
  | "runtime-hygiene-and-icons";

export const ALL_BUILTIN_SCENARIOS: readonly BuiltinScenarioName[] = [
  "floating-toolbar-non-occlusion",
  "status-transition-zero-cls",
  "scroll-120hz-zero-fsl",
  "runtime-hygiene-and-icons",
];

/**
 * Reads the real repo CSS used by floating annotation toolbars so regressions in actual
 * stacking/layer CSS fail real-browser hit-testing immediately.
 */
function readAnnotationsCss(webviewsRoot: string): string {
  try {
    return readFileSync(path.join(webviewsRoot, "src/annotations/annotations.css"), "utf8");
  } catch {
    return "";
  }
}

export function buildScenarioHtml(
  name: BuiltinScenarioName,
  webviewsRoot: string,
  options: { injectBug?: boolean } = {},
): string {
  const injectBug = options.injectBug ?? false;
  switch (name) {
    case "floating-toolbar-non-occlusion": {
      const annotationsCss = readAnnotationsCss(webviewsRoot);
      const toolbarZ = injectBug ? "0" : "var(--layer-dropdown, 200)";
      const rowHoverZ = injectBug ? "5" : "1";
      return `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <style>
    :root { --layer-dropdown: 200; --agent-text: #e5e7eb; --cmux-surface-solid: #18181b; }
    body { margin: 0; font-family: system-ui, sans-serif; background: #111; color: #eee; }
    ${annotationsCss}
    .transcript-scroller {
      position: relative;
      width: 640px;
      height: 360px;
      overflow-y: auto;
      padding: 24px;
      box-sizing: border-box;
    }
    .transcript-row {
      position: relative;
      z-index: 0;
      padding: 16px;
      margin: 8px 0;
      border-radius: 8px;
      background: #1f2937;
    }
    .transcript-row.is-hovered {
      position: relative;
      z-index: ${rowHoverZ};
      background: #273549;
    }
    .cv-annotation-toolbar-anchor {
      position: absolute;
      left: 80px;
      top: 44px;
      z-index: ${toolbarZ};
      pointer-events: auto;
    }
    .cv-annotation-toolbar {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      height: 32px;
      padding: 0 12px;
      border-radius: 999px;
      background: #18181b;
      border: 1px solid #3f3f46;
      color: #fff;
      pointer-events: auto;
    }
    .cv-annotation-toolbar button {
      all: unset;
      cursor: pointer;
      font-size: 13px;
      padding: 4px 8px;
      pointer-events: auto;
    }
  </style>
</head>
<body>
  <div class="transcript-scroller" data-cv-annotation-anchor>
    <div class="transcript-row is-hovered" data-testid="hovered-row">
      <p>Hovered transcript message row overlapping selection toolbar geometry.</p>
    </div>
    <div class="transcript-row">
      <p>Second transcript message row with selectable response text.</p>
    </div>
    <div class="cv-annotation-layer">
      <div class="cv-annotation-toolbar-anchor cv-annotation-toolbar-anchor--anchored">
        <div class="cv-annotation-toolbar" data-testid="add-to-chat-toolbar">
          <button type="button" data-testid="add-to-chat-btn">Add to chat</button>
        </div>
      </div>
    </div>
  </div>
</body>
</html>`;
    }

    case "status-transition-zero-cls": {
      const statusSlotCss = injectBug
        ? `.status-slot { display: block; }`
        : `.status-slot { display: flex; align-items: center; height: 28px; min-height: 28px; box-sizing: border-box; overflow: hidden; }`;
      return `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <style>
    body { margin: 0; padding: 20px; font-family: system-ui, sans-serif; background: #111; color: #eee; }
    ${statusSlotCss}
    .status-text { font-size: 13px; line-height: 20px; margin: 0; }
    .status-multiline { display: block; padding: 10px 0; font-size: 15px; line-height: 24px; }
    .reply-body { margin-top: 8px; padding: 12px; background: #1e293b; border-radius: 8px; }
  </style>
</head>
<body>
  <main>
    <div class="status-slot" data-testid="status-slot">
      <span class="status-text" data-testid="status-label">Working for 6s</span>
    </div>
    <section class="reply-body" data-testid="anchored-reply">
      Stable transcript reply that must not jump vertically when turn status updates.
    </section>
  </main>
  <script>
    window.__setTurnStatus = (phase) => {
      const slot = document.querySelector('[data-testid="status-slot"]');
      if (!slot) return;
      if (phase === "thinking") {
        slot.innerHTML = ${
          injectBug
            ? `'<span class="status-multiline" data-testid="status-label">Thinking<br/>Planning steps</span>'`
            : `'<span class="status-text" data-testid="status-label">Thinking</span>'`
        };
      } else if (phase === "done") {
        slot.innerHTML = '<span class="status-text" data-testid="status-label">Worked for 9s</span>';
      } else {
        slot.innerHTML = '<span class="status-text" data-testid="status-label">Working for 6s</span>';
      }
    };
  </script>
</body>
</html>`;
    }

    case "scroll-120hz-zero-fsl": {
      return `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <style>
    body { margin: 0; font-family: system-ui, sans-serif; background: #111; color: #eee; }
    .scroller { height: 420px; width: 640px; overflow-y: auto; position: relative; }
    .row { height: 48px; line-height: 48px; padding: 0 16px; border-bottom: 1px solid #222; }
    .indicator { position: fixed; top: 8px; right: 8px; width: 120px; height: 8px; background: #3b82f6; transform-origin: left center; }
  </style>
</head>
<body>
  <div class="indicator" id="scroll-indicator"></div>
  <div class="scroller" id="scroller"></div>
  <script>
    const scroller = document.getElementById("scroller");
    const indicator = document.getElementById("scroll-indicator");
    const frag = document.createDocumentFragment();
    for (let i = 0; i < 160; i++) {
      const row = document.createElement("div");
      row.className = "row";
      row.textContent = "Transcript row " + i;
      frag.appendChild(row);
    }
    scroller.appendChild(frag);
    const cachedMaxScroll = Math.max(1, scroller.scrollHeight - scroller.clientHeight);
    window.__runScrollBurst = (frames) => new Promise((resolve) => {
      let step = 0;
      window.__cmuxTrackScrollFsl = true;
      const tick = () => {
        step += 1;
        const nextTop = step * 36;
        scroller.scrollTop = nextTop;
        const ratio = Math.min(1, nextTop / cachedMaxScroll);
        indicator.style.transform = "scaleX(" + ratio.toFixed(4) + ")";
        ${injectBug ? `void indicator.getBoundingClientRect();` : ""}
        if (step < frames) {
          requestAnimationFrame(tick);
        } else {
          window.__cmuxTrackScrollFsl = false;
          resolve(step);
        }
      };
      requestAnimationFrame(tick);
    });
  </script>
</body>
</html>`;
    }

    case "runtime-hygiene-and-icons": {
      return `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <style>
    body { margin: 0; padding: 16px; font-family: system-ui, sans-serif; background: #111; color: #eee; }
    .toolbar { display: flex; align-items: center; gap: 10px; }
    .icon-btn { display: inline-flex; align-items: center; gap: 6px; padding: 6px 10px; border-radius: 6px; background: #27272a; color: #fff; border: 0; }
    .icon-btn svg { width: ${injectBug ? "0px" : "16px"}; height: ${injectBug ? "0px" : "16px"}; }
  </style>
</head>
<body>
  <div class="toolbar">
    <button class="icon-btn" type="button" data-testid="send-btn">
      <svg viewBox="0 0 16 16" aria-hidden="true"><path d="M2 8h12" stroke="currentColor" stroke-width="2" /></svg>
      <span>${injectBug ? "composer.sendButton.label" : "Send message"}</span>
    </button>
  </div>
  ${injectBug ? `<script>console.error("Unhandled mock invariant error");</script>` : ""}
</body>
</html>`;
    }
  }
}

export async function sampleElementHitTest(page: Page, targetSelector: string): Promise<HitTestPointSample[]> {
  return page.evaluate((selector) => {
    const target = document.querySelector(selector);
    if (!target) return [];
    const rect = target.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return [];
    const insetX = Math.min(4, rect.width / 4);
    const insetY = Math.min(4, rect.height / 4);
    const points = [
      { label: "center", x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 },
      { label: "top-left", x: rect.left + insetX, y: rect.top + insetY },
      { label: "top-right", x: rect.right - insetX, y: rect.top + insetY },
      { label: "bottom-left", x: rect.left + insetX, y: rect.bottom - insetY },
      { label: "bottom-right", x: rect.right - insetX, y: rect.bottom - insetY },
    ];
    return points.map((pt) => {
      const rawStack = document.elementsFromPoint(pt.x, pt.y);
      return {
        label: pt.label,
        x: pt.x,
        y: pt.y,
        stack: rawStack.map((el) => ({
          tag: el.tagName.toLowerCase(),
          id: el.id || undefined,
          classes: typeof el.className === "string" ? el.className.trim().split(/\s+/).filter(Boolean) : [],
          zIndex: getComputedStyle(el).zIndex,
          withinTarget: el === target || target.contains(el),
        })),
      };
    });
  }, targetSelector);
}

export async function auditPageRuntimeHygiene(page: Page): Promise<{
  media: MediaAuditEntry[];
  visibleTexts: VisibleTextSample[];
}> {
  return page.evaluate(() => {
    const isVisible = (el: Element): boolean => {
      const style = getComputedStyle(el);
      if (style.display === "none" || style.visibility === "hidden" || Number(style.opacity) === 0) return false;
      return el.getClientRects().length > 0;
    };
    const describe = (el: Element): string => {
      const tag = el.tagName.toLowerCase();
      const testId = el.getAttribute("data-testid");
      if (testId) return `${tag}[data-testid="${testId}"]`;
      if (el.id) return `${tag}#${el.id}`;
      const cls =
        typeof el.className === "string" && el.className.trim()
          ? `.${el.className.trim().split(/\s+/).slice(0, 2).join(".")}`
          : "";
      return `${tag}${cls}`;
    };

    const media: MediaAuditEntry[] = [];
    for (const img of Array.from(document.querySelectorAll("img"))) {
      const rect = img.getBoundingClientRect();
      media.push({
        tag: "img",
        selector: describe(img),
        visible: isVisible(img),
        complete: img.complete,
        naturalWidth: img.naturalWidth,
        width: rect.width,
        height: rect.height,
      });
    }
    for (const svg of Array.from(document.querySelectorAll("svg"))) {
      const rect = svg.getBoundingClientRect();
      const parentVisible = svg.parentElement ? isVisible(svg.parentElement) : true;
      media.push({
        tag: "svg",
        selector: describe(svg),
        visible:
          parentVisible && getComputedStyle(svg).display !== "none" && getComputedStyle(svg).visibility !== "hidden",
        width: rect.width,
        height: rect.height,
      });
    }

    const visibleTexts: VisibleTextSample[] = [];
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    let node: Node | null;
    while ((node = walker.nextNode())) {
      const text = node.textContent?.trim() ?? "";
      if (!text) continue;
      const parent = node.parentElement;
      if (!parent || parent.tagName === "SCRIPT" || parent.tagName === "STYLE") continue;
      if (!isVisible(parent)) continue;
      visibleTexts.push({ selector: describe(parent), text });
    }

    return { media, visibleTexts };
  });
}

export async function runBuiltinScenario(
  page: Page,
  baseUrl: string,
  name: BuiltinScenarioName,
  options: { injectBug?: boolean } = {},
): Promise<ScenarioResult> {
  const started = performance.now();
  const runtimeEvents: RuntimeEvent[] = [];
  const onConsole = (msg: { type(): string; text(): string }) => {
    if (msg.type() === "error") runtimeEvents.push({ kind: "console-error", text: msg.text() });
  };
  const onPageError = (err: Error) => {
    runtimeEvents.push({ kind: "page-error", text: err.message || String(err) });
  };
  page.on("console", onConsole);
  page.on("pageerror", onPageError);

  try {
    const query = options.injectBug ? "?bug=1" : "";
    await page.goto(`${baseUrl}/scenario/${name}${query}`, { waitUntil: "domcontentloaded" });
    await page.evaluate(
      () => new Promise<void>((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve()))),
    );

    const violations: ScenarioResult["violations"] = [];
    const metrics: Record<string, number | string | boolean> = {};

    if (name === "floating-toolbar-non-occlusion") {
      const samples = await sampleElementHitTest(page, '[data-testid="add-to-chat-btn"]');
      violations.push(...evaluateHitTestSamples(name, '[data-testid="add-to-chat-btn"]', samples));
      metrics.hitPointsChecked = samples.length;
    } else if (name === "status-transition-zero-cls") {
      const transitions: Array<[string, string]> = [
        ["working->thinking", "thinking"],
        ["thinking->done", "done"],
        ["done->working", "working"],
      ];
      const deltas: AnchorRectDelta[] = [];
      for (const [label, phase] of transitions) {
        const before = await page.evaluate(() => {
          const r = document.querySelector('[data-testid="anchored-reply"]')!.getBoundingClientRect();
          return { top: r.top, height: r.height };
        });
        await page.evaluate((nextPhase) => {
          (window as unknown as { __setTurnStatus(p: string): void }).__setTurnStatus(nextPhase);
          return new Promise<void>((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve())));
        }, phase);
        const after = await page.evaluate(() => {
          const r = document.querySelector('[data-testid="anchored-reply"]')!.getBoundingClientRect();
          return { top: r.top, height: r.height };
        });
        deltas.push({
          selector: '[data-testid="anchored-reply"]',
          transition: label,
          beforeTop: before.top,
          afterTop: after.top,
          beforeHeight: before.height,
          afterHeight: after.height,
        });
      }
      const clsEntries = await page.evaluate(
        () => (window as unknown as { __cmuxLayoutShifts?: LayoutShiftEntrySample[] }).__cmuxLayoutShifts ?? [],
      );
      const clsEval = evaluateLayoutShifts(name, clsEntries, deltas);
      violations.push(...clsEval.violations);
      metrics.clsScore = Number(clsEval.clsScore.toFixed(4));
      metrics.maxAnchorJumpPx = Number(clsEval.maxAnchorJumpPx.toFixed(2));
    } else if (name === "scroll-120hz-zero-fsl") {
      const framesRun = await page.evaluate(() =>
        (window as unknown as { __runScrollBurst(n: number): Promise<number> }).__runScrollBurst(24),
      );
      const fslEvents = await page.evaluate(
        () => (window as unknown as { __cmuxScrollFslEvents?: ScrollFslEvent[] }).__cmuxScrollFslEvents ?? [],
      );
      const fslEval = evaluateScrollFsl(name, fslEvents);
      violations.push(...fslEval.violations);
      metrics.scrollFrames = framesRun;
      metrics.forcedSyncLayouts = fslEval.totalFsl;
      metrics.peakFslPerFrame = fslEval.peakFslPerFrame;
    }

    const { media, visibleTexts } = await auditPageRuntimeHygiene(page);
    violations.push(...evaluateRuntimeHygiene(name, runtimeEvents, media, visibleTexts));
    metrics.consoleErrors = runtimeEvents.filter((e) => e.kind === "console-error").length;
    metrics.pageErrors = runtimeEvents.filter((e) => e.kind === "page-error").length;

    return {
      name,
      passed: violations.length === 0,
      durationMs: Math.round(performance.now() - started),
      violations,
      metrics,
    };
  } finally {
    page.off("console", onConsole);
    page.off("pageerror", onPageError);
  }
}

export async function runUrlInvariants(
  page: Page,
  targetUrl: string,
  options: { floatingSelector?: string; scrollSelector?: string } = {},
): Promise<ScenarioResult> {
  const started = performance.now();
  const name = `url:${targetUrl}`;
  const runtimeEvents: RuntimeEvent[] = [];
  const onConsole = (msg: { type(): string; text(): string }) => {
    if (msg.type() === "error") runtimeEvents.push({ kind: "console-error", text: msg.text() });
  };
  const onPageError = (err: Error) => {
    runtimeEvents.push({ kind: "page-error", text: err.message || String(err) });
  };
  page.on("console", onConsole);
  page.on("pageerror", onPageError);

  try {
    await page.goto(targetUrl, { waitUntil: "load" });
    await page.evaluate(
      () => new Promise<void>((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve()))),
    );
    const violations: ScenarioResult["violations"] = [];
    const metrics: Record<string, number | string | boolean> = {};

    if (options.floatingSelector) {
      const samples = await sampleElementHitTest(page, options.floatingSelector);
      violations.push(...evaluateHitTestSamples(name, options.floatingSelector, samples));
      metrics.hitPointsChecked = samples.length;
    }

    if (options.scrollSelector) {
      const fslEvents = await page.evaluate(async (sel) => {
        const scroller = document.querySelector(sel) as HTMLElement | null;
        if (!scroller) return [];
        (window as unknown as { __cmuxScrollFslEvents: ScrollFslEvent[] }).__cmuxScrollFslEvents = [];
        (window as unknown as { __cmuxTrackScrollFsl: boolean }).__cmuxTrackScrollFsl = true;
        await new Promise<void>((resolve) => {
          let i = 0;
          const step = () => {
            i += 1;
            scroller.scrollTop += 40;
            if (i < 16) requestAnimationFrame(step);
            else resolve();
          };
          requestAnimationFrame(step);
        });
        (window as unknown as { __cmuxTrackScrollFsl: boolean }).__cmuxTrackScrollFsl = false;
        return (window as unknown as { __cmuxScrollFslEvents: ScrollFslEvent[] }).__cmuxScrollFslEvents;
      }, options.scrollSelector);
      const fslEval = evaluateScrollFsl(name, fslEvents);
      violations.push(...fslEval.violations);
      metrics.forcedSyncLayouts = fslEval.totalFsl;
    }

    const clsEntries = await page.evaluate(
      () => (window as unknown as { __cmuxLayoutShifts?: LayoutShiftEntrySample[] }).__cmuxLayoutShifts ?? [],
    );
    const clsEval = evaluateLayoutShifts(name, clsEntries, []);
    violations.push(...clsEval.violations);
    metrics.clsScore = Number(clsEval.clsScore.toFixed(4));

    const { media, visibleTexts } = await auditPageRuntimeHygiene(page);
    violations.push(...evaluateRuntimeHygiene(name, runtimeEvents, media, visibleTexts));
    metrics.consoleErrors = runtimeEvents.filter((e) => e.kind === "console-error").length;
    metrics.pageErrors = runtimeEvents.filter((e) => e.kind === "page-error").length;

    return {
      name,
      passed: violations.length === 0,
      durationMs: Math.round(performance.now() - started),
      violations,
      metrics,
    };
  } finally {
    page.off("console", onConsole);
    page.off("pageerror", onPageError);
  }
}
