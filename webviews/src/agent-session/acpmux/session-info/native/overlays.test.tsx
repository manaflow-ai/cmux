// The page tells the App where its open popups are, so the native Session Info panel steps behind
// them (Leo, 2026-11-02: "layering issue the context should go over top of the session info"): an
// open composer popover (the context ring's card) reports its rect, and an empty list once it closes.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ContextRing } from "../../ComposerPickers";
import { reportOverlays, type OverlayRect } from "./overlays";
import { settleReact } from "../../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
let stop: (() => void) | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { pretendToBeVisual: true });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  // JSDOM lays nothing out: the card sits at the composer's left, 200 x 120 above the ring.
  const base = dom.window.Element.prototype.getBoundingClientRect;
  dom.window.Element.prototype.getBoundingClientRect = function (this: Element) {
    if (this.classList.contains("acpmux-context-card"))
      return { left: 40, top: 300, right: 240, bottom: 420, width: 200, height: 120, x: 40, y: 300 } as DOMRect;
    return base.call(this);
  };
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  stop?.();
  stop = undefined;
  if (root)
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

/// The reports as they come, and a promise for the next one: tests wait on the report, not a time.
function recorder() {
  const reports: OverlayRect[][] = [];
  const waiters: (() => void)[] = [];
  return {
    reports,
    post: (rects: OverlayRect[]) => {
      reports.push(rects);
      for (const resolve of waiters.splice(0)) resolve();
    },
    /// Resolves once a report arrives that `done` accepts.
    async until(done: (last: OverlayRect[] | undefined) => boolean) {
      while (!done(reports.at(-1)))
        await act(async () => {
          await new Promise<void>((resolve) => waiters.push(resolve));
        });
    },
  };
}

/// Two painted frames: the reporter measures on the frame after a change.
async function frames() {
  for (let i = 0; i < 2; i++)
    await act(async () => {
      await new Promise<void>((resolve) => requestAnimationFrame(() => resolve()));
    });
}

const CARD = { left: 40, top: 300, right: 240, bottom: 420, radius: 0, zoom: 1 };

test("an open composer popover reports its rect, and an empty list once it closes", async () => {
  const container = installDom();
  const record = recorder();
  stop = reportOverlays(document, record.post);
  await act(async () => {
    root = createRoot(container);
    root.render(<ContextRing used={111_000} size={475_000} />);
  });
  const ring = container.querySelector<HTMLButtonElement>(".acpmux-context-ring")!;
  await frames();
  expect(record.reports).toEqual([]);

  await act(async () => ring.focus());
  await record.until((last) => last?.length === 1);
  expect(record.reports.at(-1)).toEqual([CARD]);

  await act(async () => {
    document.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  await record.until((last) => last?.length === 0);
  expect(document.querySelector(".acpmux-context-card")).toBeNull();
  expect(record.reports.at(-1)).toEqual([]);
});

test("a popup already open when the panel shows is reported, and the stop clears it", async () => {
  const container = installDom();
  container.innerHTML = '<div class="ui-popup acpmux-context-card">menu</div>';
  const record = recorder();
  stop = reportOverlays(document, record.post);
  await record.until((last) => last !== undefined);
  expect(record.reports.at(-1)).toEqual([CARD]);
  stop();
  stop = undefined;
  expect(record.reports.at(-1)).toEqual([]);
});

test("a popup the App draws past the window's edge, or a hidden one, is not reported", async () => {
  const container = installDom();
  container.innerHTML =
    '<div class="ui-popup acpmux-context-card" data-escaped>escaped</div><div hidden><div class="ui-tooltip acpmux-context-card">hidden</div></div>';
  const record = recorder();
  stop = reportOverlays(document, record.post);
  await frames();
  expect(record.reports).toEqual([]);
});

test("under a trackpad pinch a popup's rect is where it shows, so the panel's cut-out zooms with it", async () => {
  // Leo, 2026-11-12: "when you e.g. zoom in to the ui with the trackpad it gives this super strange
  // kinda ghost glass in the back?" A Chromium pinch zooms the visual viewport, not the layout.
  const container = installDom();
  Object.defineProperty(window, "visualViewport", {
    value: { scale: 2, offsetLeft: 10, offsetTop: 100 },
    configurable: true,
  });
  container.innerHTML = '<div class="ui-popup acpmux-context-card">menu</div>';
  const record = recorder();
  stop = reportOverlays(document, record.post);
  await record.until((last) => last !== undefined);
  expect(record.reports.at(-1)).toEqual([{ left: 60, top: 400, right: 460, bottom: 640, radius: 0, zoom: 1 }]);
});

function withControlledFrames() {
  let scheduled = 0;
  let nextId = 1;
  const pending = new Map<number, FrameRequestCallback>();
  window.requestAnimationFrame = (callback: FrameRequestCallback) => {
    scheduled += 1;
    const id = nextId++;
    pending.set(id, callback);
    return id;
  };
  window.cancelAnimationFrame = (id: number) => {
    pending.delete(id);
  };
  const step = (count: number) => {
    let executed = 0;
    for (let i = 0; i < count; i++) {
      if (pending.size === 0) break;
      const batch = [...pending.entries()];
      pending.clear();
      for (const [, callback] of batch) {
        executed += 1;
        callback(i * 8.333);
      }
    }
    return executed;
  };
  return {
    step,
    pendingCount: () => pending.size,
    scheduled: () => scheduled,
    resetCount: () => {
      scheduled = 0;
    },
  };
}

test("settles to zero rAF callbacks for stationary, hidden, or escaped overlays and wakes on state changes", async () => {
  const container = installDom();
  const raf = withControlledFrames();
  let gcsCalls = 0;
  const origGcs = window.getComputedStyle.bind(window);
  window.getComputedStyle = ((el: Element, pseudo?: string | null) => {
    gcsCalls += 1;
    return origGcs(el, pseudo);
  }) as typeof window.getComputedStyle;

  const wrapper = document.createElement("div");
  wrapper.hidden = true;
  const popup = document.createElement("div");
  popup.className = "ui-popup acpmux-context-card";
  wrapper.appendChild(popup);
  container.appendChild(wrapper);

  const reports: OverlayRect[][] = [];
  stop = reportOverlays(document, (rects) => reports.push(rects));

  // Hidden overlay settles after STABLE_FRAMES and stops spinning rAF.
  const hiddenExecuted = raf.step(120);
  expect(hiddenExecuted).toBeLessThanOrEqual(4);
  expect(raf.pendingCount()).toBe(0);
  expect(reports).toEqual([]);

  // Unhiding the ancestor wakes measurement, reports the rect, then settles to 0 rAF/s.
  raf.resetCount();
  gcsCalls = 0;
  wrapper.hidden = false;
  await Promise.resolve();
  const shownExecuted = raf.step(120);
  expect(reports.at(-1)).toEqual([CARD]);
  expect(shownExecuted).toBeLessThanOrEqual(4);
  expect(gcsCalls).toBeLessThanOrEqual(4);
  expect(raf.pendingCount()).toBe(0);

  // Moving the popup via inline style wakes measurement and reports the updated rect.
  let left = 40;
  popup.getBoundingClientRect = () =>
    ({ left, top: 300, right: left + 200, bottom: 420, width: 200, height: 120, x: left, y: 300 }) as DOMRect;
  raf.resetCount();
  left = 120;
  popup.style.left = "120px";
  await Promise.resolve();
  const movedExecuted = raf.step(120);
  expect(reports.at(-1)).toEqual([{ left: 120, top: 300, right: 320, bottom: 420, radius: 0, zoom: 1 }]);
  expect(movedExecuted).toBeLessThanOrEqual(4);
  expect(raf.pendingCount()).toBe(0);

  // Escaping the popup clears the cut-out and settles back to 0 rAF/s.
  popup.setAttribute("data-escaped", "");
  await Promise.resolve();
  const escapedExecuted = raf.step(120);
  expect(reports.at(-1)).toEqual([]);
  expect(escapedExecuted).toBeLessThanOrEqual(4);
  expect(raf.pendingCount()).toBe(0);
});

test("pauses rAF while the page is hidden and resumes when visible again", async () => {
  const container = installDom();
  const raf = withControlledFrames();
  const popup = document.createElement("div");
  popup.className = "ui-popup acpmux-context-card";
  container.appendChild(popup);

  document.documentElement.setAttribute("data-cmux-page-hidden", "");
  const reports: OverlayRect[][] = [];
  stop = reportOverlays(document, (rects) => reports.push(rects));

  expect(raf.step(120)).toBe(0);
  expect(raf.pendingCount()).toBe(0);
  expect(reports).toEqual([]);

  document.documentElement.removeAttribute("data-cmux-page-hidden");
  await Promise.resolve();
  const visibleExecuted = raf.step(120);
  expect(reports.at(-1)).toEqual([CARD]);
  expect(visibleExecuted).toBeLessThanOrEqual(4);
  expect(raf.pendingCount()).toBe(0);

  // Unmounting the last overlay while hidden immediately clears the cut-out without rAF.
  document.documentElement.setAttribute("data-cmux-page-hidden", "");
  await Promise.resolve();
  raf.resetCount();
  popup.remove();
  await Promise.resolve();
  expect(raf.scheduled()).toBe(0);
  expect(reports.at(-1)).toEqual([]);
});

test("skips transcript row and inert-subtree churn without querySelectorAll or spurious rAFs", async () => {
  const container = installDom();
  const raf = withControlledFrames();
  const thread = document.createElement("div");
  thread.className = "acpmux-thread";
  const inert = document.createElement("div");
  inert.setAttribute("data-host-glass-inert", "");
  const popup = document.createElement("div");
  popup.className = "ui-popup acpmux-context-card";
  container.append(thread, inert, popup);

  const reports: OverlayRect[][] = [];
  stop = reportOverlays(document, (rects) => reports.push(rects));
  raf.step(10);
  expect(raf.pendingCount()).toBe(0);

  let qsaCalls = 0;
  const origQsa = window.Element.prototype.querySelectorAll;
  window.Element.prototype.querySelectorAll = function (this: Element, selector: string) {
    qsaCalls += 1;
    return origQsa.call(this, selector);
  };
  raf.resetCount();

  // Simulate 120Hz virtualized scroll mounts, streaming block appends, and unmounts.
  const rows: Element[] = [];
  for (let i = 0; i < 200; i++) {
    const row = document.createElement("div");
    row.setAttribute("data-row-id", `row-${i}`);
    row.innerHTML = "<p><span>token</span><code>code</code></p>";
    thread.appendChild(row);
    rows.push(row);
  }
  const inertBlock = document.createElement("div");
  inertBlock.innerHTML = "<span>ignored</span>";
  inert.appendChild(inertBlock);
  await Promise.resolve();

  for (const row of rows) {
    const p = document.createElement("p");
    p.innerHTML = "<span>delta</span>";
    row.appendChild(p);
  }
  await Promise.resolve();

  // Unrelated scroll and transition events on transcript rows must not wake the loop.
  thread.dispatchEvent(new window.Event("scroll", { bubbles: false }));
  rows[0]!.dispatchEvent(new window.Event("transitionrun", { bubbles: true }));

  for (const row of rows) row.remove();
  inertBlock.remove();
  await Promise.resolve();

  expect(qsaCalls).toBe(0);
  expect(raf.scheduled()).toBe(0);
  expect(raf.pendingCount()).toBe(0);
});

test("clears the cut-out if the page hides after the last overlay unmounts before the frame runs", async () => {
  const container = installDom();
  const raf = withControlledFrames();
  const popup = document.createElement("div");
  popup.className = "ui-popup acpmux-context-card";
  container.appendChild(popup);

  const reports: OverlayRect[][] = [];
  stop = reportOverlays(document, (rects) => reports.push(rects));
  raf.step(10);
  expect(reports.at(-1)).toEqual([CARD]);

  // Remove the popup while visible (queues a clear frame), then hide before that frame runs.
  popup.remove();
  await Promise.resolve();
  expect(raf.pendingCount()).toBe(1);

  document.documentElement.setAttribute("data-cmux-page-hidden", "");
  await Promise.resolve();
  expect(raf.pendingCount()).toBe(0);
  expect(reports.at(-1)).toEqual([]);

  // Showing the page again leaves no stale cut-out and schedules no extra frames.
  raf.resetCount();
  document.documentElement.removeAttribute("data-cmux-page-hidden");
  await Promise.resolve();
  expect(raf.scheduled()).toBe(0);
  expect(reports.at(-1)).toEqual([]);
});
