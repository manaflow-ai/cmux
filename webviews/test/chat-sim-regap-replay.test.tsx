// cmux-web-test-timeout: 600
// The chat simulator's stale-gap lane: every scenario and every committed chat replay, drawn step by step by the
// real VirtualTranscript (TanStack list) in jsdom on virtual time, and at each step compared with a fresh mount of
// the same rows. A row's pitch (its top to the next row's top) in the live list must equal the fresh mount's: a
// difference is a size the list cached and never re-measured, so the rows under it stand off by that much until
// something else resizes it (cmux#82610: a row whose gap below changes while its own box keeps its height).
//
// Leo, 2026-12-12: "this thing sometimes has a gap for no reason and then it goes back down... this layout shift neesd
// to be fixed". Leo, 2026-12-13: "i've been telling [gemini] and chatgpt to start making more faster-than-real-time ci
// stuff e.g. for benches and simulations, so you guys ought to also pick up those ideas too".
//
// Like the browser: a ResizeObserver entry comes only for a row that is new or whose box changed. Every row draws
// 40 px whatever it holds, so only gaps can move a row; the rules about real heights are the Chrome lane's
// (chat-sim-browser.test.ts). `CHAT_SIM_REGAP=a,b` picks scenarios (`fixture/NAME` for a replay); `CHAT_SIM_REGAP_OUT`
// writes the per-scenario receipt (steps, virtual and wall ms, stale pitches) as JSON.
import { afterAll, expect, setDefaultTimeout, test } from "bun:test";
import { readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { createSimulation } from "../src/agent-session/acpmux/sim/run";
import { parseRecords } from "../src/agent-session/acpmux/sim/sanitize";
import { replayScenario, type SimScenario } from "../src/agent-session/acpmux/sim/script";
import { SCENARIOS } from "../src/agent-session/acpmux/sim/scenarios";
import { installJsdomScroller } from "./support/jsdomScroller";
import { teardownDom } from "./support/domTeardown";

setDefaultTimeout(600_000);

const dom = new JSDOM("<!doctype html><div id=a></div><div id=b></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;

type ObservedEntry = { target: Element; cb: ResizeObserverCallback };
const observedEntries = new Set<ObservedEntry>();
class MockResizeObserver {
  private cb: ResizeObserverCallback;
  private targets = new Map<Element, ObservedEntry>();
  constructor(cb: ResizeObserverCallback) {
    this.cb = cb;
  }
  observe(target: Element) {
    if (this.targets.has(target)) return;
    const entry = { target, cb: this.cb };
    this.targets.set(target, entry);
    observedEntries.add(entry);
  }
  unobserve(target: Element) {
    const entry = this.targets.get(target);
    if (!entry) return;
    observedEntries.delete(entry);
    this.targets.delete(target);
  }
  disconnect() {
    for (const entry of this.targets.values()) observedEntries.delete(entry);
    this.targets.clear();
  }
}
(dom.window as unknown as { ResizeObserver: typeof MockResizeObserver }).ResizeObserver = MockResizeObserver;

const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  WheelEvent: dom.window.WheelEvent,
  KeyboardEvent: dom.window.KeyboardEvent,
  PointerEvent: dom.window.MouseEvent,
  CustomEvent: dom.window.CustomEvent,
  matchMedia: (query: string) => ({ matches: query.includes("reduce"), media: query }),
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: MockResizeObserver,
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const VIEW_HEIGHT = 800;
const VIEW_WIDTH = 760;
const ROW_HEIGHT = 40;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => VIEW_WIDTH });
installJsdomScroller(dom.window as never, () => VIEW_HEIGHT);
const px = (value: string | undefined) => Number.parseFloat(value ?? "") || 0;
const rect = (top: number, height: number, width: number) =>
  ({ top, bottom: top + height, height, left: 0, right: width, width, x: 0, y: top, toJSON() {} }) as DOMRect;
dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
  // Find both nearest ancestors in one walk. Re-read the live tree on every
  // measurement: rows can move, change classes or leave the scroller.
  let view: Element | null = null;
  let row: HTMLElement | null = null;
  for (let node: Element | null = this; node; node = node.parentElement) {
    if (!view && node.classList.contains("acpmux-scroll")) {
      if (node === this) return rect(0, VIEW_HEIGHT, VIEW_WIDTH);
      view = node;
    }
    if (!row && node.classList.contains("acpmux-row")) row = node as HTMLElement;
    if (row && view) return rect(px(row.style.top) - view.scrollTop, ROW_HEIGHT, VIEW_WIDTH);
  }
  return rect(0, 0, 0);
};

// The browser's rule: an entry only for a target that is new to its observer or whose box changed.
const lastSize = new WeakMap<ResizeObserverCallback, WeakMap<Element, number>>();
function notifyResizes(all = false) {
  for (const entry of [...observedEntries]) {
    if (!entry.target.isConnected) continue;
    const box = entry.target.getBoundingClientRect();
    let seen = lastSize.get(entry.cb);
    if (!seen) lastSize.set(entry.cb, (seen = new WeakMap()));
    if (!all && seen.get(entry.target) === box.height) continue;
    seen.set(entry.target, box.height);
    entry.cb(
      [
        {
          target: entry.target,
          contentRect: box,
          borderBoxSize: [{ blockSize: box.height, inlineSize: box.width }],
          contentBoxSize: [{ blockSize: box.height, inlineSize: box.width }],
          devicePixelContentBoxSize: [],
        } as unknown as ResizeObserverEntry,
      ],
      {} as ResizeObserver,
    );
  }
}

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

type Draw = { rows: readonly AcpmuxRow[]; working: boolean; sends: number };

async function mount(id: string, session: string, first: Draw) {
  const host = dom.window.document.getElementById(id)!;
  const root = createRoot(host);
  const expanded = new Set<string>();
  const render = (next: Draw) =>
    root.render(
      <VirtualTranscript
        streams
        working={next.working}
        sends={next.sends}
        sessionId={session}
        rows={next.rows as AcpmuxRow[]}
        expanded={expanded}
        onToggleActivity={() => {}}
      />,
    );
  await act(async () => render(first));
  await act(async () => notifyResizes());
  return { host, root, render };
}

/** The live line holds a seat at the foot of the sent turn's room, fixed once per prompt and pane height
 *  (TanStackTranscript.tsx `data-pin-live`): its place depends on the send, by design, so no fresh mount has it. */
const seated = (id: string, rows: ReadonlyMap<string, AcpmuxRow>) => {
  const row = rows.get(id);
  return id.endsWith("-live") || row?.below === true || row?.kind === "typing";
};

/** Each drawn row's pitch to the drawn row after it, keyed `id>nextId`, read off the rows' virtual tops. */
function pitches(host: Element, rows: ReadonlyMap<string, AcpmuxRow>): Map<string, number> {
  const drawn = [...host.querySelectorAll<HTMLElement>(".acpmux-row[data-row-id]")]
    .map((node) => ({ id: node.dataset.rowId!, top: px(node.style.top) }))
    .sort((a, b) => a.top - b.top);
  const out = new Map<string, number>();
  for (let i = 0; i + 1 < drawn.length; i += 1) {
    const [a, b] = [drawn[i]!, drawn[i + 1]!];
    if (seated(b.id, rows)) continue;
    out.set(`${a.id}>${b.id}`, b.top - a.top);
  }
  return out;
}

type Stale = { step: number; pair: string; kinds: string; live: number; fresh: number };
type Receipt = { scenario: string; steps: number; drawn: number; virtualMs: number; wallMs: number; stale: Stale[] };

async function replay(scenario: SimScenario): Promise<Receipt> {
  const started = performance.now();
  const sim = createSimulation(scenario, { rowsInTraceUpTo: 0 });
  const session = `regap-${scenario.name}`;
  let sends = 0;
  let turn = 0;
  let live: Awaited<ReturnType<typeof mount>> | undefined;
  let drawn = 0;
  const stale: Stale[] = [];
  for (let index = 0; index < scenario.steps.length; index += 1) {
    const rows = sim.advance(index);
    if (!rows) continue;
    const state = sim.state();
    if (state.turn !== turn) {
      turn = state.turn;
      sends += 1;
    }
    const draw = { rows, working: state.working, sends };
    if (!live) live = await mount("a", session, draw);
    else {
      await act(async () => live!.render(draw));
      await act(async () => notifyResizes());
    }
    drawn += 1;
    const byId = new Map(rows.map((row) => [row.id, row]));
    const fresh = await mount("b", `${session}-fresh-${index}`, draw);
    const want = pitches(fresh.host, byId);
    await act(async () => fresh.root.unmount());
    for (const [pair, got] of pitches(live.host, byId)) {
      const expected = want.get(pair);
      if (expected === undefined || Math.abs(expected - got) <= 0.5) continue;
      const [a, b] = pair.split(">");
      const kinds = `${byId.get(a!)?.kind ?? "?"}>${byId.get(b!)?.kind ?? "?"}`;
      stale.push({ step: index, pair, kinds, live: got, fresh: expected });
    }
  }
  if (live) await act(async () => live!.root.unmount());
  const result = sim.result();
  return {
    scenario: scenario.name,
    steps: scenario.steps.length,
    drawn,
    virtualMs: result.virtualMs,
    wallMs: Math.round(performance.now() - started),
    stale,
  };
}

const FIXTURES = join(import.meta.dir, "fixtures", "chat-sim");
const fixtureNames = readdirSync(FIXTURES)
  .filter((name) => name.endsWith(".ndjson"))
  .map((name) => `fixture/${name.replace(/\.ndjson$/, "")}`)
  .sort();
const picked = process.env.CHAT_SIM_REGAP?.split(",").filter(Boolean);
const names = picked ?? [...Object.keys(SCENARIOS).sort(), ...fixtureNames];

function scenarioNamed(name: string): SimScenario {
  const fixture = /^fixture\/([\w.-]+)$/.exec(name);
  if (fixture) {
    const records = parseRecords(readFileSync(join(FIXTURES, `${fixture[1]}.ndjson`), "utf8"));
    return replayScenario(fixture[1]!, records);
  }
  const make = SCENARIOS[name];
  if (!make) throw new Error(`no scenario ${name}`);
  return make();
}

const receipts: Receipt[] = [];
afterAll(() => {
  const virtualMs = receipts.reduce((sum, r) => sum + r.virtualMs, 0);
  const wallMs = receipts.reduce((sum, r) => sum + r.wallMs, 0);
  const steps = receipts.reduce((sum, r) => sum + r.drawn, 0);
  const staleCount = receipts.reduce((sum, r) => sum + r.stale.length, 0);
  console.log(
    `chat-sim regap: ${receipts.length} chats, ${steps} drawn steps, ${(virtualMs / 60_000).toFixed(1)} min of chat in ` +
      `${(wallMs / 1000).toFixed(1)} s (${(virtualMs / Math.max(1, wallMs)).toFixed(1)}x real time), ${staleCount} stale pitches`,
  );
  const byKinds = new Map<string, number>();
  for (const r of receipts) for (const s of r.stale) byKinds.set(s.kinds, (byKinds.get(s.kinds) ?? 0) + 1);
  for (const [kinds, n] of [...byKinds].sort((a, b) => b[1] - a[1]).slice(0, 20))
    console.log(`chat-sim regap: stale ${kinds} x${n}`);
  if (process.env.CHAT_SIM_REGAP_OUT)
    writeFileSync(process.env.CHAT_SIM_REGAP_OUT, JSON.stringify({ virtualMs, wallMs, steps, receipts }, null, 1));
});

for (const name of names)
  test(`chat replay ${name}: every row stands where a fresh mount of the same rows puts it`, async () => {
    const receipt = await replay(scenarioNamed(name));
    receipts.push(receipt);
    const first = receipt.stale
      .slice(0, 5)
      .map((s) => `step ${s.step} ${s.kinds} ${s.pair}: ${s.live}px, fresh ${s.fresh}px`);
    expect(first, `${receipt.stale.length} stale pitches in ${name}`).toEqual([]);
    expect(receipt.drawn).toBeGreaterThan(0);
  });
