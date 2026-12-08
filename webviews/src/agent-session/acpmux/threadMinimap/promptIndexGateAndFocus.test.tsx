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
const { drawWaitingTicksForTests } = await import("./ticksFrame");
const { FOCUS_MODALITY_ATTRIBUTE } = await import("../../../ui/focusModality");
const { PromptHeads } = await import("../promptHeads");
const { partitionStoreRows } = await import("../direct/promptHeadDedup");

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
  });
  const rail = host.querySelector<HTMLElement>(".acpmux-minimap__rail");
  expect(rail).not.toBeNull();
  // Arriving after 100% prompt collection must set `data-arrive` (fade-in) AND paint ticks in the same commit.
  expect(rail!.dataset.arrive).toBe("true");
  const ticks = host.querySelectorAll("[data-tick]");
  expect(ticks.length).toBe(6);

  await act(async () => root.unmount());
  host.remove();
});

test("partitionStoreRows preserves constant total ticks as v2 ChatRowStore window slides and evicts bottom rows", () => {
  const allHeads = PromptHeads.of(
    Array.from({ length: 10 }, (_, i) => ({
      seq: i < 4 ? -400 + i * 100 : (i - 3) * 10,
      at: 1_700_000_000_000 + i * 1000,
      text: i === 5 ? "[relay:chief] stripped body text" : `Prompt number ${i}`,
      ...(i >= 4 ? { promptId: `pid-${i}` } : {}),
    })),
  );

  // Window at bottom (prompts 6..9 loaded): earlier = 0..5 (6), later = [] (0). Total = 10.
  const bottomWindow = [6, 7, 8, 9].map((i) => ({
    kind: "user",
    at: Math.floor((1_700_000_000_000 + i * 1000) / 1000) * 1000,
    text: `Prompt number ${i}`,
    promptId: `pid-${i}`,
  }));
  const pBottom = partitionStoreRows(allHeads, bottomWindow);
  expect(pBottom.earlier.length).toBe(6);
  expect(pBottom.later.length).toBe(0);
  expect(pBottom.earlier.length + bottomWindow.length + pBottom.later.length).toBe(10);

  // Scrolled up to middle (prompts 3..6 loaded; bottom 7..9 evicted by STORE_MAX_ROWS, row 5 stripped with `resend`):
  // earlier = 0..2 (3), held = 3..6 (4), later = 7..9 (3). Total = 10!
  const midWindow = [3, 4, 5, 6].map((i) => ({
    kind: "user",
    at: Math.floor((1_700_000_000_000 + i * 1000) / 1000) * 1000,
    text: i === 5 ? "stripped body text" : `Prompt number ${i}`,
    ...(i === 5 ? { resend: "[relay:chief] stripped body text" } : {}),
  }));
  const pMid = partitionStoreRows(allHeads, midWindow);
  expect(pMid.earlier.length).toBe(3);
  expect(pMid.later.length).toBe(3);
  expect(pMid.earlier.length + midWindow.length + pMid.later.length).toBe(10);

  // Scrolled to top (prompts 0..2 loaded; prompts 3..9 evicted):
  // earlier = [] (0), held = 0..2 (3), later = 3..9 (7). Total = 10!
  const topWindow = [0, 1, 2].map((i) => ({
    kind: "user",
    at: Math.floor((1_700_000_000_000 + i * 1000) / 1000) * 1000,
    text: `Prompt number ${i}`,
  }));
  const pTop = partitionStoreRows(allHeads, topWindow);
  expect(pTop.earlier.length).toBe(0);
  expect(pTop.later.length).toBe(7);
  expect(pTop.earlier.length + topWindow.length + pTop.later.length).toBe(10);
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
  });
  await act(async () => {
    drawWaitingTicksForTests();
  });

  const secondTick = host.querySelector<HTMLButtonElement>('[data-tick="1"]');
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
