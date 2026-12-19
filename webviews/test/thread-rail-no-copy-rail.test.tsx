// Only the live scroll rail draws: the relaunch copy (chatSnapshot/capture.ts) carries no rail and no
// tick. The copy's rail was a stand-in laid out at the size and prompt count the copy was written at,
// and it drew beside the live rail as a second, offset column of ticks, a few rows or a whole column
// of a different length (Leo, 2026-12-13: "the placeholder scroll rail is kinda bad sometimes because
// it causes doubling ups.. maybe we should justnot have the scrol rail skeleton placeholder drawn").
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { turnView } from "../src/agent-session/acpmux/conversation/turns";
import { teardownDom } from "./support/domTeardown";
(globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments = {
  "thread-minimap-layout": "compact",
};

const dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const frames = new Map<number, (time: number) => void>();
let nextFrame = 1;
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
  requestAnimationFrame: (run: (time: number) => void) => {
    const id = nextFrame++;
    frames.set(id, run);
    return id;
  },
  cancelAnimationFrame: (id: number) => frames.delete(id),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
dom.window.requestAnimationFrame = replacements.requestAnimationFrame as typeof dom.window.requestAnimationFrame;
dom.window.cancelAnimationFrame = replacements.cancelAnimationFrame as typeof dom.window.cancelAnimationFrame;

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
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { captureSnapshot } = await import("../src/agent-session/acpmux/chatSnapshot/capture");
const { SNAPSHOT_HOST_TAG } = await import("../src/agent-session/acpmux/chatSnapshot/shared");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
  delete (globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments;
});

const paint = () =>
  act(async () => {
    const due = [...frames.values()];
    frames.clear();
    for (const run of due) run(performance.now());
    for (let turn = 0; turn < 5; turn++) await new Promise((resolve) => setTimeout(resolve, 0));
  });

const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const chat = (session: string, count: number) =>
  Array.from({ length: count }, (_, index) => [
    row(`${session}-t${index}-user`, "user", `Question ${index}`),
    row(`${session}-t${index}-answer`, "assistant", `Answer ${index}.`),
    { ...row(`${session}-t${index}-end`, "turnSummary"), status: "completed", durationMs: 1_000 },
  ]).flat();

const doc = dom.window.document;
/// Every tick and rail on screen: the live page's and any drawn copy's (its shadow root).
const drawn = (selector: string) => {
  const copy = doc.querySelector(SNAPSHOT_HOST_TAG)?.shadowRoot;
  return doc.querySelectorAll(selector).length + (copy ? copy.querySelectorAll(selector).length : 0);
};

test("the relaunch copy carries no rail, so only the live rail's ticks draw, one column", async () => {
  const root = createRoot(doc.getElementById("root")!);
  const view = (count: number) => (
    <VirtualTranscript
      rows={turnView(chat("chat", count), new Set())}
      sessionId="chat"
      onToggleActivity={() => {}}
      expanded={new Set()}
    />
  );
  try {
    // The chat as it was when the copy was written: 48 prompts, the rail drawn with all its ticks.
    await act(async () => root.render(view(48)));
    await paint();
    expect(doc.querySelectorAll(".acpmux-minimap__tick").length).toBe(48);
    const snapshot = captureSnapshot(doc, "theme");
    expect(snapshot).toBeDefined();
    // The copy leaves the rail out whole: no rail, no list, no tick, no spacer standing in for one.
    expect(snapshot!.html).not.toContain("acpmux-minimap");
    expect(snapshot!.html).not.toContain("data-tick");

    // The next launch draws that copy over its live page, which holds a different number of prompts
    // (the count the index names, a shorter kept tail): the copy adds no column beside the live one.
    const host = doc.createElement(SNAPSHOT_HOST_TAG);
    host.attachShadow({ mode: "open" }).innerHTML = snapshot!.html;
    doc.body.appendChild(host);
    await act(async () => root.render(view(30)));
    await paint();
    expect(drawn(".acpmux-minimap__rail")).toBe(1);
    expect(drawn(".acpmux-minimap__tick")).toBe(30);
    host.remove();
  } finally {
    await act(async () => root.unmount());
  }
});
