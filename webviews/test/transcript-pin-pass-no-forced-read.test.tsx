// "the dream is infinite chats of infinite length with flat or no growth in cpu/memory" and "typing
// under load is not good enough" (Leo). Under load the placement pass's top self cost was
// `layoutScrollTop`: the pass wrote the follow offset (and its sub-pixel origin) and then read the
// scroller back, so each streamed token laid the whole page out again (21.9 ms per key at 1,500 rows
// with a stream). The pass takes the offset and height from what it read before it wrote and from
// what it wrote: no read of the scroller after a write, and the same offset as before.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { installJsdomScroller, scrollerEnd } from "./support/jsdomScroller";
import { settleReact } from "./support/domTeardown";
import { openSettled } from "./support/openSettled";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
dom.window.document.documentElement.dataset.agentMotion = "off";
const scope = globalThis as Record<string, unknown>;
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
  // Each element's ResizeObserver callback, which the test fires as a redrawn row would.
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
  // The transcript reads which list draws it from here (list/listFlag.ts).
  localStorage: dom.window.localStorage,
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const VIEWPORT = 600;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
installJsdomScroller(dom.window as never, () => VIEWPORT);
// jsdom has no layout: the streamed reply draws at a fractional height, as text does, so each token
// moves the view's sub-pixel origin (a style write); every other row places by its estimate.
const LIVE = "live-answer";
let liveHeight = 0;
dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
  const height = this.dataset.rowId === LIVE ? liveHeight : 0;
  return { x: 0, y: 0, top: 0, left: 0, right: 0, bottom: height, width: 0, height, toJSON() {} } as DOMRect;
};

// The order of the scroller's reads and of the style writes to the page (a property that changed),
// cut at the end of each placement pass: the shipped list's last step is `followTrace.update`, the
// anchored list's pass is its engine's `pass` (list/listEngine.ts). A scroll write is
// noted too, but it leaves the page laid out (the browser lays out before it scrolls and the scroll
// moves nothing in layout): a read after it alone lays nothing out. A read after a style write does.
type Step = { kind: "read" | "write" | "scroll"; what: string };
let log: Step[] = [];
const passes: Step[][] = [];
let scroller: HTMLElement | undefined;
const proto = dom.window.HTMLElement.prototype;
for (const name of ["scrollTop", "clientHeight", "scrollHeight"] as const) {
  const real = Object.getOwnPropertyDescriptor(proto, name)!;
  Object.defineProperty(proto, name, {
    configurable: true,
    get(this: HTMLElement) {
      if (this === scroller) log.push({ kind: "read", what: name });
      return real.get!.call(this);
    },
    set(this: HTMLElement, value: number) {
      if (this === scroller) log.push({ kind: "scroll", what: name });
      real.set?.call(this, value);
    },
  });
}
const style = dom.window.CSSStyleDeclaration.prototype;
const setProperty = style.setProperty;
const removeProperty = style.removeProperty;
style.setProperty = function (this: CSSStyleDeclaration, name: string, value: string | null, priority?: string) {
  const was = this.getPropertyValue(name);
  setProperty.call(this, name, value, priority ?? "");
  if (this.getPropertyValue(name) !== was) log.push({ kind: "write", what: `style ${name}` });
};
style.removeProperty = function (this: CSSStyleDeclaration, name: string) {
  const was = removeProperty.call(this, name);
  if (was) log.push({ kind: "write", what: `style -${name}` });
  return was;
};
// The anchored list's engine writes a style by its property (`style.height = ...`), which goes by no
// `setProperty`: those writes are noted inside its pass. Not for the shipped list, whose passes are
// cut at their end only: React's own style writes in the commit before a pass are none of the pass's.
let assigned = false;
// jsdom keeps the properties on the prototype of an element's own style object.
const properties = Object.getPrototypeOf(dom.window.document.createElement("div").style) as object;
for (const name of Object.getOwnPropertyNames(properties)) {
  const own = Object.getOwnPropertyDescriptor(properties, name);
  if (!own?.get || !own.set || !own.configurable) continue;
  Object.defineProperty(properties, name, {
    ...own,
    set(this: CSSStyleDeclaration, value: unknown) {
      if (!assigned) return own.set!.call(this, value);
      const was = own.get!.call(this);
      own.set!.call(this, value);
      if (own.get!.call(this) !== was) log.push({ kind: "write", what: `style ${name}` });
    },
  });
}

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");
const { followTrace } = await import("../src/agent-session/acpmux/followTrace");
const update = followTrace.update.bind(followTrace);
followTrace.update = (...args: Parameters<typeof followTrace.update>) => {
  update(...args);
  passes.push(log);
  log = [];
};
const { ListEngine } = await import("../src/agent-session/acpmux/list/listEngine");
const engine = ListEngine.prototype as unknown as { pass: (...args: unknown[]) => unknown };
const pass = engine.pass;
engine.pass = function (this: unknown, ...args: unknown[]) {
  // What came before the pass (a render, another pass's reader) is none of its steps.
  log = [];
  assigned = true;
  const result = pass.apply(this, args);
  assigned = false;
  passes.push(log);
  log = [];
  return result;
};

afterAll(async () => {
  followTrace.update = update;
  engine.pass = pass;
  await settleReact();
  dom.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

/// The scroller's reads that come after a style write in the same pass: each lays the page out again.
const readsAfterWrite = (steps: readonly Step[]) => {
  const written = steps.findIndex((step) => step.kind === "write");
  return written < 0 ? [] : steps.slice(written + 1).filter((step) => step.kind === "read");
};

const row = (id: string, kind: string, text?: string, version = 1): AcpmuxRow => ({ id, kind, text, version, at: 1 });
const TURNS = 500;
const history = Array.from({ length: TURNS }, (_, index) => [
  row(`t${index}-user`, "user", `Question ${index}`),
  row(`t${index}-answer`, "assistant", `Answer ${index}.\n\nWith a second paragraph so the turn has height.`),
  { ...row(`t${index}-end`, "turnSummary"), status: "completed", durationMs: 1_000 },
]).flat();
const lines = (tokens: number) => tokens + 1;
const streaming = (tokens: number) => [
  ...history,
  row("live-user", "user", "Stream a long reply"),
  row(
    "live-answer",
    "assistant",
    Array.from({ length: lines(tokens) }, (_, line) => `Streamed line ${line} with enough words to wrap.`).join("\n\n"),
    tokens + 1,
  ),
];

// Each list by name: both follow the bottom with no read of the scroller after a style write.
// `streams` on the anchored list's case: until that list is the default, it draws only a live chat's transcript.
const NO_FORCED_READ =
  "a streamed token's placement pass reads the scroller only before it writes, and follows the bottom (%s list)";
test.each(["shipped", "anchored"] as const)(NO_FORCED_READ, async (list) => {
  dom.window.localStorage.setItem("cmux.acpmux.anchoredList", list === "anchored" ? "1" : "0");
  const root = createRoot(dom.window.document.getElementById("root")!);
  const render = (tokens: number) =>
    root.render(
      <VirtualTranscript
        streams={list === "anchored"}
        rows={turnView(streaming(tokens), new Set())}
        onToggleActivity={() => {}}
        expanded={new Set()}
      />,
    );
  // The reply drawn at its new height, as its row's ResizeObserver reports it.
  const redraw = async (tokens: number) => {
    liveHeight = 30.37 + lines(tokens) * 47.41;
    const node = dom.window.document.querySelector(`[data-row-id="${LIVE}"]`)!;
    await act(async () => observers.get(node)?.([{ target: node }]));
  };
  try {
    await act(async () => render(0));
    await redraw(0);
    // The streamed tokens' passes are measured on the opened transcript, its history mounted (it mounts
    // after the open's first frame painted, not in its first commit): that mount is the open's work.
    await openSettled(dom.window);
    scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    expect(scroller.scrollTop).toBe(scrollerEnd(scroller));
    const TOKENS = 8;
    const forced: number[] = [];
    let scrolled = 0;
    let styled = 0;
    for (let token = 1; token <= TOKENS; token += 1) {
      const before = scroller.scrollTop;
      passes.length = 0;
      log = [];
      await act(async () => render(token));
      await redraw(token);
      const after = passes.flatMap(readsAfterWrite);
      forced.push(after.length);
      if (passes.some((steps) => steps.some((step) => step.kind === "scroll"))) scrolled += 1;
      if (passes.some((steps) => steps.some((step) => step.kind === "write"))) styled += 1;
      // Followed: the view rests at the scroller's end, which moved down with the reply.
      expect(scroller.scrollTop).toBe(scrollerEnd(scroller));
      expect(scroller.scrollTop).toBeGreaterThan(before);
    }
    // Each token's passes wrote the new end and its sub-pixel origin (the case that read back), and
    // read nothing after that.
    console.log(`pin pass (${list}): scroller reads after a style write, per streamed token: ${forced.join(", ")}`);
    expect(scrolled).toBe(TOKENS);
    expect(styled).toBe(TOKENS);
    expect(forced).toEqual(Array.from({ length: TOKENS }, () => 0));
  } finally {
    scroller = undefined;
    await act(async () => root.unmount());
    dom.window.localStorage.removeItem("cmux.acpmux.anchoredList");
  }
});

// WebKit scrolls a passive-wheel scroller off the main thread and delivers the wheel later: a streamed
// snapshot that commits in between sees an offset the reader moved and no event for it
// (transcript-scroll-before-wheel.test.ts in a real browser). Each list by name.
test.each(["shipped", "anchored"] as const)(
  "a streamed snapshot that commits before the reader's scroll is heard keeps their scroll up (%s list)",
  async (list) => {
    dom.window.localStorage.setItem("cmux.acpmux.anchoredList", list === "anchored" ? "1" : "0");
    const root = createRoot(dom.window.document.getElementById("root")!);
    const render = (tokens: number) =>
      root.render(
        <VirtualTranscript
          streams={list === "anchored"}
          rows={turnView(streaming(tokens), new Set())}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
    const redraw = async (tokens: number) => {
      liveHeight = 30.37 + lines(tokens) * 47.41;
      const node = dom.window.document.querySelector(`[data-row-id="${LIVE}"]`)!;
      await act(async () => observers.get(node)?.([{ target: node }]));
    };
    try {
      await act(async () => render(0));
      await redraw(0);
      await openSettled(dom.window);
      const node = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
      for (let token = 1; token <= 2; token += 1) {
        await act(async () => render(token));
        await redraw(token);
        expect(node.scrollTop).toBe(scrollerEnd(node));
      }
      // The reader's scroll reached the scroller; no wheel and no scroll event reached the page yet.
      const left = node.scrollTop - 120;
      node.scrollTop = left;
      await act(async () => render(3));
      expect(node.scrollTop).toBe(left);
      // The reply's row drawn at its new height: the reader stays where they went.
      await redraw(3);
      expect(node.scrollTop).toBe(left);
      // The late events of that scroll, then another snapshot.
      await act(async () => {
        node.dispatchEvent(new dom.window.WheelEvent("wheel", { bubbles: true, deltaY: -120 }));
        node.dispatchEvent(new dom.window.Event("scroll"));
      });
      await act(async () => render(4));
      await redraw(4);
      expect(node.scrollTop).toBe(left);
      expect(scrollerEnd(node) - node.scrollTop).toBeGreaterThan(119);
    } finally {
      await act(async () => root.unmount());
      dom.window.localStorage.removeItem("cmux.acpmux.anchoredList");
    }
  },
);

test("a streamed chunk that changes no row's height: the anchored list's pass reads and writes nothing", async () => {
  // The shipped list skips the placement pass of such a commit (`unmovedPass`, counted in the real
  // pane by agent-pane-follow-stream-unmoved-pass.test.ts). The anchored list's engine runs its pass
  // and finds nothing to do: no read of the scroller's offset or size (a forced layout after the
  // commit's own writes), no style write and no scroll write. The reply keeps its drawn height until
  // its row's observer reports another.
  dom.window.localStorage.setItem("cmux.acpmux.anchoredList", "1");
  const root = createRoot(dom.window.document.getElementById("root")!);
  /// The reply with `words` more words on its last line: the same lines, so the same drawn height.
  const rows = (words: number) => {
    const all = streaming(2);
    const live = all[all.length - 1]!;
    all[all.length - 1] = { ...live, text: `${live.text}${" more".repeat(words)}`, version: live.version + words };
    return all;
  };
  const render = (words: number) =>
    root.render(
      <VirtualTranscript
        streams
        rows={turnView(rows(words), new Set())}
        onToggleActivity={() => {}}
        expanded={new Set()}
      />,
    );
  const frame = () => act(() => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve())));
  try {
    await act(async () => render(0));
    liveHeight = 30.37 + lines(2) * 47.41;
    const node = dom.window.document.querySelector(`[data-row-id="${LIVE}"]`)!;
    await act(async () => observers.get(node)?.([{ target: node }]));
    await openSettled(dom.window);
    // The open's own work is over (its mounted window grows a step a frame): two frames with no pass.
    for (let quiet = 0, frames = 0; quiet < 2 && frames < 120; frames += 1) {
      passes.length = 0;
      await frame();
      quiet = passes.length === 0 ? quiet + 1 : 0;
    }
    scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const end = scrollerEnd(scroller);
    expect(scroller.scrollTop).toBe(end);
    for (let words = 1; words <= 6; words += 1) {
      passes.length = 0;
      log = [];
      await act(async () => render(words));
      // The commit's pass ran, and no other.
      expect(passes.length).toBe(1);
      expect(passes[0]!.map((step) => `${step.kind} ${step.what}`).join(", ")).toBe("");
      expect(scroller.scrollTop).toBe(end);
    }
  } finally {
    scroller = undefined;
    await act(async () => root.unmount());
    dom.window.localStorage.removeItem("cmux.acpmux.anchoredList");
  }
});
