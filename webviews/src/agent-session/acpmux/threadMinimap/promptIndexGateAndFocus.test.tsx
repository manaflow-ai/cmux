import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";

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

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { ThreadMinimap } = await import("./ThreadMinimap");
const { FOCUS_MODALITY_ATTRIBUTE } = await import("../../../ui/focusModality");
const { PromptHeads } = await import("../promptHeads");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

function makeRows(count: number) {
  return Array.from({ length: count }, (_, i) => ({
    id: `user-${i + 1}`,
    kind: "user" as const,
    text: `Prompt ${i + 1}`,
    promptId: `p-${i + 1}`,
    version: 1,
    at: i + 1,
  }));
}

function makeLayout(count: number) {
  const tops = Array.from({ length: count }, (_, i) => i * 200);
  const heights = Array.from({ length: count }, () => 40);
  return { tops, heights, totalHeight: count * 200 };
}

const nextFrame = () => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));

test("ThreadMinimap stays unmounted while promptIndexPending is true and mounts once when ready", async () => {
  const host = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(host);
  const scroller = { current: host };
  const rows = makeRows(4);
  const layout = makeLayout(4);
  const earlier = PromptHeads.of([
    { seq: -200, at: 1, text: "Earlier native prompt 1" },
    { seq: -100, at: 2, text: "Earlier native prompt 2" },
  ]);

  const root = createRoot(host);
  await act(async () => {
    root.render(
      <ThreadMinimap
        rows={rows}
        layout={layout}
        scrollTop={0}
        scrolls={true}
        scroller={scroller}
        viewportHeight={600}
        width={1000}
        sessionId="sess-gate"
        earlier={PromptHeads.EMPTY}
        promptIndexPending={true}
      />,
    );
  });
  expect(host.querySelector(".acpmux-minimap__rail")).toBeNull();

  await act(async () => {
    root.render(
      <ThreadMinimap
        rows={rows}
        layout={layout}
        scrollTop={0}
        scrolls={true}
        scroller={scroller}
        viewportHeight={600}
        width={1000}
        sessionId="sess-gate"
        earlier={earlier}
        promptIndexPending={false}
      />,
    );
    await nextFrame();
    await nextFrame();
  });
  const ticks = host.querySelectorAll("[data-tick]");
  expect(ticks.length).toBe(6);

  await act(async () => root.unmount());
  host.remove();
});

test("non-keyboard focus restoration never sticks a tick in active/focused magnification", async () => {
  const host = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(host);
  const scroller = { current: host };
  const rows = makeRows(5);
  const layout = makeLayout(5);

  dom.window.document.documentElement.setAttribute(FOCUS_MODALITY_ATTRIBUTE, "pointer");
  const root = createRoot(host);
  await act(async () => {
    root.render(
      <ThreadMinimap
        rows={rows}
        layout={layout}
        scrollTop={0}
        scrolls={true}
        scroller={scroller}
        viewportHeight={600}
        width={1000}
        sessionId="sess-focus"
      />,
    );
    await nextFrame();
    await nextFrame();
  });

  const secondTick = host.querySelectorAll<HTMLButtonElement>("[data-tick]")[1] ?? null;
  expect(secondTick).not.toBeNull();
  await act(async () => {
    secondTick!.focus();
  });
  // Pointer/reactivation focus must never flip the tick to `active` (stuck wide white bar).
  expect(secondTick!.dataset.tone).not.toBe("active");

  await act(async () => root.unmount());
  dom.window.document.documentElement.removeAttribute(FOCUS_MODALITY_ATTRIBUTE);
  host.remove();
});
