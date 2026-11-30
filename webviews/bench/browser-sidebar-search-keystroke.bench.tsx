// l10n-allow-file: benchmark fixture titles and output labels, not shipped UI.
// What one keystroke in the browser sidebar's search costs the main thread before the field can take the next
// key (BrowserSidebar.tsx). The real sidebar renders in JSDOM over SESSIONS sessions and WORKSPACES workspaces of
// CHATS chats each. A query is typed a key at a time; per key it records
//   urgent  ms from the input event until React's synchronous work is done (the event plus its microtasks):
//           what blocks the next key;
//   settle  ms until the list shows the new matches (React's queue drained).
// React's development build and JSDOM make every number larger than in the app; the bench compares the urgent
// number before and after on the same harness. Not run under `act` (act would flush transitions synchronously).
//   bun bench/browser-sidebar-search-keystroke.bench.tsx [--rounds 5] [--sessions 2000] [--workspaces 40] [--chats 25] [--json FILE]
/// <reference types="bun" />
import fs from "node:fs";
import { trackReactScheduler, reactHasPendingWork } from "../test/support/domTeardown";

trackReactScheduler();
const argv = process.argv.slice(2);
const flag = (name: string) => {
  const at = argv.indexOf(name);
  return at >= 0 ? argv[at + 1] : undefined;
};
const ROUNDS = Number(flag("--rounds") ?? 5);
const SESSIONS = Number(flag("--sessions") ?? 2000);
const WORKSPACES = Number(flag("--workspaces") ?? 40);
const CHATS = Number(flag("--chats") ?? 25);
const JSON_OUT = flag("--json");
const TYPED = "payments retry";

const { JSDOM } = await import("jsdom");
const dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { pretendToBeVisual: true });
const scope = globalThis as Record<string, unknown>;
Object.assign(scope, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  HTMLElement: dom.window.HTMLElement,
  HTMLInputElement: dom.window.HTMLInputElement,
  Element: dom.window.Element,
  FocusEvent: dom.window.FocusEvent,
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  IS_REACT_ACT_ENVIRONMENT: false,
});
const { createRoot } = await import("react-dom/client");
const { BrowserSidebar } = await import("../src/agent-session/acpmux/browser/BrowserSidebar");
type Sessions = Parameters<typeof BrowserSidebar>[0]["sessions"];
type Workspaces = NonNullable<Parameters<typeof BrowserSidebar>[0]["workspaces"]>;

const words = ["payments", "retry", "sidebar", "release", "fix", "perf", "terminal", "browser", "notes", "checkout"];
const pick = (i: number) => words[i % words.length]!;
const sessions: Sessions = Array.from({ length: SESSIONS }, (_, i) => ({
  sessionId: `s-${i}`,
  title: `${pick(i)} ${pick(i * 7 + 3)} task ${i}`,
  harness: i % 2 ? "claude" : "codex",
  peer: `host-${i % 9}`,
  cwd: `/Users/you/fun/${pick(i * 3)}/${i}`,
  activityAt: 1_700_000_000_000 + i * 1000,
})) as Sessions;
const workspaces: Workspaces = {
  available: true,
  registryId: "r-1",
  workspaces: Array.from({ length: WORKSPACES }, (_, w) => ({
    id: `w-${w}`,
    name: `${pick(w)}-${w}`,
    title: `${pick(w + 1)} ${pick(w + 4)} workspace`,
    chats: Array.from({ length: CHATS }, (_, c) => ({
      tabId: `t-${w}-${c}`,
      local: c % 3 !== 0,
      title: `${pick(w + c)} ${pick(c * 5)} chat ${c}`,
      host: `host-${c % 4}`,
      harness: "claude",
    })),
  })),
};

const container = dom.window.document.getElementById("root")!;
const root = createRoot(container);
const macrotask = () => new Promise<void>((resolve) => setTimeout(resolve, 0));
const settle = async () => {
  for (let i = 0; i < 2000 && (reactHasPendingWork() || i < 2); i++) await macrotask();
};
root.render(<BrowserSidebar sessions={sessions} workspaces={workspaces} onSelect={() => {}} />);
await settle();
const input = container.querySelector<HTMLInputElement>('input[type="search"]')!;
const setValue = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;

const urgent: number[] = [];
const settleMs: number[] = [];
const quantile = (values: readonly number[], q: number) => {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))]!;
};
for (let round = 0; round < ROUNDS + 1; round++) {
  for (let i = 0; i <= TYPED.length; i++) {
    // The last step clears the field, so each round starts from the whole list.
    const value = i === TYPED.length ? "" : TYPED.slice(0, i + 1);
    const start = performance.now();
    setValue.call(input, value);
    input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
    for (let m = 0; m < 4; m++) await Promise.resolve();
    const afterUrgent = performance.now();
    await settle();
    const done = performance.now();
    if (round === 0) continue; // warm-up
    urgent.push(afterUrgent - start);
    settleMs.push(done - start);
  }
}
const round2 = (v: number) => Math.round(v * 100) / 100;
const row = {
  bench: "browser-sidebar-search-keystroke",
  sessions: SESSIONS,
  workspaces: WORKSPACES,
  chats: CHATS,
  keys: urgent.length,
  urgent_p50_ms: round2(quantile(urgent, 0.5)),
  urgent_p95_ms: round2(quantile(urgent, 0.95)),
  settle_p50_ms: round2(quantile(settleMs, 0.5)),
  settle_p95_ms: round2(quantile(settleMs, 0.95)),
  field: input.value,
};
console.log(JSON.stringify(row));
if (JSON_OUT) fs.writeFileSync(JSON_OUT, JSON.stringify(row) + "\n");
root.unmount();
await settle();
dom.window.close();
process.exit(0);
