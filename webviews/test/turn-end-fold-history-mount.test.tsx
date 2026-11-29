// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// A turn that ends folds its steps into one row, and the commit that folds builds no row above the
// view that the last commit did not have (Leo, 2026-11-29: "especially the fucking typing-related
// speed ones"). The stack under a followed view shrinks by the folded steps, so the history kept
// above it (VirtualTranscript HISTORY_VIEWPORTS) reached that much further up: at 6,000 rows the
// turn-end commit mounted 69 rows above the view (1,766 elements), none of them in sight, and it was
// the stream's longest task (bench/composer-typing.bench.ts --modes stream --frames --tail-ms).
// Those rows now mount a frame later (conversation/enteringAbove.ts); they are there to scroll up into.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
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
  Range: dom.window.Range,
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
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|CustomEvent)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
// A view 800 px tall: the transcript mounts the rows about it, not every row.
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 800 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { defaultRegistry } = await import("../src/agent-session/acpmux/rows/registry");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

let n = 0;
const row = (kind: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id: fields.id ?? `${kind}-${(n += 1)}`,
  version: 1,
  at: (n += 1) * 1000,
  kind,
  ...fields,
});
const finished = (turn: number): AcpmuxRow[] => [
  row("user", { id: `prompt-${turn}`, text: `Question ${turn}` }),
  row("assistant", { id: `reply-${turn}`, text: `Answer ${turn}, with some words in it.` }),
  row("turnSummary", { id: `summary-${turn}`, status: "completed", durationMs: 5_000 }),
];

test("a turn's fold builds no row above the view that the commit before it had not", async () => {
  const history = Array.from({ length: 300 }, (_, turn) => finished(turn)).flat();
  const prompt = row("user", { id: "prompt-live", text: "Find every retry loop" });
  // The running turn's notes, taller together than two views.
  const steps = Array.from({ length: 40 }, (_, step) =>
    row("assistant", { id: `note-${step}`, text: `Checking call site ${step}: it retries on every error.` }),
  );
  const ended = row("turnSummary", { id: "summary-live", status: "completed", durationMs: 9_000 });
  const host = dom.window.document.createElement("div");
  dom.window.document.body.append(host);
  const root = createRoot(host);
  const render = (rows: AcpmuxRow[], working: boolean) =>
    act(async () => {
      root.render(
        <VirtualTranscript
          rows={rows}
          streams={working}
          registry={defaultRegistry}
          sessionId="turn-end-fold-history"
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  const mounted = () =>
    new Set([...host.querySelectorAll<HTMLElement>(".acpmux-row[data-row-id]")].map((node) => node.dataset.rowId!));
  // Settled is a condition, not a fixed time: jsdom (pretendToBeVisual) runs requestAnimationFrame on its
  // frame clock, so frames pass until the mounted rows stop changing (two alike in a row; 120 frames at most).
  const frame = () => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));
  const settle = () =>
    act(async () => {
      let last = "";
      for (let alike = 0, at = 0; alike < 2 && at < 120; at++) {
        await frame();
        const now = [...mounted()].sort().join(",");
        alike = now === last ? alike + 1 : 0;
        last = now;
      }
    });
  try {
    await render([...history, prompt, ...steps], true);
    await settle();
    const before = mounted();
    expect(before.has("note-39")).toBe(true);
    // The fold: the turn's notes go, its summary comes.
    await render([...history, prompt, ended], false);
    const after = mounted();
    // The rows above the view: their placed tops (no layout here; the transcript places each row) end
    // above the view's top, a view's height over the turn's summary, the newest row.
    const top = (id: string) => parseFloat(host.querySelector<HTMLElement>(`[data-row-id="${id}"]`)!.style.top);
    const viewTop = top("summary-live") - 800;
    const entered = [...after].filter((id) => !before.has(id) && top(id) < viewTop);
    // The history rows the stack's shrink brought into reach above the view: at most a frame's few in
    // the fold's commit, give or take the row at the view's edge (48 before).
    expect(entered.length).toBeLessThanOrEqual(10);
    // They are a frame later, there to scroll up into. The history the first followed frame let in
    // mounted in full, so what the fold reaches past it is the few replies the shrink uncovers.
    await settle();
    const later = [...mounted()].filter((id) => !before.has(id) && id.startsWith("reply-"));
    expect(later.length).toBeGreaterThan(2);
  } finally {
    await act(async () => root.unmount());
    host.remove();
  }
});
