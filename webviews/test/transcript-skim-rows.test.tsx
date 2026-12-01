// Skim rows (conversation/skimRows.experiment.ts): a scrollbar drag or fling through a long chat moving
// more than a viewport a frame built nearly every row fresh each frame, most of a 33 ms frame at 20,000
// rows (bench/transcript-scroll-up.bench.ts MODE=drag). With the experiment on, those frames mount
// stand-ins; the full rows return once a frame moves a viewport or less, at the same offset.
//
// jsdom has no layout: this checks what each frame mounts and that the swap moves no offset.
import { afterAll, afterEach, expect, setDefaultTimeout, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { turnView } from "../src/agent-session/acpmux/conversation/turns";
import { teardownDom } from "./support/domTeardown";

// The whole transcript renders once per frame; jsdom is slow at it.
setDefaultTimeout(60_000);

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});

const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
// Pierre's registered elements read their own DOM constructors at import time.
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

// The clock the rail reads a fling's speed from: a 60 Hz frame per frame the test runs, however long
// jsdom takes to render it.

// jsdom has no layout: a 600 px viewport over a long conversation, and scroll offsets the test moves.
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 600 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 1040 });
const offsets = new WeakMap<object, number>();
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollTop", {
  configurable: true,
  get(this: object) {
    return offsets.get(this) ?? 0;
  },
  set(this: object, value: number) {
    offsets.set(this, value);
  },
});

const { act } = await import("react");
// A reader's frame: their wheel up (it ends following), the offset it reached, then the scroll event.
const scrolledFrame = (target: HTMLElement, top: number) =>
  act(async () => {
    target.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true }));
    target.scrollTop = top;
    target.dispatchEvent(new dom.window.Event("scroll"));
    await new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(null)));
  });
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");

const setArm = (arm: "on" | "off") => {
  (globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments = { "skim-rows": arm };
};
afterEach(() => {
  delete (globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments;
});
afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const TURNS = 300;
const turns = Array.from({ length: TURNS }, (_, index) => [
  row(`user-${index + 1}`, "user", `Question ${index}`),
  row(`t${index}-answer`, "assistant", `Answer ${index}.\n\nWith a second paragraph so the turn has height.`),
  { ...row(`t${index}-end`, "turnSummary"), status: "completed", durationMs: 1_000 },
]).flat();

/// The full rows mounted in the scroller, by id.
const fullRows = (document: Document) =>
  [...document.querySelectorAll<HTMLElement>(".acpmux-scroll .acpmux-row[data-row-id]")].map(
    (each) => each.dataset.rowId!,
  );

/// Opens the chat with `arm`, drags up in 1,500 px frames (more than the 600 px viewport each), and
/// returns what each phase mounted: during the drag, after one slow frame, and the offset at each.
async function drag(arm: "on" | "off") {
  setArm(arm);
  const document = dom.window.document;
  const host = document.createElement("div");
  document.body.append(host);
  const root = createRoot(host);
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          rows={turnView(turns, new Set())}
          sessionId={`skim-${arm}`}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    await act(async () => {
      await new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(null)));
    });
    const scroller = host.querySelector<HTMLElement>(".acpmux-scroll")!;
    const bottom = scroller.scrollTop;
    expect(bottom).toBeGreaterThan(20_000);
    let top = bottom;
    for (let frame = 0; frame < 6; frame += 1) {
      top -= 1_500;
      await scrolledFrame(scroller, top);
    }
    const dragging = fullRows(host as unknown as Document);
    const standIns = host.querySelectorAll(".acpmux-scroll div[style*='position: absolute']:empty").length;
    // One slow frame (a viewport or less): the drag has slowed.
    top -= 200;
    await scrolledFrame(scroller, top);
    const slowed = fullRows(host as unknown as Document);
    return { dragging, standIns, slowed, top, after: scroller.scrollTop };
  } finally {
    await act(async () => root.unmount());
    host.remove();
  }
}

test("a drag faster than a viewport a frame mounts only its on-screen rows with skim-rows on", async () => {
  const on = await drag("on");
  const off = await drag("off");
  // Off (the default) builds the view, its lead and its trail in full every drag frame.
  expect(off.dragging.length).toBeGreaterThan(3);
  // On, the rows on screen are full (the view is never blank) and the rest are stand-ins at their
  // placed boxes: fewer full rows built a frame, each one the default would also have built.
  expect(on.dragging.length).toBeGreaterThan(0);
  expect(on.dragging.length).toBeLessThan(off.dragging.length);
  for (const id of on.dragging) expect(off.dragging).toContain(id);
  expect(on.standIns).toBeGreaterThan(0);
});

test("once the drag slows, skim-rows swaps the same full rows in at the same offset", async () => {
  const on = await drag("on");
  const off = await drag("off");
  // The swap back mounts exactly the rows the default arm draws at that offset ...
  expect(on.slowed.length).toBeGreaterThan(3);
  expect(on.slowed).toEqual(off.slowed);
  // ... and moves no offset: the reader's place holds across the swap.
  expect(on.after).toBe(on.top);
  expect(off.after).toBe(off.top);
});
