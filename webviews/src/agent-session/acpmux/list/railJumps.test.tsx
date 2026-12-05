// l10n-allow-file: test fixtures.
// The prompt rail's jumps on the anchored list (list/AnchoredList.tsx, behind its flag): the rail asks
// the list's own mover (threadMinimap/transcriptMover.ts), and the engine makes every move. Each test
// mounts a live chat's transcript with its rail, as the pane does, and reads where the prompt's row is
// drawn and who wrote the scroller's offset (conversation/scrollController.ts names each write).
import { afterAll, afterEach, beforeEach, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../model";
import type { VirtualTranscriptProps } from "../VirtualTranscript";
import { settleReact } from "../../../../test/support/domTeardown";
import { installJsdomScroller } from "../../../../test/support/jsdomScroller";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
/// Whether the system asks for reduced motion (a test sets it).
let reduceMotion = false;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  localStorage: dom.window.localStorage,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  WheelEvent: dom.window.WheelEvent,
  KeyboardEvent: dom.window.KeyboardEvent,
  matchMedia: (query: string) => ({ matches: reduceMotion && query.includes("reduce"), media: query }),
  // The page's styles are not loaded: the landing highlight's colour is given here, the rest is jsdom's.
  getComputedStyle: (node: Element) => {
    const style = dom.window.getComputedStyle(node);
    return new Proxy(style, {
      get(target, key) {
        if (key === "getPropertyValue")
          return (name: string) =>
            name === "--acpmux-landing-highlight" ? "rgb(1, 2, 3)" : target.getPropertyValue(name);
        const value = Reflect.get(target, key);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
  },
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
  // A frame's time on the clock the code reads (`performance.now()`, Bun's), as in a browser.
  requestAnimationFrame: (callback: FrameRequestCallback) =>
    dom.window.requestAnimationFrame(() => callback(performance.now())),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

// jsdom has no layout: a 600 px view in a 1040 px pane, rows at their estimated heights, and a scroll
// offset that moves only when written, with no scroll event.
const VIEWPORT = 600;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 1040 });
installJsdomScroller(dom.window as never, () => VIEWPORT);
/// The bubbles the landing highlight played on (scrollMotion.ts `highlightBubble`), in order.
const highlighted: string[] = [];
dom.window.HTMLElement.prototype.animate = function (this: HTMLElement) {
  if (this.classList.contains("cv-user__bubble"))
    highlighted.push(this.closest<HTMLElement>(".acpmux-row")?.dataset.rowId ?? "?");
  return { id: "", cancel() {} } as unknown as Animation;
};

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../VirtualTranscript");
const { turnView } = await import("../conversation/turns");
const { bookmarksHeard, setBookmarkTransport } = await import("../threadMinimap/bookmarks");
const { scrollRunning } = await import("../threadMinimap/scrollMotion");
const { LANDING_OFFSET, STEP_MS } = await import("../threadMinimap/model");
const { TRANSCRIPT_ROW } = await import("../transcriptSelectors");
const { promptIndexOf } = await import("../../../../test/support/promptIndex");
const { railFrame } = await import("../../../../test/support/railFrame");

// acpmux's bookmarks for the chat, answering at once.
const acpmuxMarks = new Set<number>();
setBookmarkTransport({
  get: async (sessionId) => ({ sessionId, bookmarks: [...acpmuxMarks] }),
  set: async (sessionId, seq, bookmarked) => {
    if (bookmarked) acpmuxMarks.add(seq);
    else acpmuxMarks.delete(seq);
    return { sessionId, bookmarks: [...acpmuxMarks] };
  },
});

afterAll(async () => {
  setBookmarkTransport(undefined);
  await settleReact();
  dom.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

const FLAG = "cmux.acpmux.anchoredList";
const SESSION = "chat-rail";
const doc = dom.window.document;
const noop = () => {};
const nextFrame = () => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));
const settle = async (count = 4) => {
  for (let frame = 0; frame < count; frame += 1) await act(async () => nextFrame());
};
/// Frames for `ms` of the page's clock: a ride is over after its duration.
const play = async (ms: number) => {
  const until = performance.now() + ms;
  while (performance.now() < until) await act(async () => nextFrame());
};

const row = (id: string, kind: string, text: string | undefined, at: number): AcpmuxRow => ({
  id,
  kind,
  text,
  version: 1,
  at,
});
/// Turns `from` to `from + count - 1`. Prompt rows are `user-<seq>`, as acpmux logs them. `at`: when
/// they were sent. The default is long ago, so the first held turn draws its date line over its prompt.
const chat = (count: number, from = 0, at = 1) =>
  Array.from({ length: count }, (_, step) => from + step).flatMap((index) => [
    row(`user-${index + 1}`, "user", `Question ${index}`, at),
    row(`t${index}-answer`, "assistant", `Answer ${index}.\n\nWith a second paragraph so the turn has height.`, at),
    { ...row(`t${index}-end`, "turnSummary", undefined, at), status: "completed", durationMs: 1_000 },
  ]);
const rowsOf = (count: number, from = 0, at = 1) => turnView(chat(count, from, at), new Set());

/// The writers of the scroller's offset since `traceWrites` (scrollController.ts), each name once.
type Write = { writer: string };
const traceWrites = () => {
  const log: Write[] = [];
  (globalThis as { __cmuxScrollTrace?: Write[] }).__cmuxScrollTrace = log;
  return () => [...new Set(log.map((write) => write.writer))];
};

type Mounted = Awaited<ReturnType<typeof mount>>;
let open: Mounted | undefined;

/// A live chat's transcript with its rail, on the anchored list or the shipped one.
async function mount(
  props: Partial<VirtualTranscriptProps> & { rows: readonly AcpmuxRow[] },
  list: "anchored" | "shipped" = "anchored",
) {
  dom.window.localStorage.setItem(FLAG, list === "anchored" ? "1" : "0");
  const root = createRoot(doc.getElementById("root")!);
  let now: Partial<VirtualTranscriptProps> & { rows: readonly AcpmuxRow[] } = props;
  const expanded = new Set<string>();
  const follows: boolean[] = [];
  const render = (change: Partial<VirtualTranscriptProps> = {}) => {
    now = { ...now, ...change };
    return act(async () =>
      root.render(
        <VirtualTranscript
          streams
          sessionId={SESSION}
          onToggleActivity={noop}
          expanded={expanded}
          onFollowingChange={(following) => follows.push(following)}
          {...now}
        />,
      ),
    );
  };
  await render();
  await railFrame();
  await settle();
  const scroller = doc.querySelector<HTMLElement>(".acpmux-scroll")!;
  const mounted = {
    root,
    render,
    scroller,
    /// Whether the view follows the latest row, as the pane last heard.
    get following() {
      return follows.at(-1);
    },
    rowNode: (id: string) =>
      [...scroller.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW)].find((node) => node.dataset.rowId === id),
    /// Whether row `id` is mounted. A check on the node itself would print the whole page when it fails.
    drawn(id: string) {
      return this.rowNode(id) !== undefined;
    },
    /// Where a mounted row is drawn, in px under the scroller's top edge.
    screenY(id: string) {
      const node = this.rowNode(id);
      if (!node) return undefined;
      const thread = scroller.querySelector<HTMLElement>(".acpmux-thread")!;
      return (
        (parseFloat(thread.style.top) || 0) +
        (parseFloat(node.style.top) || 0) +
        (parseFloat(node.style.marginTop) || 0) -
        scroller.scrollTop
      );
    },
  };
  open = mounted;
  return mounted;
}

const ticks = () => [...doc.querySelectorAll<HTMLElement>(".acpmux-minimap__tick")];
/// Prompt `index`'s tick: a long rail draws only the ticks near its view (threadMinimap/tickWindow.ts).
const tick = (index: number) => doc.querySelector<HTMLElement>(`.acpmux-minimap__tick[data-tick="${index}"]`)!;
const pointer = (type: string, target: Element, init: Record<string, unknown> = {}) =>
  act(async () => {
    const Event = (dom.window as unknown as { PointerEvent?: typeof MouseEvent }).PointerEvent ?? dom.window.MouseEvent;
    target.dispatchEvent(new Event(type, { bubbles: true, cancelable: true, button: 0, ...init }));
  });
/// The reader wheels the rail's own list to prompt `index`, so its tick is drawn.
const browseRailTo = async (index: number) => {
  const list = doc.querySelector<HTMLElement>(".acpmux-minimap__list")!;
  await act(async () => {
    list.dispatchEvent(new dom.window.WheelEvent("wheel", { bubbles: true, deltaY: -10 }));
    // scroll-writer-ok: the prompt rail's own list, not the transcript.
    list.scrollTop = index * 10;
    list.dispatchEvent(new dom.window.Event("scroll", { bubbles: true }));
  });
  await settle(2);
};
/// A bridge command of the rail (Next Turn, Next Bookmarked Prompt), as the app raises it.
const command = (name: string) =>
  act(async () => void dom.window.dispatchEvent(new dom.window.CustomEvent(`cmux-acpmux-${name}`)));

/// Holds every animation frame asked for from now, so a check reads the page as a commit left it,
/// before any frame ran. Returns the release: the held frames run as the next ones.
let releaseFrames: (() => void) | undefined;
function holdFrames() {
  const ask = scope.requestAnimationFrame;
  const cancel = scope.cancelAnimationFrame;
  const held = new Map<number, FrameRequestCallback>();
  let ids = 1e9;
  scope.requestAnimationFrame = (callback: FrameRequestCallback) => {
    ids += 1;
    held.set(ids, callback);
    return ids;
  };
  scope.cancelAnimationFrame = (id: number) => {
    if (!held.delete(id)) (cancel as (id: number) => void)(id);
  };
  const release = () => {
    if (releaseFrames !== release) return;
    releaseFrames = undefined;
    scope.requestAnimationFrame = ask;
    scope.cancelAnimationFrame = cancel;
    for (const callback of held.values()) (ask as (callback: FrameRequestCallback) => number)(callback);
    held.clear();
  };
  releaseFrames = release;
  return release;
}

beforeEach(() => {
  dom.window.localStorage.clear();
  // The compact rail: the default arm draws no rail (threadMinimap/layout.experiment.ts).
  (globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments = { "thread-minimap-layout": "compact" };
  highlighted.length = 0;
  bookmarksHeard(SESSION, []);
  reduceMotion = false;
});
afterEach(async () => {
  // A check that failed with frames held leaves none held for the next test.
  releaseFrames?.();
  if (open) await act(async () => open!.root.unmount());
  open = undefined;
  delete (globalThis as { cmuxExperiments?: unknown }).cmuxExperiments;
  delete (globalThis as { __cmuxScrollTrace?: unknown }).__cmuxScrollTrace;
});

test("a click on a tick puts its prompt at the landing, exact, and only the engine writes the offset", async () => {
  const view = await mount({ rows: rowsOf(22) });
  expect(ticks()).toHaveLength(22);
  expect(view.following).toBe(true);
  expect(view.drawn("user-6")).toBe(false);
  const writers = traceWrites();
  await act(async () => tick(5).click());
  // The offset is written in the click: no scroll event and no frame comes first.
  const landed = view.scroller.scrollTop;
  expect(writers()).toEqual(["anchor"]);
  await settle();
  expect(view.screenY("user-6")).toBe(LANDING_OFFSET);
  expect(view.scroller.scrollTop).toBe(landed);
  expect(view.following).toBe(false);
  // No ride and no correction loop of the rail's ran on the scroller, and no write but the engine's.
  expect(scrollRunning(view.scroller)).toBe(false);
  expect(writers()).toEqual(["anchor"]);
  // The row was not drawn at the click: its bubble's highlight played once it was.
  expect(highlighted).toEqual(["user-6"]);
});

test("a press on a tick lands its prompt before the release, and the release's click does not jump again", async () => {
  const view = await mount({ rows: rowsOf(22) });
  expect(view.drawn("user-6")).toBe(false);
  const writers = traceWrites();
  // jsdom lays nothing out: the list's top is 0, so row n spans n*10 to n*10+10.
  await pointer("pointerdown", tick(5), { clientY: 55, pointerId: 1 });
  // The offset is written in the press: the button is still down.
  expect(writers()).toEqual(["anchor"]);
  await settle();
  expect(view.screenY("user-6")).toBe(LANDING_OFFSET);
  expect(highlighted).toEqual(["user-6"]);
  const again = traceWrites();
  await pointer("pointerup", tick(5), { clientY: 55, pointerId: 1 });
  await pointer("click", tick(5), { clientY: 55, detail: 1 });
  await settle();
  expect(again()).toEqual([]);
  expect(highlighted).toEqual(["user-6"]);
  expect(view.screenY("user-6")).toBe(LANDING_OFFSET);
});

test("a press released off the rail leaves the next click on that tick its jump", async () => {
  const view = await mount({ rows: rowsOf(22) });
  await pointer("pointerdown", tick(5), { clientY: 55, pointerId: 1 });
  await pointer("pointerup", doc.body, { clientY: 400, pointerId: 1 });
  await settle();
  expect(highlighted).toEqual(["user-6"]);
  // Return on the focused tick: a click with no pointer.
  await act(async () => tick(5).click());
  await settle();
  expect(highlighted).toEqual(["user-6", "user-6"]);
  // A tap: its press does not jump (the rail leaves a touch its tap), its click does.
  await pointer("pointerdown", tick(5), { clientY: 55, pointerId: 2, pointerType: "touch" });
  await settle();
  expect(highlighted).toEqual(["user-6", "user-6"]);
  await pointer("click", tick(5), { clientY: 55, detail: 1 });
  await settle();
  expect(highlighted).toEqual(["user-6", "user-6", "user-6"]);
  expect(view.screenY("user-6")).toBe(LANDING_OFFSET);
});

test("the rail's own list keeps its place under a press, and takes its place round the band at the release", async () => {
  // 122 prompts: the rail's list is higher than the rail and scrolls.
  await mount({ rows: rowsOf(122) });
  const list = doc.querySelector<HTMLElement>(".acpmux-minimap__list")!;
  await browseRailTo(60);
  const browsed = list.scrollTop;
  await pointer("pointerdown", tick(60), { clientY: 5, pointerId: 1 });
  await settle(8);
  expect(highlighted).toEqual(["user-61"]);
  // The button is down: the pressed tick is still under the pointer.
  expect(list.scrollTop).toBe(browsed);
  await pointer("pointerup", tick(60), { clientY: 5, pointerId: 1 });
  await settle(8);
  expect(list.scrollTop).not.toBe(browsed);
});

test("a press with Control held, which opens the rail's menu on macOS, does not jump", async () => {
  const view = await mount({ rows: rowsOf(22) });
  const writers = traceWrites();
  await pointer("pointerdown", tick(5), { clientY: 55, pointerId: 1, ctrlKey: true });
  await settle();
  expect(writers()).toEqual([]);
  expect(highlighted).toEqual([]);
  expect(view.following).toBe(true);
});

test("a press on a tick's bookmark spot does not jump", async () => {
  const view = await mount({ rows: rowsOf(22) });
  const writers = traceWrites();
  await pointer("pointerdown", tick(5).querySelector("[data-dot-hit]")!, { clientY: 55, pointerId: 1 });
  await settle();
  expect(writers()).toEqual([]);
  expect(highlighted).toEqual([]);
  expect(view.following).toBe(true);
});

test("the landing counts from a floating tab row's foot", async () => {
  const view = await mount({ rows: rowsOf(22), topInset: 40 });
  await act(async () => tick(5).click());
  await settle();
  expect(view.screenY("user-6")).toBe(40 + LANDING_OFFSET);
});

test("a click on a prompt that is drawn highlights its bubble at once", async () => {
  const view = await mount({ rows: rowsOf(22) });
  expect(view.drawn("user-22")).toBe(true);
  await act(async () => tick(21).click());
  expect(highlighted).toEqual(["user-22"]);
  await settle();
  expect(highlighted).toEqual(["user-22"]);
});

test("the shipped list gets no mover: the rail writes the offset itself, as before", async () => {
  const view = await mount({ rows: rowsOf(22) }, "shipped");
  const writers = traceWrites();
  await act(async () => tick(5).click());
  expect(writers()).toContain("minimap");
  await settle();
  expect(view.drawn("user-6")).toBe(true);
});

test("a drag on the rail cuts to each row it crosses, and only the pressed row highlights", async () => {
  const view = await mount({ rows: rowsOf(22) });
  const list = doc.querySelector<HTMLElement>(".acpmux-minimap__list")!;
  const writers = traceWrites();
  // jsdom lays nothing out: the list's top is 0, so row n spans n*10 to n*10+10.
  await pointer("pointerdown", tick(1), { clientY: 15 });
  await pointer("pointermove", list, { clientY: 45, buttons: 1 });
  expect(list.closest("nav")!.hasAttribute("data-scrubbing")).toBe(true);
  await settle();
  expect(view.screenY("user-5")).toBe(LANDING_OFFSET);
  await pointer("pointermove", list, { clientY: 75, buttons: 1 });
  await settle();
  expect(view.screenY("user-8")).toBe(LANDING_OFFSET);
  await pointer("pointerup", list, { clientY: 75 });
  expect(writers()).toEqual(["anchor"]);
  // The press landed its own row (tick 1) as a click does; the rows the drag crossed cut with no highlight.
  expect(highlighted).toEqual(["user-2"]);
});

test("Next and Previous Turn ride to a drawn prompt on the engine's glide, and land exact", async () => {
  const view = await mount({ rows: rowsOf(22) });
  await act(async () => tick(5).click());
  await settle();
  const from = view.scroller.scrollTop;
  expect(view.drawn("user-7")).toBe(true);
  const writers = traceWrites();
  await command("nextTurn");
  // The ride starts where the view is, and the frames ease it: the engine's glide, not a ride on the
  // scroller. A frame may have run since the press on a loaded host, so the row is on its way, not there.
  expect(view.screenY("user-7")).not.toBe(LANDING_OFFSET);
  await settle(2);
  expect(scrollRunning(view.scroller)).toBe(false);
  await play(STEP_MS + 60);
  expect(view.screenY("user-7")).toBe(LANDING_OFFSET);
  expect(view.scroller.scrollTop).toBeGreaterThan(from);
  expect(writers()).toContain("glide");
  expect(writers()).not.toContain("minimap");
  await command("previousTurn");
  await play(STEP_MS + 60);
  expect(view.screenY("user-6")).toBe(LANDING_OFFSET);
  // A step flashes no bubble.
  expect(highlighted).toEqual(["user-6"]);
});

test("a wheel over a rail that scrolls itself leaves a step's ride running; the reader's wheel over the transcript ends it", async () => {
  const view = await mount({ rows: rowsOf(70) });
  const list = doc.querySelector<HTMLElement>(".acpmux-minimap__list")!;
  expect(list.hasAttribute("data-rail-scrolls")).toBe(true);
  const wheel = (target: Element) =>
    act(async () => {
      target.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true, cancelable: true }));
    });
  await act(async () => tick(65).click());
  await settle();
  // The wheel browses the rail: it is not the reader's input on the transcript, and the ride lands.
  await command("nextTurn");
  await settle(2);
  await wheel(list);
  await play(STEP_MS + 60);
  expect(view.screenY("user-67")).toBe(LANDING_OFFSET);
  // The same wheel over the transcript is the reader's: the ride ends where it is.
  await command("nextTurn");
  await settle(2);
  await wheel(view.scroller);
  await play(STEP_MS + 60);
  expect(view.screenY("user-68")).toBeGreaterThan(LANDING_OFFSET);
});

test("under Reduce Motion a step cuts", async () => {
  const view = await mount({ rows: rowsOf(22) });
  await act(async () => tick(5).click());
  await settle();
  reduceMotion = true;
  const writers = traceWrites();
  await command("nextTurn");
  expect(view.screenY("user-7")).toBe(LANDING_OFFSET);
  expect(writers()).toEqual(["anchor"]);
});

test("Next Bookmarked Prompt rides to a drawn prompt, cuts to one that is not, and flashes both", async () => {
  const view = await mount({ rows: rowsOf(22) });
  // acpmux tells the pane the chat's marks: prompts 8 and 20.
  await act(async () => bookmarksHeard(SESSION, [8, 20]));
  await act(async () => tick(5).click());
  await settle();
  highlighted.length = 0;
  expect(view.drawn("user-8")).toBe(true);
  expect(view.drawn("user-20")).toBe(false);
  const writers = traceWrites();
  await command("nextBookmarkedPrompt");
  // Drawn: the bubble flashes at the press, and the view rides there.
  expect(highlighted).toEqual(["user-8"]);
  // On its way, not there: a frame may have run since the press on a loaded host.
  expect(view.screenY("user-8")).not.toBe(LANDING_OFFSET);
  await play(460);
  expect(view.screenY("user-8")).toBe(LANDING_OFFSET);
  expect(writers()).toContain("glide");
  expect(writers()).not.toContain("minimap");
  // Not drawn: the view cuts there in the press, and the bubble flashes when its row mounts.
  const cut = traceWrites();
  await command("nextBookmarkedPrompt");
  expect(cut()).toEqual(["anchor"]);
  const landed = view.scroller.scrollTop;
  await settle();
  expect(view.scroller.scrollTop).toBe(landed);
  expect(view.screenY("user-20")).toBe(LANDING_OFFSET);
  expect(highlighted).toEqual(["user-8", "user-20"]);
});

test("a click on a prompt that is not loaded lands in the commit that draws it, before a frame", async () => {
  const asked: number[] = [];
  let held: (value: boolean) => void = noop;
  const loadThrough = (seq: number) => {
    asked.push(seq);
    return new Promise<boolean>((resolve) => (held = resolve));
  };
  // Turns 10 to 21 are held; the prompt index names the ten before them.
  const view = await mount({
    rows: rowsOf(12, 10),
    earlier: promptIndexOf(chat(10)),
    canLoadOlder: true,
    loadThrough,
  });
  expect(ticks()).toHaveLength(22);
  const before = view.scroller.scrollTop;
  const writers = traceWrites();
  await act(async () => tick(3).click());
  expect(asked).toEqual([4]);
  await settle();
  expect(view.scroller.scrollTop).toBe(before);
  expect(writers()).toEqual([]);
  // The page lands (the read answers, then its rows render): the commit that draws the prompt's row
  // puts the view on it.
  const release = holdFrames();
  await act(async () => held(true));
  await view.render({ rows: rowsOf(22), earlier: undefined, canLoadOlder: false });
  expect(view.screenY("user-4")).toBe(LANDING_OFFSET);
  expect(view.following).toBe(false);
  expect(highlighted).toEqual(["user-4"]);
  const landed = view.scroller.scrollTop;
  release();
  // Nothing moves after: no frame of the rail's corrects the landing.
  await settle(8);
  expect(view.screenY("user-4")).toBe(LANDING_OFFSET);
  expect(view.scroller.scrollTop).toBe(landed);
  expect(writers()).toEqual(["anchor"]);
  expect(scrollRunning(view.scroller)).toBe(false);
});

test("a far jump's window ends before the latest message: the prompt lands and pages each side move nothing", async () => {
  const asked: number[] = [];
  const returned: number[] = [];
  // Turns 100 to 121 are held, and the index names the hundred before them.
  const view = await mount({
    rows: rowsOf(22, 100),
    earlier: promptIndexOf(chat(100)),
    canLoadOlder: true,
    loadThrough: async (seq) => {
      asked.push(seq);
      return true;
    },
    onLoadOlder: async () => {},
    onLoadNewer: async () => {},
    onReturnToLatest: async () => void returned.push(1),
  });
  const height = view.scroller.scrollHeight;
  await browseRailTo(14);
  await act(async () => tick(14).click());
  expect(asked).toEqual([15]);
  // The client holds the prompt's page alone (direct.ts `jumpWindow`): turns 12 to 19, the prompt's
  // among them, and the chat goes on past its last row.
  const release = holdFrames();
  await view.render({
    rows: rowsOf(8, 12),
    earlier: promptIndexOf(chat(12)),
    later: promptIndexOf(chat(102, 20)),
    canLoadNewer: true,
  });
  expect(view.screenY("user-15")).toBe(LANDING_OFFSET);
  expect(view.following).toBe(false);
  // The rows that left are room under the window: the content is as high as it was.
  expect(view.scroller.scrollHeight).toBe(height);
  release();
  await settle(8);
  expect(view.screenY("user-15")).toBe(LANDING_OFFSET);
  expect(highlighted).toEqual(["user-15"]);
  // A page lands above, then one under: the prompt stays where it landed.
  await view.render({ rows: rowsOf(14, 6), earlier: promptIndexOf(chat(6)) });
  await settle();
  expect(view.screenY("user-15")).toBe(LANDING_OFFSET);
  await view.render({ rows: rowsOf(34, 6), later: promptIndexOf(chat(82, 40)) });
  await settle();
  expect(view.screenY("user-15")).toBe(LANDING_OFFSET);
  expect(view.following).toBe(false);
  // The view never took the window for the chat's end.
  expect(returned).toEqual([]);
});

test("the rail lights each prompt in the view of a window that goes on past its last row", async () => {
  const view = await mount({
    rows: rowsOf(22, 100),
    earlier: promptIndexOf(chat(100)),
    canLoadOlder: true,
    loadThrough: async () => true,
    onLoadOlder: async () => {},
    onLoadNewer: async () => {},
  });
  const height = view.scroller.scrollHeight;
  await browseRailTo(14);
  await act(async () => tick(14).click());
  // The client holds the prompt's page alone: the rows that left under it are room (newerReserve.ts).
  await view.render({
    rows: rowsOf(8, 12),
    earlier: promptIndexOf(chat(12)),
    later: promptIndexOf(chat(102, 20)),
    canLoadNewer: true,
  });
  await settle(8);
  expect(view.scroller.scrollHeight).toBe(height);
  expect(view.screenY("user-15")).toBe(LANDING_OFFSET);
  const lit = () =>
    ticks()
      .filter((node) => node.dataset.tone === "current")
      .map((node) => Number(node.dataset.tick));
  // Each prompt drawn in the view, from the landed one down. The room under the window is not the
  // view's foot: it left the view no height, and the rail lit the landed prompt alone.
  const inView = [14, 15, 16, 17, 18, 19].filter((index) => {
    const y = view.screenY(`user-${index + 1}`);
    return y !== undefined && y >= 0 && y < view.scroller.clientHeight;
  });
  expect(inView.length).toBeGreaterThan(1);
  expect(lit()).toEqual(inView);
});

for (const list of ["anchored", "shipped"] as const)
  test(`a prompt that shows above the bottom stack lights its tick, one under the stack does not (${list} list)`, async () => {
    // A bottom stack 88 px high on the view's foot. jsdom has no layout: the two boxes the list reads.
    const STACK = 88;
    const dock = doc.createElement("div");
    dock.className = "acpmux-dock";
    doc.body.append(dock);
    const proto = dom.window.HTMLElement.prototype;
    const real = proto.getBoundingClientRect;
    proto.getBoundingClientRect = function (this: HTMLElement) {
      const box = (top: number, height: number) =>
        ({
          top,
          bottom: top + height,
          height,
          left: 0,
          right: 1040,
          width: 1040,
          x: 0,
          y: top,
          toJSON() {},
        }) as DOMRect;
      if (this === dock) return box(VIEWPORT - STACK, STACK);
      if (this.classList.contains("acpmux-scroll")) return box(0, VIEWPORT);
      return real.call(this);
    };
    try {
      const view = await mount({ rows: rowsOf(30), dock }, list);
      await browseRailTo(10);
      await act(async () => tick(10).click());
      // The scroll event a browser sends after an offset moved (jsdom sends none): the shipped list draws from it.
      await act(async () => view.scroller.dispatchEvent(new dom.window.Event("scroll")));
      await settle(8);
      // The shipped list's offset is a whole px: a part of a px off the landing.
      expect(Math.abs(view.screenY("user-11")! - LANDING_OFFSET)).toBeLessThan(1);
      const lit = () =>
        ticks()
          .filter((node) => node.dataset.tone === "current")
          .map((node) => Number(node.dataset.tick));
      /// The reader's own scroll that draws prompt 12 `y` px under the view's top.
      const draw = async (y: number) => {
        const delta = view.screenY("user-12")! - y;
        await act(async () => {
          view.rowNode("user-12")!.dispatchEvent(new dom.window.WheelEvent("wheel", { bubbles: true, deltaY: delta }));
          // scroll-writer-ok: the reader's own scroll, as a browser moves the view.
          view.scroller.scrollTop += delta;
          view.scroller.dispatchEvent(new dom.window.Event("scroll"));
        });
        await settle();
        // A row's place can be a part of a px off the whole px asked for.
        expect(Math.abs(view.screenY("user-12")! - y)).toBeLessThan(1);
      };
      // Its box starts 2 px above the stack: in the rest gap, which the band's own view ends above.
      await draw(VIEWPORT - STACK - 2);
      expect(lit()).toContain(11);
      // 2 px down the stack it is under the stack.
      await draw(VIEWPORT - STACK + 2);
      expect(lit()).not.toContain(11);
    } finally {
      proto.getBoundingClientRect = real;
      dock.remove();
    }
  });

/// A far jump to prompt 12 of a chat of the last minute, which draws no date line: the window the
/// jump read begins at the prompt's own row, with room held above it for the twelve prompts before.
async function farWindow() {
  const now = Date.now();
  const view = await mount({
    rows: rowsOf(22, 100, now),
    earlier: promptIndexOf(chat(100, 0, now)),
    canLoadOlder: true,
    loadThrough: async () => true,
    onLoadOlder: async () => {},
    onLoadNewer: async () => {},
  });
  await browseRailTo(12);
  await act(async () => tick(12).click());
  const release = holdFrames();
  await view.render({
    rows: rowsOf(8, 12, now),
    earlier: promptIndexOf(chat(12, 0, now)),
    later: promptIndexOf(chat(102, 20, now)),
    canLoadNewer: true,
  });
  const room = Number(view.scroller.querySelector<HTMLElement>(".acpmux-spacer")!.dataset.olderRoom);
  /// The reader's wheel by `delta` px over the rows: the browser's own move, then its scroll event.
  const wheel = async (delta: number) => {
    await act(async () => {
      view.rowNode("user-13")!.dispatchEvent(new dom.window.WheelEvent("wheel", { bubbles: true, deltaY: delta }));
      // scroll-writer-ok: the reader's own scroll, as a browser moves the view.
      view.scroller.scrollTop += delta;
      view.scroller.dispatchEvent(new dom.window.Event("scroll"));
    });
    await settle();
  };
  return { view, now, room, release, wheel };
}

test("the first row of a far jump's window lands at the landing at once, and stays when older rows land", async () => {
  const { view, now, room, release } = await farWindow();
  // The thread's padding (16 px) is all the rows have over the prompt. The rest of the landing's 35 px
  // is the room held above the rows (listOlderRoom.ts): the view goes that far into it. It rested at
  // the rows' top, the prompt 16 px down and 19 px short of every other landing.
  expect(room).toBeGreaterThan(0);
  expect(view.scroller.scrollTop).toBe(room - (LANDING_OFFSET - 16));
  expect(view.screenY("user-13")).toBe(LANDING_OFFSET);
  release();
  await settle(8);
  expect(view.screenY("user-13")).toBe(LANDING_OFFSET);
  await view.render({ rows: rowsOf(14, 6, now), earlier: promptIndexOf(chat(6, 0, now)) });
  await settle();
  expect(view.scroller.scrollTop).toBeGreaterThan(0);
  expect(view.screenY("user-13")).toBe(LANDING_OFFSET);
});

test("a wheel up at a landing in the room above the rows moves nothing", async () => {
  const { view, release, wheel } = await farWindow();
  release();
  await settle(8);
  const top = view.scroller.scrollTop;
  await wheel(-40);
  // Not further into the room, and not back to the rows' top against the wheel.
  expect(view.scroller.scrollTop).toBe(top);
  expect(view.screenY("user-13")).toBe(LANDING_OFFSET);
});

test("once the reader moved down among the rows, the rows' top is where a scroll up stops again", async () => {
  const { view, room, release, wheel } = await farWindow();
  release();
  await settle(8);
  await wheel(120);
  expect(view.screenY("user-13")).toBe(LANDING_OFFSET - 120);
  await wheel(-400);
  expect(view.scroller.scrollTop).toBe(room);
  expect(view.screenY("user-13")).toBe(16);
});

test("a pending tick (a prompt the chat's count names, with no index) lands in the commit that draws it", async () => {
  const asked: number[] = [];
  let held: (value: boolean) => void = noop;
  // Turns 10 to 21 are held; the count says ten more prompts lie before them.
  const view = await mount({
    rows: rowsOf(12, 10),
    promptCount: 22,
    canLoadOlder: true,
    loadThrough: (seq) => {
      asked.push(seq);
      return new Promise<boolean>((resolve) => (held = resolve));
    },
  });
  expect(ticks()).toHaveLength(22);
  await act(async () => tick(3).click());
  // No index names the prompt: the page before the oldest held prompt is read.
  expect(asked).toEqual([10]);
  // The read answers before its rows render (a snapshot renders in a later task): the commit that
  // draws them is the one that jumps.
  const release = holdFrames();
  await act(async () => held(true));
  await view.render({ rows: rowsOf(22), canLoadOlder: false });
  expect(view.screenY("user-4")).toBe(LANDING_OFFSET);
  expect(highlighted).toEqual(["user-4"]);
  const landed = view.scroller.scrollTop;
  release();
  await settle(8);
  expect(view.screenY("user-4")).toBe(LANDING_OFFSET);
  expect(view.scroller.scrollTop).toBe(landed);
});

test("a pending tick whose rows render before the read answers lands with the answer, its rows drawn by the next frame", async () => {
  let held: (value: boolean) => void = noop;
  const view = await mount({
    rows: rowsOf(12, 10),
    promptCount: 22,
    canLoadOlder: true,
    loadThrough: () => new Promise<boolean>((resolve) => (held = resolve)),
  });
  await act(async () => tick(3).click());
  await view.render({ rows: rowsOf(22), canLoadOlder: false });
  const before = view.scroller.scrollTop;
  const writers = traceWrites();
  await act(async () => held(true));
  expect(view.scroller.scrollTop).not.toBe(before);
  const landed = view.scroller.scrollTop;
  await settle(8);
  expect(view.screenY("user-4")).toBe(LANDING_OFFSET);
  expect(view.scroller.scrollTop).toBe(landed);
  expect(highlighted).toEqual(["user-4"]);
  expect(writers()).toEqual(["anchor"]);
});

test("the full-height map: a click on a reply's mark puts the reply at the landing through the engine", async () => {
  (globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments = { "thread-minimap-layout": "full" };
  const view = await mount({ rows: rowsOf(22) });
  const rail = doc.querySelector<HTMLElement>(".acpmux-scrollmap")!;
  const replies = [...rail.querySelectorAll<HTMLElement>('.acpmux-scrollmap__mark[data-kind="agent"]')];
  expect(replies).toHaveLength(22);
  // A mark is drawn 5 px over its place on the rail; jsdom lays nothing out, so the rail's top is 0.
  const y = Number(/translateY\(([-\d.]+)px\)/.exec(replies[5]!.style.transform)![1]) + 5;
  expect(view.drawn("t5-answer")).toBe(false);
  const writers = traceWrites();
  await pointer("pointerdown", rail, { clientY: y, pointerId: 1 });
  await pointer("pointerup", rail, { clientY: y, pointerId: 1 });
  expect(writers()).toEqual(["anchor"]);
  await settle();
  expect(view.screenY("t5-answer")).toBe(LANDING_OFFSET);
  expect(writers()).toEqual(["anchor"]);
});
