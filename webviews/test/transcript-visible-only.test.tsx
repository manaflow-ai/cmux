// The chat transcript draws what is visible (the visible-only rule): a chat of 100 turns and one of
// 5,000 turns mount about the same rows, one viewport plus overscan, never one row per message. The
// other list surfaces prove this in their own `*-visible-only.test.tsx`; the transcript had only the
// gallery's "Fixture did not exercise virtualization" check, which a small fixture can pass.
// Leo, 2026-11-28: "we draw the visible area, right? Like, that's what we're supposed to do. ...
// there are so many places where I'm pretty sure we're just, like, drawing the whole list.
// And we need to be able to, like, guard against that stuff."
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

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
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

/** An 800 px tall chat pane, 760 px wide. */
const PANE = 800;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => PANE });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { ChatTimeline } = await import("../src/agent-session/acpmux/timeline/ChatTimeline");
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");
const { assistant, summary, user } = await import("../src/gallery/fixtures/acpmux");
const { TRANSCRIPT_ROW } = await import("../src/agent-session/acpmux/transcriptSelectors");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const chat = (turns: number) =>
  turnView(
    Array.from({ length: turns }, (_, index) => [
      user(`Review pass ${index + 1}.`, turns - index, { id: `prompt-${index}` }),
      assistant("The receipt matches the current branch.\n\nThe next pass can proceed.", turns - index, {
        id: `answer-${index}`,
      }),
      summary(turns - index, { id: `footer-${index}`, status: "completed" }),
    ]).flat(),
    new Set(),
  );

async function mount(turns: number) {
  const rows = chat(turns);
  const host = dom.window.document.getElementById("root")!;
  const root = createRoot(host);
  try {
    await act(async () =>
      root.render(<ChatTimeline rows={rows} onToggleActivity={() => {}} expanded={new Set()} />),
    );
    await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
    return {
      rows: rows.length,
      mounted: host.querySelectorAll(TRANSCRIPT_ROW).length,
      nodes: host.querySelectorAll("*").length,
    };
  } finally {
    await act(async () => root.unmount());
  }
}

test("a chat of 100 and of 5,000 turns mounts the same few rows, not one per message", async () => {
  const small = await mount(100);
  const large = await mount(5_000);
  console.log(JSON.stringify({ small, large }));
  for (const run of [small, large]) {
    expect(run.mounted).toBeGreaterThan(0);
    // One viewport and its overscan; a whole-list render would mount every one of the chat's rows.
    expect(run.mounted).toBeLessThan(Math.min(run.rows, 120));
  }
  // The DOM does not grow with the chat: 50x the history, at most a few rows (the tail's overscan) and
  // 20% more elements (the scroll spacer's estimate of a longer history), never 50x.
  expect(large.mounted).toBeLessThanOrEqual(small.mounted + 6);
  expect(large.nodes).toBeLessThanOrEqual(small.nodes * 1.2);
});
