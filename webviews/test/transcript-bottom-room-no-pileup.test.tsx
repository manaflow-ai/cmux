// l10n-allow-file: test fixture messages, not shipped UI.
// The room under a followed chat's last row never grows while no row came, and never piles up (Leo,
// 2026-11-30, on a long turn "Waiting on the model after acpmux's message" with a band of blank room
// over the composer: "there's a super awkward jumpy increase in bottom space in these situtaions it
// just keeps making extraneous space"). While the turn waits, other sessions' messages come and are
// taken (the waiting group leaves the tail), and rows measure shorter than estimated: each shrink was kept
// as room under the last row for the rest of the turn (roomUnder.ts `tailHoldFor`, issue 66758), and with
// nothing growing to fill it the blank grew in steps. A shrink still moves nothing at once (66758), and the
// room it left goes once the view is still for HELD_ROOM_QUIET_MS (VirtualTranscript `giveHeldRoomBack`).
// Before the release, the first test read 84 px of room over a 24 px rest gap after each message taken.
import { afterAll, expect, setDefaultTimeout, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";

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
// Loaded after the DOM install, so a module that checks for a document when it loads sees one (import-order-lint).
const { TRANSCRIPT_ROW } = await import("../src/agent-session/acpmux/transcriptSelectors");
const { installTranscriptScrollHeight } = await import("./support/transcriptScrollHeight");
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
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { HELD_ROOM_QUIET_MS } = await import("../src/agent-session/acpmux/conversation/roomUnder");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

let at = Date.now() - 600_000;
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

/// The blank between the last row's foot and the content's end: the room under the last row.
function roomUnderLast(): number {
  const spacer = dom.window.document.querySelector<HTMLElement>(".acpmux-spacer")!;
  const thread = dom.window.document.querySelector<HTMLElement>(".acpmux-thread")!;
  let end = 0;
  for (const node of dom.window.document.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW))
    end = Math.max(end, placedTop(node) + drawnHeight(node.dataset.rowId!));
  return Math.round(Number.parseFloat(spacer.style.height) - (Number.parseFloat(thread.style.top) || 0) - end);
}

/// Where each mounted row is drawn in the view.
function drawnTops(): Map<string, number> {
  const scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  const thread = dom.window.document.querySelector<HTMLElement>(".acpmux-thread")!;
  const threadTop = Number.parseFloat(thread.style.top) || 0;
  const tops = new Map<string, number>();
  for (const node of dom.window.document.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW))
    tops.set(node.dataset.rowId!, threadTop + placedTop(node) - scroller.scrollTop);
  return tops;
}

/// Rows in view at both reads that moved down between them.
function drops(before: Map<string, number>, after: Map<string, number>): string[] {
  const out: string[] = [];
  for (const [id, top] of after) {
    const was = before.get(id);
    if (was !== undefined && top - was > 0.5) out.push(`${id} +${Math.round((top - was) * 10) / 10}px`);
  }
  return out;
}

/// A followed chat taller than the view, its turn running: "Working for" over the work and the live
/// "Waiting on the model" line at the end.
async function waitingTurn(session: string, play: (set: (rows: AcpmuxRow[]) => Promise<void>) => Promise<void>) {
  const root = createRoot(dom.window.document.getElementById("root")!);
  const set = async (rows: AcpmuxRow[]) => {
    await act(async () =>
      root.render(
        <VirtualTranscript rows={rows} working onToggleActivity={() => {}} expanded={new Set()} sessionId={session} />,
      ),
    );
    for (const node of dom.window.document.querySelectorAll(TRANSCRIPT_ROW))
      await act(async () => observers.get(node)?.([{ target: node }]));
  };
  try {
    await play(set);
  } finally {
    await act(async () => root.unmount());
  }
}

const history = Array.from({ length: 30 }, (_, index) =>
  row(`h${index}`, index % 2 ? "assistant" : "user", { text: `Row ${index}` }),
);
/// The view is still past the quiet window.
// fixed-wait: the quiet window itself (HELD_ROOM_QUIET_MS) is the input under test.
const quiet = () => act(async () => new Promise((resolve) => setTimeout(resolve, HELD_ROOM_QUIET_MS + 150)));
// Each test waits the quiet window once for the open and once for each message: more than a test's default limit.
setDefaultTimeout(20_000);

test("messages that come and are taken while the turn waits leave no room under the last row", async () => {
  await waitingTurn("waits-for-model", async (set) => {
    const prompt = row("p", "user", { text: "Coordinate the lanes." });
    const head = row("head", "assistant", { text: "Working for 9m 42s" });
    const live = row("live", "assistant", { text: "Waiting on the model after acpmux's message", streaming: true });
    drawnHeights.set(prompt.id, 60);
    drawnHeights.set(head.id, 32);
    drawnHeights.set(live.id, 32);
    await set([...history, prompt, head, live]);
    // fixed-wait: the open is over (the history over the view is measured after the first frames, and a
    // pass that places rows starts the quiet window anew): the waits below time a view that is still.
    await quiet();
    const rest = roomUnderLast();
    const rooms: number[] = [];
    for (let n = 0; n < 6; n += 1) {
      // "N messages from M sessions" comes at the tail, then the agent takes them and it leaves.
      const waiting = row(`waiting-${n}`, "assistant", { text: `${n + 1} messages from ${n + 1} sessions` });
      drawnHeights.set(waiting.id, 36 + 12 * n);
      await set([...history, prompt, head, waiting, live]);
      const before = drawnTops();
      await set([...history, prompt, head, live]);
      // At once nothing in view drops (issue 66758): the room it left is held.
      expect(drops(before, drawnTops())).toEqual([]);
      // fixed-wait: the view stays still past HELD_ROOM_QUIET_MS, the case under test.
      await quiet();
      rooms.push(roomUnderLast());
    }
    // Once still, the room is the rest gap again, every time: never more than when the turn began
    // (a pixel of rounding aside). Before the release it read 84 px over a 24 px rest gap each time.
    expect(rooms.filter((room) => room > rest + 1)).toEqual([]);
  });
});

test("rows measured shorter than estimated leave no room under the last row once still", async () => {
  await waitingTurn("measured-short", async (set) => {
    const prompt = row("p", "user", { text: "go" });
    const live = row("live", "assistant", { text: "Waiting on the model", streaming: true });
    drawnHeights.set(prompt.id, 60);
    drawnHeights.set(live.id, 32);
    await set([...history, prompt, live]);
    // fixed-wait: the open is over, as in the test above.
    await quiet();
    const rest = roomUnderLast();
    const tail: AcpmuxRow[] = [];
    const rooms: number[] = [];
    for (let n = 0; n < 4; n += 1) {
      // A long message the estimator takes for several lines, drawn as one.
      const message = row(`m-${n}`, "assistant", { text: "a long relayed message ".repeat(40) });
      drawnHeights.set(message.id, 24);
      tail.push(message);
      await set([...history, prompt, ...tail, live]);
      // fixed-wait: the view stays still past HELD_ROOM_QUIET_MS, the case under test.
      await quiet();
      rooms.push(roomUnderLast());
    }
    expect(rooms.filter((room) => room > rest + 1)).toEqual([]);
  });
});
