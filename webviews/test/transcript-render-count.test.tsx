// c-1105ee4cc6 (Leo: "especially all the speed-related ones", "especially the f***ing typing-related speed
// ones"). The transcript's render count (acpmuxPerf `transcript`) is what the streaming benches and the
// stream-render tests bound per streamed event. It counted each commit twice (a layout effect and the
// render body under one name), so `transcript_per_stream_event` read 2.6 while the transcript committed
// about 1.25 times an event, and lanes chased a second pass that was the counter. One commit, one count.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { installJsdomScroller } from "./support/jsdomScroller";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";
import { mountedSettled } from "./support/mountedSettled";

const { turnView } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/turns"));

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
dom.window.document.documentElement.dataset.agentMotion = "off";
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

const VIEWPORT = 600;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
installJsdomScroller(dom.window as never, () => VIEWPORT);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { acpmuxPerf } = await import("../src/agent-session/acpmux/perf");

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const turns = Array.from({ length: 60 }, (_, index) => [
  row(`t${index}-user`, "user", `Question ${index}`),
  row(`t${index}-answer`, "assistant", `Answer ${index}.\n\nWith a second paragraph so the turn has height.`),
  { ...row(`t${index}-end`, "turnSummary"), status: "completed", durationMs: 1_000 },
]).flat();

/// Row updates, each its own commit (a streamed reply's text growing).
const UPDATES = 10;

test("the transcript's render count counts each commit once", async () => {
  acpmuxPerf.enable(dom.window.document);
  const root = createRoot(dom.window.document.getElementById("root")!);
  const base = turnView(turns, new Set());
  const draw = (rows: readonly AcpmuxRow[]) =>
    act(async () => root.render(<VirtualTranscript rows={rows} onToggleActivity={() => {}} expanded={new Set()} />));
  try {
    await draw(base);
    await settleReact();
    // The count starts with the transcript at rest: the rows around the view mount over the frames
    // after the open, each step a commit of its own and none an update's (mountedSettled.ts).
    await mountedSettled(dom.window);
    acpmuxPerf.resetRenders();
    const last = base.length - 1;
    for (let update = 1; update <= UPDATES; update += 1) {
      const rows = base.slice();
      const row = rows[last]!;
      rows[last] = { ...row, text: `${row.text ?? ""} more`, version: row.version + update };
      await draw(rows);
    }
    const commits = acpmuxPerf.renders.get("transcript") ?? 0;
    const bodies = acpmuxPerf.renders.get("transcript:body") ?? 0;
    console.log(`TRANSCRIPT-COMMIT-COUNT updates=${UPDATES} transcript=${commits} body=${bodies}`);
    // Every update commits the transcript once: counted twice, the base read 2 an update.
    expect(commits).toBeGreaterThanOrEqual(UPDATES);
    expect(commits).toBeLessThanOrEqual(UPDATES + 2);
    // The render passes are counted on their own, for a pass React throws away.
    expect(bodies).toBeGreaterThanOrEqual(commits);
  } finally {
    acpmuxPerf.enabled = false;
    await act(async () => root.unmount());
  }
});
