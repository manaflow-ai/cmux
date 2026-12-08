// Regression tests for rapid timeline rail scrolling with an open preview popover:
// 1. A fast jump of `list.scrollTop` must update `listTop`, `hovered`, `cardRow`, and `PreviewCard`
//    transform synchronously inside the same `flushSync` commit so the card never teleports to the
//    top edge (`cardCenter < 0`) or leaves the hovered tick lagging/unlit behind the scroll.
// 2. A pointer event landing on a virtualized `.acpmux-minimap__gap` spacer mid-fling resolves the
//    row at `clientY` instead of blinking the preview card out.
// 3. `ZipperWave.followRow` clears distant ticks immediately when the list scrolls under a still
//    pointer so no shrinking ghost wave rides 15-30 rows away from the cursor.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";
import { railFrame } from "./support/railFrame";

(globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments = { "thread-minimap-layout": "compact" };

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
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  matchMedia: (query: string) => ({ matches: query.includes("reduce"), media: query }),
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
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const VIEWPORT = 600;
const PANE = 1040;
const LIST_TOP = 100;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => VIEWPORT });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => PANE });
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
dom.window.HTMLElement.prototype.scrollTo = function (this: HTMLElement, options?: ScrollToOptions | number) {
  this.scrollTop = typeof options === "number" ? 0 : (options?.top ?? 0);
} as typeof HTMLElement.prototype.scrollTo;

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");
const { ZipperWave, WAVE_PROPERTY } = await import("../src/agent-session/acpmux/threadMinimap/hoverWave");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const document = dom.window.document;
const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const chat = (count: number) =>
  Array.from({ length: count }, (_, index) => [
    row(`user-${index + 1}`, "user", `Question ${index}`),
    row(`t${index}-answer`, "assistant", `Answer ${index}.`),
    { ...row(`t${index}-end`, "turnSummary"), status: "completed", durationMs: 1_000 },
  ]).flat();

const parseTranslateY = (transform: string): number => {
  const match = /translate3d\([^,]+,\s*([-\d.]+)px/.exec(transform);
  return match ? Number(match[1]) : Number.NaN;
};

test("fast rail scroll updates active tick, card content, and card transform synchronously in one commit", async () => {
  const host = document.createElement("div");
  document.body.append(host);
  const root = createRoot(host);
  await act(async () =>
    root.render(
      <VirtualTranscript
        rows={turnView(chat(200), new Set())}
        sessionId="minimap-fast-scroll-popover"
        onToggleActivity={() => {}}
        expanded={new Set()}
      />,
    ),
  );
  await railFrame();
  try {
    const list = host.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    expect(list).not.toBeNull();
    const pitch = Number.parseFloat(list.style.getPropertyValue("--acpmux-minimap-pitch")) || 10;
    list.getBoundingClientRect = () =>
      ({
        top: LIST_TOP,
        left: 10,
        right: 46,
        bottom: LIST_TOP + 480,
        width: 36,
        height: 480,
        x: 10,
        y: LIST_TOP,
        toJSON: () => ({}),
      }) as DOMRect;

    // Wheel the rail to enter rail-browsing mode, then position at scrollTop = 0 so tick 20 sits near the middle.
    await act(async () => {
      list.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true }));
      list.scrollTop = 0;
      list.dispatchEvent(new dom.window.Event("scroll"));
    });

    const pointerY = LIST_TOP + 20.5 * pitch;
    const PointerCtor =
      (dom.window as unknown as { PointerEvent?: typeof MouseEvent }).PointerEvent ?? dom.window.MouseEvent;
    const tick20 = list.querySelector<HTMLElement>('[data-tick="20"]')!;
    expect(tick20).not.toBeNull();
    await act(async () => {
      tick20.dispatchEvent(
        new PointerCtor("pointerover", { bubbles: true, clientX: 25, clientY: pointerY, relatedTarget: document.body }),
      );
    });

    const card = () => host.querySelector<HTMLElement>(".acpmux-minimap__card");
    expect(card()).not.toBeNull();
    expect(card()!.textContent).toContain("Question 20");
    expect(list.querySelector('[data-tone="active"]')?.getAttribute("data-tick")).toBe("20");
    const yAtRest = parseTranslateY(card()!.style.transform);
    expect(Number.isFinite(yAtRest)).toBe(true);

    // Jump down 60 rows in a single scroll event and inspect IMMEDIATELY (synchronously before any rAF).
    await act(async () => {
      list.scrollTop = 60 * pitch;
      list.dispatchEvent(new dom.window.Event("scroll"));
      // Synchronous assertions inside the same turn — before any rAF or timer runs.
      expect(list.querySelector('[data-tone="active"]')?.getAttribute("data-tick")).toBe("80");
      expect(card()).not.toBeNull();
      expect(card()!.textContent).toContain("Question 80");
      const yAfterDown = parseTranslateY(card()!.style.transform);
      expect(Math.abs(yAfterDown - yAtRest)).toBeLessThanOrEqual(pitch);
    });

    // Jump right back up to scrollTop = 0 in a single scroll event.
    await act(async () => {
      list.scrollTop = 0;
      list.dispatchEvent(new dom.window.Event("scroll"));
      expect(list.querySelector('[data-tone="active"]')?.getAttribute("data-tick")).toBe("20");
      expect(card()).not.toBeNull();
      expect(card()!.textContent).toContain("Question 20");
      const yAfterUp = parseTranslateY(card()!.style.transform);
      expect(Math.abs(yAfterUp - yAtRest)).toBeLessThanOrEqual(pitch);
    });
  } finally {
    await act(async () => root.unmount());
    host.remove();
  }
});

test("pointermove over a virtualized gap spacer during a fast fling keeps the preview card open", async () => {
  const host = document.createElement("div");
  document.body.append(host);
  const root = createRoot(host);
  await act(async () =>
    root.render(
      <VirtualTranscript
        rows={turnView(chat(200), new Set())}
        sessionId="minimap-gap-hover"
        onToggleActivity={() => {}}
        expanded={new Set()}
      />,
    ),
  );
  await railFrame();
  try {
    const list = host.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    const pitch = Number.parseFloat(list.style.getPropertyValue("--acpmux-minimap-pitch")) || 10;
    list.getBoundingClientRect = () =>
      ({
        top: LIST_TOP,
        left: 10,
        right: 46,
        bottom: LIST_TOP + 480,
        width: 36,
        height: 480,
        x: 10,
        y: LIST_TOP,
        toJSON: () => ({}),
      }) as DOMRect;
    await act(async () => {
      list.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true }));
      list.scrollTop = 60 * pitch;
      list.dispatchEvent(new dom.window.Event("scroll"));
    });
    const pointerY = LIST_TOP + 20.5 * pitch;
    const PointerCtor =
      (dom.window as unknown as { PointerEvent?: typeof MouseEvent }).PointerEvent ?? dom.window.MouseEvent;
    await act(async () => {
      list
        .querySelector<HTMLElement>('[data-tick="80"]')!
        .dispatchEvent(
          new PointerCtor("pointerover", { bubbles: true, clientX: 25, clientY: pointerY, relatedTarget: document.body }),
        );
    });
    const gap = list.querySelector<HTMLElement>(".acpmux-minimap__gap");
    expect(gap).not.toBeNull();
    await act(async () => {
      gap!.dispatchEvent(new PointerCtor("pointermove", { bubbles: true, clientX: 25, clientY: pointerY }));
    });
    expect(host.querySelector(".acpmux-minimap__card")).not.toBeNull();
    expect(list.querySelector('[data-tone="active"]')?.getAttribute("data-tick")).toBe("80");
  } finally {
    await act(async () => root.unmount());
    host.remove();
  }
});

test("ZipperWave.followRow clears distant ticks immediately without leaving a ghost wave", () => {
  const prevMatchMedia = scope.matchMedia;
  scope.matchMedia = () => ({ matches: false, media: "" });
  const prevMotion = document.documentElement.style.getPropertyValue("--agent-motion-in");
  document.documentElement.style.removeProperty("--agent-motion-in");
  const rail = document.createElement("nav");
  const list = document.createElement("ol");
  rail.append(list);
  document.body.append(rail);
  const bars: HTMLElement[] = [];
  for (let i = 0; i < 80; i += 1) {
    const tick = document.createElement("button");
    tick.dataset.tick = String(i);
    const bar = document.createElement("span");
    bar.className = "acpmux-minimap__bar";
    tick.append(bar);
    list.append(tick);
    bars.push(bar);
  }
  const wave = new ZipperWave(
    () => rail,
    () => list,
    () => 80,
    10,
  );
  try {
    wave.aimRow(20);
    expect(bars[20]!.style.getPropertyValue(WAVE_PROPERTY)).toBe("1");
    // Simulate a fast 30-row scroll under a still pointer.
    wave.followRow(50);
    expect(bars[50]!.style.getPropertyValue(WAVE_PROPERTY)).toBe("1");
    expect(Number(bars[49]!.style.getPropertyValue(WAVE_PROPERTY))).toBeGreaterThan(0);
    // Every tick around the old row 20 must be cleared immediately (no detached ghost wave).
    for (let i = 16; i <= 24; i += 1) expect(bars[i]!.style.getPropertyValue(WAVE_PROPERTY)).toBe("");
  } finally {
    wave.leave();
    rail.remove();
    scope.matchMedia = prevMatchMedia;
    if (prevMotion) document.documentElement.style.setProperty("--agent-motion-in", prevMotion);
  }
});
