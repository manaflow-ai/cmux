// l10n-allow-file: test fixture messages, not shipped UI.
// A short page still loading its older history sits at the view's foot (#51174), with the older history's
// spinner over it. While its turn runs, nothing in view moves down
// (https://github.com/manaflow-ai/cmux/issues/66758: "the transcript keeps shifting up and down"): the live
// row at the bottom grows as the agent works and the view follows it up, and when a row there draws
// shorter (a Thinking block folding, a live line giving way to a shorter row), no row moves back down:
// the room it gave back stays under the last row, and the next growth fills it before anything moves.
// A followed chat taller than the view keeps the same rule (conversation/roomUnder.ts `tailHoldFor`).
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { importWithDom } from "./support/importWithDom";
const { TRANSCRIPT_ROW } = await importWithDom(() => import("../src/agent-session/acpmux/transcriptSelectors"));
import { teardownDom } from "./support/domTeardown";
const { installTranscriptScrollHeight } = await importWithDom(() => import("./support/transcriptScrollHeight"));

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
// Each element's ResizeObserver callback, which the test fires as a redrawn row would.
const observers = new Map<Element, (entries: { target: Element }[]) => void>();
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
    constructor(private readonly callback: (entries: { target: Element }[]) => void) {}
    observe(target: Element) {
      observers.set(target, this.callback);
    }
    unobserve(target: Element) {
      observers.delete(target);
    }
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
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => VIEWPORT });
installTranscriptScrollHeight(dom.window);
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
const offsets = new WeakMap<object, number>();
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollTop", {
  configurable: true,
  get(this: object) {
    return offsets.get(this) ?? 0;
  },
  set(this: object, value: number) {
    offsets.set(this, Math.max(0, value));
  },
});
// jsdom has no layout: each row draws at a height the test sets.
const drawnHeights = new Map<string, number>();
const drawnHeight = (id: string) => drawnHeights.get(id) ?? 48;
dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
  const height = this.dataset.rowId ? drawnHeight(this.dataset.rowId) : 0;
  return { x: 0, y: 0, top: 0, left: 0, right: 0, bottom: height, width: 0, height, toJSON() {} } as DOMRect;
};
const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { ChatTimeline } = await import("../src/agent-session/acpmux/timeline/ChatTimeline");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

let at = Date.now() - 60_000;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: (at += 1_000),
  ...extra,
});

/// A row's place in the thread: a whole px in `top`, and the rest of the px in `marginTop` (RowFrame.tsx).
const placedTop = (node: HTMLElement) =>
  Number.parseFloat(node.style.top) + (Number.parseFloat(node.style.marginTop) || 0);

/// Where each mounted row is drawn in the view: its place in the thread, less the view's offset.
function drawnTops(): Map<string, number> {
  const scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const thread = dom.window.document.querySelector<HTMLElement>(".acpmux-thread")!;
  const threadTop = Number.parseFloat(thread.style.top) || 0;
  const tops = new Map<string, number>();
  for (const node of dom.window.document.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW))
    tops.set(node.dataset.rowId!, threadTop + placedTop(node) - scroller.scrollTop);
  return tops;
}

/// Every row drawn at both reads that moved down between them.
function drops(before: Map<string, number>, after: Map<string, number>): string[] {
  const out: string[] = [];
  for (const [id, top] of after) {
    const was = before.get(id);
    if (was !== undefined && top - was > 0.5) out.push(`${id} +${Math.round((top - was) * 10) / 10}px`);
  }
  return out;
}

/// Plays a running turn's live row growing and drawing shorter under `history`, and returns every row in
/// view that moved down at each step (none may), with the view's room under the last row at the end.
async function play(session: string, history: AcpmuxRow[], loadsOlder: boolean) {
  const prompt = row(`${session}-p`, "user", { text: "Drop the New Tab chip and build a tagged dev build." });
  let live = row(`${session}-a`, "assistant", { text: "Looking at the chip", streaming: true });
  drawnHeights.set(prompt.id, 96);
  drawnHeights.set(live.id, 48);
  const root = createRoot(dom.window.document.getElementById("root")!);
  // The older page never lands while the turn runs: its spinner stays.
  const onLoadOlder = () => new Promise<void>(() => {});
  let working = true;
  const draw = async () =>
    act(async () =>
      root.render(
        <ChatTimeline
          rows={[...history, prompt, live]}
          working={working}
          onToggleActivity={() => {}}
          expanded={new Set()}
          canLoadOlder={loadsOlder}
          onLoadOlder={loadsOlder ? onLoadOlder : undefined}
          sessionId={session}
        />,
      ),
    );
  const redraw = async (height: number) => {
    drawnHeights.set(live.id, height);
    live = { ...live, version: live.version + 1, text: `${live.text}.` };
    await draw();
    const node = dom.window.document.querySelector(`[data-row-id="${live.id}"]`)!;
    await act(async () => observers.get(node)?.([{ target: node }]));
  };
  const steps: { step: string; drops: string[] }[] = [];
  const step = async (name: string, height: number) => {
    const before = drawnTops();
    await redraw(height);
    steps.push({ step: name, drops: drops(before, drawnTops()) });
  };
  try {
    await draw();
    const node = dom.window.document.querySelector(`[data-row-id="${live.id}"]`)!;
    await act(async () => observers.get(node)?.([{ target: node }]));
    const seated = drawnTops().get(prompt.id)!;
    // The live row grows as the agent works (a Thinking block streaming): the view may follow it up.
    await step("grows", 168);
    // It draws shorter (the Thinking block folds to its line): nothing moves down.
    await step("folds", 40);
    // Growth fills the room it left first: the prompt stays where the fold left it.
    const held = drawnTops().get(prompt.id)!;
    await step("grows into the room", 120);
    const filled = drawnTops().get(prompt.id)!;
    await step("shrinks a little", 88);
    // The turn ends: its end adds no room, and nothing drops either.
    working = false;
    const before = drawnTops();
    await draw();
    steps.push({ step: "turn ends", drops: drops(before, drawnTops()) });
    return { steps, seated, held, filled };
  } finally {
    await act(async () => root.unmount());
  }
}

test("a short page still loading its history: rows that draw shorter while the turn runs move nothing down", async () => {
  const { steps, seated, held, filled } = await play("s-foot", [], true);
  // The page sits at the view's foot: the room above it holds the older history's spinner.
  expect(seated).toBeGreaterThan(VIEWPORT / 2);
  expect(steps.filter((one) => one.drops.length > 0)).toEqual([]);
  expect(filled).toBe(held);
});

test("a followed chat taller than the view: rows that draw shorter while the turn runs move nothing down", async () => {
  const history = Array.from({ length: 30 }, (_, index) =>
    row(`h${index}`, index % 2 ? "assistant" : "user", { text: `Row ${index}` }),
  );
  const { steps, held, filled } = await play("s-tall", history, false);
  expect(steps.filter((one) => one.drops.length > 0)).toEqual([]);
  expect(filled).toBe(held);
});
