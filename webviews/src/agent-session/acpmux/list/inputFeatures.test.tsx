// l10n-allow-file: test fixtures.
// The reader's page-level input on both lists: the shipped transcript (VirtualTranscript.tsx
// `TranscriptView`) and the anchored list (list/AnchoredList.tsx with list/useListInput.ts, behind its
// flag). Each case mounts a live chat's pane on one list and expects the same behaviour: the wheel over
// Jump to latest and around the transcript, the wheel over the bottom stack's parts, a notched wheel's
// glide, a margin drag's selection and its edge scroll, the Summary card's hold while the reader
// scrolls, the send's word to the composer's prompt, a fling's momentum after Jump to latest, and End
// with the page focused. On the anchored list each case also expects that no write to the scroller's
// offset went around the engine.
import { afterAll, afterEach, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../model";
import type { VirtualTranscriptProps } from "../VirtualTranscript";
import { teardownDom } from "../../../../test/support/domTeardown";
import { installJsdomScroller, scrollerEnd } from "../../../../test/support/jsdomScroller";

const dom = new JSDOM("<!doctype html><body></body>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
/// The page's clock, which only the test moves: a frame is 16 ms on it, and a wheel event is stamped
/// on it (test/transcript-jump-momentum.test.tsx says why: a loaded runner spreads frames over more
/// real time than the glides and the momentum hold allow).
let now = 1_000;
const pageClock = performance.now;
performance.now = () => now;
const frames = new Map<number, FrameRequestCallback>();
let lastFrame = 0;
const requestFrame = (callback: FrameRequestCallback) => {
  frames.set(++lastFrame, callback);
  return lastFrame;
};
const cancelFrame = (handle: number) => void frames.delete(handle);
dom.window.requestAnimationFrame = requestFrame;
dom.window.cancelAnimationFrame = cancelFrame;
/// Custom properties a case gives the page's style (jsdom loads no stylesheet): a motion token's value.
/// `tokenReads`: each read of a custom property through the page's computed style, by element.
const tokens = new Map<string, string>();
const tokenReads: { element: Element; name: string }[] = [];
const computedStyle = dom.window.getComputedStyle.bind(dom.window);
const styleOf = (element: Element, pseudo?: string | null) => {
  const style = computedStyle(element, pseudo);
  const read = style.getPropertyValue.bind(style);
  style.getPropertyValue = (name: string) => {
    if (name.startsWith("--")) tokenReads.push({ element, name });
    return tokens.get(name) ?? read(name);
  };
  return style;
};
dom.window.getComputedStyle = styleOf;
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
  getComputedStyle: styleOf,
  requestAnimationFrame: requestFrame,
  cancelAnimationFrame: cancelFrame,
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|WheelEvent|KeyboardEvent)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

// jsdom has no layout: a 600 px view 760 px wide, rows at their estimated heights in a column from
// 100 to 660, and a scroll offset that moves only when written, with no scroll event.
const VIEWPORT = 600;
const COLUMN = { left: 100, right: 660 };
const proto = dom.window.HTMLElement.prototype;
Object.defineProperty(proto, "clientWidth", { configurable: true, get: () => 760 });
installJsdomScroller(dom.window as never, () => VIEWPORT);
/// Writes to the transcript scroller's offset, by any code, and those the anchored list's engine made:
/// the ones with list/listEngine.ts on their call stack (the shared scroll clock and the helpers write
/// through the same controller, so its own count does not tell them apart).
let rawWrites = 0;
let engineWrites = 0;
const offset = Object.getOwnPropertyDescriptor(proto, "scrollTop")!;
Object.defineProperty(proto, "scrollTop", {
  configurable: true,
  get: offset.get,
  set(this: HTMLElement, value: number) {
    if (this.classList.contains("acpmux-scroll")) {
      rawWrites += 1;
      if (/[/\\]listEngine\.ts/.test(new Error().stack ?? "")) engineWrites += 1;
    }
    offset.set!.call(this, value);
  },
});
/// Where a mounted row is drawn, in px under the scroller's top edge.
const screenY = (row: HTMLElement) => {
  const scroller = row.closest<HTMLElement>(".acpmux-scroll");
  const thread = row.closest<HTMLElement>(".acpmux-thread");
  if (!scroller || !thread) return 0;
  return (
    (parseFloat(thread.style.top) || 0) +
    (parseFloat(row.style.top) || 0) +
    (parseFloat(row.style.marginTop) || 0) -
    scroller.scrollTop
  );
};
const box = (left: number, top: number, width: number, height: number) =>
  ({
    left,
    top,
    width,
    height,
    right: left + width,
    bottom: top + height,
    x: left,
    y: top,
    toJSON: () => ({}),
  }) as DOMRect;
/// A row's text is one line 18 px high at the row's top; the scroller is the view. A row's own box has
/// a place and no height: a height here is read as the row's drawn height (transcript/drawnHeight.ts),
/// and the rows keep their estimates.
const ROW_LINE = 18;
/// A case's own: what is drawn inside a row has a box too, a line high at the row's top.
let innerBoxes = false;
proto.getBoundingClientRect = function (this: HTMLElement) {
  if (this.classList.contains("acpmux-scroll")) return box(0, 0, 760, VIEWPORT);
  if (this.classList.contains("acpmux-row")) return box(COLUMN.left, screenY(this), COLUMN.right - COLUMN.left, 0);
  const row = innerBoxes ? this.closest<HTMLElement>(".acpmux-row") : null;
  if (row) return box(COLUMN.left, screenY(row), COLUMN.right - COLUMN.left, ROW_LINE);
  return box(0, 0, 0, 0);
};
(dom.window.Range.prototype as unknown as { getClientRects: () => DOMRect[] }).getClientRects = function (this: Range) {
  const row = this.startContainer.parentElement?.closest<HTMLElement>(".acpmux-row");
  return row ? [box(COLUMN.left, screenY(row), COLUMN.right - COLUMN.left, ROW_LINE)] : [];
};
/// Every Web Animation started (the send's flight draws its copies with them).
(proto as unknown as { animate: unknown }).animate = () => ({
  cancel() {},
  finish() {},
  onfinish: null,
  playState: "running",
});

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../VirtualTranscript");
const { keepSendOrigins, noteSendOrigins } = await import("../conversation/sendMorph");
const { turnView } = await import("../conversation/turns");
const { readAloud } = await import("../conversation/readAloud");
const { holdMomentum } = await import("../threadMinimap/momentumHold");
const { SCROLLER_FADE_ATTRIBUTE, SCROLLING_ATTRIBUTE, SHOWN_INK_PROPERTIES } = await import("../../../scrollers");
const { tabStops } = await import("../../../ui/tabReach");
const { readerScroll, releaseReaderScroll } = await import("../summary/heldWhileScrolling");
const { webSwapHold } = await import("../../../pages/shared/webSwap");
const { JUMP_LATEST } = await import("../transcriptSelectors");
const { followTrace } = await import("../followTrace");
const { MOTION_MS } = await import("../../../motion/scale.generated");

afterAll(async () => {
  performance.now = pageClock;
  await teardownDom(saved, { window: dom.window, scope });
});

const LISTS = ["shipped", "anchored"] as const;
type List = (typeof LISTS)[number];
const FLAG = "cmux.acpmux.anchoredList";
const SESSION = "chat-input";
const doc = dom.window.document;
const noop = () => {};
/// One display frame: the page's clock moves on 16 ms and the callbacks asked for before it run.
const nextFrame = async () => {
  now += 16;
  const due = [...frames.values()];
  frames.clear();
  for (const callback of due) callback(now);
};
const settle = async (count = 3) => {
  for (let frame = 0; frame < count; frame += 1) await act(nextFrame);
};

const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const turn = (index: number): AcpmuxRow[] => [
  row(`t${index}-user`, "user", `Question ${index} of the chat`),
  row(`t${index}-answer`, "assistant", `Answer ${index}.\n\nWith a second paragraph so the turn has height.`),
  { ...row(`t${index}-end`, "turnSummary"), status: "completed", durationMs: 1_000 },
];
// 24 turns: a cold open lays a chat this long out whole on its first frame (test/transcript-jump-momentum.test.tsx).
const turnsOf = (count: number) => Array.from({ length: count }, (_, index) => turn(index)).flat();
const TURNS = 24;

type Mounted = Awaited<ReturnType<typeof mount>>;
let open: Mounted | undefined;

/// A live chat's pane on `list`: the stage with the transcript, and the bottom stack floating over it.
async function mount(list: List, given: Partial<VirtualTranscriptProps> = {}) {
  // Named both ways, so the case draws the list it says whichever one is the default.
  dom.window.localStorage.setItem(FLAG, list === "anchored" ? "1" : "0");
  const main = doc.createElement("div");
  main.className = "acpmux-main";
  main.dataset.dock = "float";
  const stage = doc.createElement("div");
  stage.className = "acpmux-stage";
  const dock = doc.createElement("div");
  dock.className = "acpmux-dock";
  dock.innerHTML =
    '<div class="acpmux-notice"><span data-inside-notice>A notice</span></div>' +
    '<div class="acpmux-composer"><div class="acpmux-composer-box"><div class="acpmux-composer-prompt">' +
    '<div contenteditable="true">A prompt to send</div></div></div></div>';
  main.append(stage, dock);
  doc.body.append(main);
  const root = createRoot(stage);
  const following: boolean[] = [];
  const jumpShown: boolean[] = [];
  let props: Partial<VirtualTranscriptProps> & { rows: readonly AcpmuxRow[] } = {
    rows: turnView(turnsOf(TURNS), new Set()),
    ...given,
  };
  const expanded = new Set<string>();
  const render = (change: Partial<VirtualTranscriptProps> = {}) => {
    props = { ...props, ...change };
    return act(async () =>
      root.render(
        <VirtualTranscript
          streams
          jumpButton
          sessionId={SESSION}
          dock={dock}
          onToggleActivity={noop}
          expanded={expanded}
          onFollowingChange={(next) => following.push(next)}
          onJumpShownChange={(next) => jumpShown.push(next)}
          {...props}
        />,
      ),
    );
  };
  await render();
  await settle();
  const scroller = doc.querySelector<HTMLElement>(".acpmux-scroll")!;
  // A wheel's target is the first box on its path that scrolls (scrollers.ts `wheelTarget`).
  scroller.style.overflowY = "auto";
  /// The browser's own move of the view by `delta` px. No event comes with it.
  const move = (delta: number) => {
    // scroll-writer-ok: the reader's own scroll, as a browser moves the view.
    scroller.scrollTop += delta;
  };
  const mounted = {
    list,
    root,
    move,
    main,
    dock,
    render,
    scroller,
    following,
    jumpShown,
    get rows() {
      return props.rows;
    },
    rowNode: (id: string) =>
      [...scroller.querySelectorAll<HTMLElement>(".acpmux-row")].find((node) => node.dataset.rowId === id),
    /// The rows drawn inside the view, top to bottom.
    inView: () =>
      [...scroller.querySelectorAll<HTMLElement>(".acpmux-row")]
        .filter((node) => screenY(node) >= 20 && screenY(node) <= VIEWPORT - 60)
        .sort((a, b) => screenY(a) - screenY(b)),
    /// The scroll event a browser sends the frame after an offset moved (jsdom sends none).
    async scrollEvent() {
      await act(async () => {
        scroller.dispatchEvent(new dom.window.Event("scroll"));
      });
      await settle();
    },
    /// A wheel event over `target`, stamped on the page's clock. Returns the event.
    async wheelOver(target: Element, init: WheelEventInit) {
      const event = new dom.window.WheelEvent("wheel", { bubbles: true, cancelable: true, ...init });
      Object.defineProperty(event, "timeStamp", { value: now });
      await act(async () => {
        target.dispatchEvent(event);
      });
      return event;
    },
    /// The reader scrolls by `delta` px with a trackpad: the wheel, then the browser's own move and its event.
    async wheel(delta: number) {
      await act(async () => {
        const event = new dom.window.WheelEvent("wheel", { bubbles: true, deltaY: delta });
        Object.defineProperty(event, "timeStamp", { value: now });
        (scroller.querySelector(".acpmux-row") ?? scroller).dispatchEvent(event);
        move(delta);
        scroller.dispatchEvent(new dom.window.Event("scroll"));
      });
      await settle();
    },
    /// Runs `action`, and on the anchored list expects every write of the scroller's offset in it to be
    /// the engine's.
    async byTheEngine(action: () => Promise<unknown>) {
      const before = { raw: rawWrites, engine: engineWrites };
      await action();
      if (list === "anchored") expect(rawWrites - before.raw).toBe(engineWrites - before.engine);
    },
  };
  open = mounted;
  return mounted;
}

beforeEach(() => {
  dom.window.localStorage.clear();
  delete doc.documentElement.dataset.agentMotion;
});
afterEach(async () => {
  keepSendOrigins();
  releaseReaderScroll();
  if (open) {
    await act(async () => open!.root.unmount());
    open.main.remove();
  }
  open = undefined;
  tokens.clear();
  tokenReads.length = 0;
  innerBoxes = false;
  doc.getSelection()?.removeAllRanges();
  // Past every hold of the last case: the reader's input (1 s), a fling's momentum (4 s).
  now += 10_000;
});

/// A pointer event of the primary mouse button at a client point.
function pointer(type: string, target: EventTarget, x: number, y: number, buttons = 1) {
  const event = new dom.window.MouseEvent(type, {
    bubbles: true,
    cancelable: true,
    clientX: x,
    clientY: y,
    button: 0,
    buttons,
  });
  Object.defineProperties(event, {
    pointerId: { value: 1 },
    pointerType: { value: "mouse" },
    isPrimary: { value: true },
  });
  target.dispatchEvent(event);
  return event;
}

for (const list of LISTS) {
  describe(`the wheel around the transcript on the ${list} list`, () => {
    test("over Jump to latest it scrolls the transcript, and the view is the reader's", async () => {
      const chat = await mount(list);
      await chat.wheel(-300);
      const from = chat.scroller.scrollTop;
      expect(from).toBe(scrollerEnd(chat.scroller) - 300);
      const jump = doc.querySelector<HTMLElement>(JUMP_LATEST)!;
      expect(chat.scroller.contains(jump)).toBe(false);
      await chat.byTheEngine(async () => {
        await chat.wheelOver(jump, { deltaY: -100 });
        await chat.scrollEvent();
      });
      expect(chat.scroller.scrollTop).toBe(from - 100);
      expect(chat.following.at(-1)).toBe(false);
      // A row that arrives pulls nothing: the place is the reader's.
      await chat.render({ rows: turnView([...turnsOf(TURNS), ...turn(TURNS)], new Set()) });
      await settle();
      expect(chat.scroller.scrollTop).toBe(from - 100);
    });

    test("over the bottom stack's empty room it scrolls the transcript, also away from the latest row", async () => {
      const chat = await mount(list);
      const end = scrollerEnd(chat.scroller);
      expect(chat.scroller.scrollTop).toBe(end);
      await chat.byTheEngine(async () => {
        await chat.wheelOver(chat.dock.querySelector(".acpmux-notice")!, { deltaY: -120 });
        await chat.scrollEvent();
      });
      expect(chat.scroller.scrollTop).toBe(end - 120);
      expect(chat.following.at(-1)).toBe(false);
      // Back down over the same room: the view follows the latest row again.
      await chat.byTheEngine(async () => {
        await chat.wheelOver(chat.dock.querySelector(".acpmux-notice")!, { deltaY: 120 });
        await chat.scrollEvent();
      });
      expect(chat.scroller.scrollTop).toBe(end);
      expect(chat.following.at(-1)).toBe(true);
    });

    test("back at the latest row, the owner hears the row to keep from with the follow, before a frame", async () => {
      // The client lets go of its oldest records while the view follows, and never above the row to keep
      // from (direct.ts `setKeepFrom`). Told a frame after the follow, a record that landed in between shed
      // by the count alone and cut rows the view shows (test/agent-pane-older-paging-return-keeps-rows.test.ts).
      const heard: string[] = [];
      const chat = await mount(list, {
        onFollowingChange: (next) => heard.push(`follows ${next}`),
        onKeepFrom: (id) => heard.push(`keeps ${id}`),
      });
      const last = (word: string) => heard.filter((said) => said.startsWith(word)).at(-1);
      await chat.wheel(-300);
      // Scrolled up, the client is told no row: it sheds nothing there.
      expect(last("follows ")).toBe("follows false");
      expect(last("keeps ")).toBe("keeps null");
      heard.length = 0;
      // The reader's scroll back, and no frame after it: what the client knows as the next record lands.
      await act(async () => {
        const event = new dom.window.WheelEvent("wheel", { bubbles: true, deltaY: 300 });
        Object.defineProperty(event, "timeStamp", { value: now });
        chat.scroller.querySelector(".acpmux-row")!.dispatchEvent(event);
        chat.move(300);
        chat.scroller.dispatchEvent(new dom.window.Event("scroll"));
      });
      expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
      expect(last("follows ")).toBe("follows true");
      // The row told is the view's oldest: the first row that begins in the view, or the one its top edge cuts.
      const ids = chat.rows.map((row) => row.id);
      const begins = [...chat.scroller.querySelectorAll<HTMLElement>(".acpmux-row")]
        .filter((node) => screenY(node) >= 0)
        .sort((a, b) => screenY(a) - screenY(b))[0]!;
      const first = ids.indexOf(begins.dataset.rowId!);
      const kept = ids.indexOf((last("keeps ") ?? "").slice("keeps ".length));
      expect(first).toBeGreaterThan(0);
      expect([first - 1, first]).toContain(kept);
    });

    test("down at the scroller's end, in a view that does not follow, it follows again with no scroll event", async () => {
      // Leo, 2026-11-11 (ask-9d22a47adb): "I scroll down to the bottom. I have to, like, scroll down again
      // because it didn't realize" (test/transcript-reader-end-follows.test.tsx has the shipped list's way there).
      const chat = await mount(list);
      const end = scrollerEnd(chat.scroller);
      // A step up of a few px: the view is the reader's, and still at the scroller's end.
      await chat.wheel(-3);
      expect(chat.scroller.scrollTop).toBe(end - 3);
      expect(chat.following.at(-1)).toBe(false);
      // A wheel up there is no way back.
      await chat.wheelOver(chat.scroller.querySelector(".acpmux-row")!, { deltaY: -1, deltaX: -30 });
      await settle();
      expect(chat.following.at(-1)).toBe(false);
      // The wheel down scrolls nothing in a browser, and sends no scroll event: it alone follows again.
      await chat.byTheEngine(async () => {
        await chat.wheelOver(chat.scroller.querySelector(".acpmux-row")!, { deltaY: 40 });
        await settle();
      });
      expect(chat.following.at(-1)).toBe(true);
      // The shipped list leaves a view inside the end's dead band where it is; the engine writes the end.
      expect(chat.scroller.scrollTop).toBeGreaterThanOrEqual(end - 3);
      if (list === "anchored") expect(chat.scroller.scrollTop).toBe(end);
      // A row that arrives is followed.
      await chat.render({ rows: turnView([...turnsOf(TURNS), ...turn(TURNS)], new Set()) });
      await settle();
      expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
      expect(chat.scroller.scrollTop).toBeGreaterThan(end);
    });

    test("over the stack's own parts it scrolls nothing: the wheel is held", async () => {
      const chat = await mount(list);
      await chat.wheel(-300);
      const from = chat.scroller.scrollTop;
      for (const part of [".acpmux-composer", "[data-inside-notice]"]) {
        const event = await chat.wheelOver(chat.dock.querySelector(part)!, { deltaY: -100 });
        expect(event.defaultPrevented).toBe(true);
      }
      // A pinch and a sideways wheel are the browser's.
      const pinch = await chat.wheelOver(chat.dock.querySelector(".acpmux-composer")!, { deltaY: -100, ctrlKey: true });
      expect(pinch.defaultPrevented).toBe(false);
      await chat.scrollEvent();
      expect(chat.scroller.scrollTop).toBe(from);
    });

    test("a notched wheel eases its distance, and the next notch adds to what is left", async () => {
      const chat = await mount(list);
      const from = chat.scroller.scrollTop;
      expect(from).toBe(scrollerEnd(chat.scroller));
      await chat.byTheEngine(async () => {
        // Three lines a notch: 48 px (wheelPassThrough.ts `wheelPixels`).
        const notch = await chat.wheelOver(chat.scroller, { deltaY: -3, deltaMode: 1 });
        expect(notch.defaultPrevented).toBe(true);
        await settle(2);
        const part = from - chat.scroller.scrollTop;
        expect(part).toBeGreaterThan(0);
        expect(part).toBeLessThan(48);
        const second = await chat.wheelOver(chat.scroller, { deltaY: -3, deltaMode: 1 });
        expect(second.defaultPrevented).toBe(true);
        await settle(40);
      });
      await chat.scrollEvent();
      expect(chat.scroller.scrollTop).toBe(from - 96);
      expect(chat.following.at(-1)).toBe(false);
      // A row that arrives pulls nothing: the place is the reader's.
      await chat.render({ rows: turnView([...turnsOf(TURNS), ...turn(TURNS)], new Set()) });
      await settle();
      expect(chat.scroller.scrollTop).toBe(from - 96);
      // A trackpad's precise wheel is the browser's own scroll.
      const precise = await chat.wheelOver(chat.scroller, { deltaY: -3 });
      expect(precise.defaultPrevented).toBe(false);
    });

    test("a notch stops its glide where the reader's next input finds it, and the next notch starts from there", async () => {
      const chat = await mount(list);
      const from = chat.scroller.scrollTop;
      await chat.byTheEngine(async () => {
        await chat.wheelOver(chat.scroller, { deltaY: -3, deltaMode: 1 });
        await settle(2);
      });
      const part = chat.scroller.scrollTop;
      expect(part).toBeLessThan(from);
      expect(part).toBeGreaterThan(from - 48);
      await act(async () => {
        pointer("pointerdown", chat.scroller, 300, 300);
        pointer("pointerup", chat.scroller, 300, 300, 0);
      });
      await settle(3);
      expect(chat.scroller.scrollTop).toBe(part);
      // The way left of the stopped glide went with it: this notch is 48 px, no more.
      await chat.byTheEngine(async () => {
        await chat.wheelOver(chat.scroller, { deltaY: -3, deltaMode: 1 });
        await settle(40);
      });
      await chat.scrollEvent();
      expect(chat.scroller.scrollTop).toBe(part - 48);
    });
  });

  describe(`a press on the rows on the ${list} list`, () => {
    const withTurns = (count: number) => turnView(turnsOf(count), new Set());

    test("holds a followed view still while the reply streams on, and a wheel down follows through it", async () => {
      const chat = await mount(list);
      const end = scrollerEnd(chat.scroller);
      expect(chat.scroller.scrollTop).toBe(end);
      const text = chat.inView().at(-1)!;
      const y = screenY(text) + 5;
      await chat.byTheEngine(async () => {
        await act(async () => {
          pointer("pointerdown", text, 300, y);
        });
        await chat.render({ rows: withTurns(TURNS + 1) });
        await settle();
      });
      // The text under the pointer is where the press found it, and the view still follows.
      expect(chat.scroller.scrollTop).toBe(end);
      expect(screenY(text)).toBe(y - 5);
      expect(chat.following.at(-1)).not.toBe(false);
      expect(scrollerEnd(chat.scroller)).toBeGreaterThan(end);
      // The release holds as long as an input does.
      await chat.byTheEngine(async () => {
        await act(async () => {
          pointer("pointerup", doc.body, 300, y, 0);
        });
        await chat.render({ rows: withTurns(TURNS + 2) });
        await settle();
      });
      expect(chat.scroller.scrollTop).toBe(end);
      // A wheel down is a move to the latest row: the next chunk is followed, inside the hold.
      await chat.byTheEngine(async () => {
        await chat.wheelOver(chat.scroller.querySelector(".acpmux-row")!, { deltaY: 40 });
        await chat.render({ rows: withTurns(TURNS + 3) });
        await settle();
      });
      expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
      expect(chat.following.at(-1)).not.toBe(false);
    });
  });

  describe(`a drag up on the rows on the ${list} list`, () => {
    test("leaves the latest row at its first move, and the view stays the reader's with no scroll", async () => {
      const chat = await mount(list);
      const end = scrollerEnd(chat.scroller);
      expect(chat.scroller.scrollTop).toBe(end);
      const text = chat.inView().at(-1)!;
      const y = screenY(text) + 5;
      // A selection of text drawn 3 px up: the browser scrolls nothing and sends no scroll event.
      await chat.byTheEngine(async () => {
        await act(async () => {
          pointer("pointerdown", text, 300, y);
          pointer("pointermove", doc.body, 300, y - 3);
        });
        await settle(6);
      });
      expect(chat.following.at(-1)).toBe(false);
      // A row that arrives pulls nothing, during the drag or after its release.
      await chat.byTheEngine(async () => {
        await chat.render({ rows: turnView(turnsOf(TURNS + 1), new Set()) });
        await settle();
        await act(async () => {
          pointer("pointerup", doc.body, 300, y - 3, 0);
        });
        await settle(6);
        await chat.render({ rows: turnView(turnsOf(TURNS + 2), new Set()) });
        await settle();
      });
      expect(chat.following.at(-1)).toBe(false);
      expect(chat.scroller.scrollTop).toBe(end);
    });
  });

  // test/transcript-parked-stream.test.ts in a browser: a reader a few px over the end is parked there.
  describe(`a reader parked just over the latest row on the ${list} list`, () => {
    for (const distance of [3, 10, 20, 40, 80])
      test(`${distance} px up, they stay there while the reply streams on, and their own trip back follows again`, async () => {
        const chat = await mount(list);
        const end = scrollerEnd(chat.scroller);
        await chat.wheel(-distance);
        expect(chat.scroller.scrollTop).toBe(end - distance);
        expect(chat.following.at(-1)).toBe(false);
        // Past the time an input holds: nothing takes the reader back to the end, and no chunk does.
        now += 1_100;
        await settle();
        const reports = chat.following.filter((next) => next).length;
        await chat.byTheEngine(async () => {
          for (let chunk = 1; chunk <= 3; chunk += 1) {
            await chat.render({ rows: turnView(turnsOf(TURNS + chunk), new Set()) });
            await settle();
          }
        });
        expect(chat.scroller.scrollTop).toBe(end - distance);
        expect(chat.following.filter((next) => next).length).toBe(reports);
        expect(scrollerEnd(chat.scroller)).toBeGreaterThan(end);
        // The reader's own trip to the end: the view follows the next chunk.
        await chat.wheel(10_000);
        expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
        expect(chat.following.at(-1)).toBe(true);
        await chat.byTheEngine(async () => {
          await chat.render({ rows: turnView(turnsOf(TURNS + 4), new Set()) });
          await settle();
        });
        expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
        expect(chat.following.at(-1)).toBe(true);
      });
  });

  // A scrollbar's thumb dragged after a pause, or any move no input comes before: the first step is
  // a frame callback's write of the offset, its scroll event a frame away, and nothing reads the
  // offset in between. The frame paints the rows mounted at rest
  // (test/transcript-scroll-no-blank.test.ts "drag", round 0 frame 0, in a browser).
  describe(`a view at rest on the ${list} list`, () => {
    test("holds the history over it: a first step of three viewports up lands on rows that are drawn", async () => {
      const chat = await mount(list);
      // The history mounts after the open's first frames: over a few frames on the anchored list, in
      // a task after two frames on the shipped list (`deferHistory`).
      await settle(30);
      await act(async () => {
        await new Promise((resolve) => setTimeout(resolve, 0));
      });
      // Past every hold of the open: the reader's input and the frame guard are quiet.
      now += 2_000;
      await settle(4);
      chat.move(-3 * VIEWPORT);
      const drawn = [...chat.scroller.querySelectorAll<HTMLElement>(".acpmux-row")].map(screenY);
      // Rows from over the view's top to under its foot, with no scroll event and no frame since the step.
      expect(Math.min(...drawn)).toBeLessThanOrEqual(0);
      expect(Math.max(...drawn)).toBeGreaterThanOrEqual(VIEWPORT);
      expect(chat.inView().length).toBeGreaterThan(3);
    });
  });

  // `debug.agent_pane action=chat_state` and the browser tests (transcript-scrolled-up-stays-*,
  // transcript-scroll-before-wheel, transcript-follow) read whether a chat follows, and what turned
  // following on, from the follow trace (followTrace.ts).
  describe(`the follow trace on the ${list} list`, () => {
    const press = async (target: EventTarget, init: KeyboardEventInit) => {
      await act(async () => {
        target.dispatchEvent(new dom.window.KeyboardEvent("keydown", { bubbles: true, cancelable: true, ...init }));
      });
    };
    /// A reader parked 300 px up, their input's hold over. `arms`: the paths the trace was told since
    /// (it keeps the last 20, so they are told apart by the last one it held by then).
    const parked = async () => {
      const chat = await mount(list);
      expect(followTrace.snapshot().following).toBe(true);
      await chat.wheel(-300);
      now += 1_100;
      await settle();
      const last = followTrace.snapshot().arms.at(-1);
      const arms = () => {
        const all = followTrace.snapshot().arms;
        return all.slice(last ? all.indexOf(last) + 1 : 0);
      };
      return { chat, arms };
    };

    test("says a reader scrolled up does not follow, and arms nothing while the reply streams on", async () => {
      const { chat, arms } = await parked();
      const up = followTrace.snapshot();
      expect(up.following).toBe(false);
      expect(up.scrollTop).toBe(chat.scroller.scrollTop);
      // The scroll that stopped it: from the end, to where the reader is.
      const top = chat.scroller.scrollTop;
      expect(up.stops.at(-1)).toMatchObject({ top, previous: top + 300, clientHeight: VIEWPORT });
      for (let chunk = 1; chunk <= 3; chunk += 1) {
        await chat.render({ rows: turnView(turnsOf(TURNS + chunk), new Set()) });
        await settle();
      }
      const after = followTrace.snapshot();
      expect(after.following).toBe(false);
      expect(arms()).toEqual([]);
      expect(after.totalHeight).toBeGreaterThan(up.totalHeight);
    });

    test("names the reader's own scroll back to the end, with the wheel that made it", async () => {
      const { chat, arms } = await parked();
      await chat.wheel(10_000);
      const after = followTrace.snapshot();
      expect(after.following).toBe(true);
      expect(arms().map((arm) => arm.path)).toEqual(["reader-scroll"]);
      expect(arms()[0]!.input).toStartWith("wheel ");
    });

    test("names End, Jump to latest and a send", async () => {
      const ways: [string, (chat: Mounted) => Promise<unknown>][] = [
        ["end-key", () => press(doc.body, { key: "End" })],
        ["jump", () => act(async () => doc.querySelector<HTMLButtonElement>(JUMP_LATEST)!.click())],
        ["send", (chat) => chat.render({ sends: 1 })],
      ];
      for (const [path, take] of ways) {
        const { chat, arms } = await parked();
        await take(chat);
        await settle(60);
        const after = followTrace.snapshot();
        expect(after.following).toBe(true);
        expect(arms().map((arm) => arm.path)).toEqual([path]);
        await act(async () => chat.root.unmount());
        chat.main.remove();
        open = undefined;
        now += 10_000;
      }
    });
  });

  describe(`a scroll of one px on the ${list} list`, () => {
    test("is the reader's place: older rows that land above keep the row where it is drawn", async () => {
      const chat = await mount(list);
      await chat.wheel(-300);
      const row = chat.inView()[0]!;
      const y = screenY(row);
      // A wheel's eased scroll ends on steps of one px (a slow trackpad makes them too).
      for (const step of [-1, -1, -1]) await chat.wheel(step);
      expect(screenY(row)).toBe(y + 3);
      expect(chat.following.at(-1)).toBe(false);
      // Three turns land above: the list writes the offset, from where the reader's last px left the view.
      const before = chat.scroller.scrollTop;
      await chat.byTheEngine(async () => {
        await chat.render({ rows: turnView([...[-3, -2, -1].flatMap(turn), ...turnsOf(TURNS)], new Set()) });
        await settle();
      });
      expect(row.isConnected).toBe(true);
      expect(chat.scroller.scrollTop).toBeGreaterThan(before);
      // Under a px from where it was drawn: the shipped list places a row to a part of a px here.
      expect(Math.abs(screenY(row) - (y + 3))).toBeLessThan(1);
    });
  });

  describe(`a margin drag's selection on the ${list} list`, () => {
    /// jsdom finds no caret at a point: the caret is in the first text of the row drawn at that height,
    /// one character in per 50 px across.
    const withCarets = async (chat: Mounted, run: () => Promise<void>) => {
      const page = doc as unknown as { caretRangeFromPoint?: (x: number, y: number) => Range | null };
      page.caretRangeFromPoint = (x, y) => {
        const rows = [...chat.scroller.querySelectorAll<HTMLElement>(".acpmux-row")].sort(
          (a, b) => screenY(a) - screenY(b),
        );
        const under = rows.filter((node) => screenY(node) <= y).at(-1) ?? rows[0];
        const walker = under && doc.createTreeWalker(under, 4);
        let text = walker?.nextNode();
        while (text && !text.textContent?.trim()) text = walker!.nextNode();
        if (!text) return null;
        const range = doc.createRange();
        range.setStart(text, Math.min(text.textContent!.length, Math.floor(x / 50)));
        return range;
      };
      try {
        await run();
      } finally {
        delete page.caretRangeFromPoint;
      }
    };
    const spacer = (chat: Mounted) => chat.scroller.querySelector<HTMLElement>(".acpmux-spacer")!;

    test("a drag from the gutter selects text, and the selection's two end rows stay mounted far from the view", async () => {
      const chat = await mount(list, { rows: turnView(turnsOf(90), new Set()) });
      await withCarets(chat, async () => {
        const shown = chat.inView().filter((node) => node.textContent?.trim());
        const first = shown[0]!;
        const last = shown.at(-1)!;
        expect(first).not.toBe(last);
        const ids = [first.dataset.rowId!, last.dataset.rowId!];
        // A press in the left gutter beside the first row, a drag down to the last one, and the release.
        await act(async () => {
          const press = pointer("pointerdown", spacer(chat), 20, screenY(first) + 5);
          expect(press.defaultPrevented).toBe(true);
          pointer("pointermove", doc.body, 300, screenY(last) + 5);
          await nextFrame();
          pointer("pointerup", doc.body, 300, screenY(last) + 5, 0);
        });
        await settle();
        const selection = doc.getSelection()!;
        expect(selection.isCollapsed).toBe(false);
        expect(first.contains(selection.anchorNode)).toBe(true);
        expect(last.contains(selection.focusNode)).toBe(true);
        // The reader scrolls far up: the rows around the selection leave, its two ends stay.
        const neighbour = shown[1] === last ? undefined : shown[1]!.dataset.rowId!;
        for (let step = 0; step < 8; step += 1) await chat.wheel(-1000);
        await settle(30);
        expect(chat.scroller.scrollTop).toBeLessThan(scrollerEnd(chat.scroller) - 7000);
        for (const id of ids) expect(chat.rowNode(id)?.isConnected).toBe(true);
        if (neighbour) expect(chat.rowNode(neighbour)).toBeUndefined();
        expect(first.contains(selection.anchorNode)).toBe(true);
        expect(selection.isCollapsed).toBe(false);
        // The selection is cleared: its rows go with the rest.
        await act(async () => {
          selection.removeAllRanges();
          doc.dispatchEvent(new dom.window.Event("selectionchange"));
        });
        await settle(30);
        for (const id of ids) expect(chat.rowNode(id)).toBeUndefined();
      });
    });

    test("a drag past the view's top edge scrolls the view up as the reader's scroll", async () => {
      const chat = await mount(list);
      await withCarets(chat, async () => {
        const first = chat.inView().filter((node) => node.textContent?.trim())[0]!;
        const from = chat.scroller.scrollTop;
        expect(from).toBe(scrollerEnd(chat.scroller));
        await chat.byTheEngine(async () => {
          await act(async () => {
            pointer("pointerdown", spacer(chat), 20, screenY(first) + 5);
            pointer("pointermove", doc.body, 20, screenY(first) + 40);
            await nextFrame();
            // 60 px over the view: 30 px a frame (gutterSelect.ts `edgeScrollStep`).
            pointer("pointermove", doc.body, 20, -60);
            for (let frame = 0; frame < 3; frame += 1) await nextFrame();
            pointer("pointerup", doc.body, 20, -60, 0);
          });
          await chat.scrollEvent();
        });
        expect(chat.scroller.scrollTop).toBe(from - 90);
        expect(chat.following.at(-1)).toBe(false);
      });
    });
  });

  describe(`a web update's reload on the ${list} list`, () => {
    test("waits while the reader's place is still to be told, and no longer once it is", async () => {
      const told: unknown[] = [];
      const chat = await mount(list, { onAnchor: (place) => void told.push(place) });
      await chat.wheel(-300);
      const before = told.length;
      expect(webSwapHold(doc)).toBe("transcript.place-unsaved");
      // The place is told once the view rests.
      // fixed-wait: a poll for the told place; the engine's rest timer runs on the real clock.
      for (let wait = 0; wait < 40 && told.length === before; wait += 1)
        await act(() => new Promise<void>((done) => setTimeout(done, 25)));
      expect(told.length).toBeGreaterThan(before);
      expect(webSwapHold(doc)).not.toBe("transcript.place-unsaved");
    });
  });

  describe(`minimal motion under load on the ${list} list`, () => {
    test("frames that miss their budget after the reader's input mark the chat", async () => {
      const chat = await mount(list);
      // The chat rests: its frames are not read.
      await settle(120);
      expect(doc.querySelector('[data-chat-motion="minimal"]')).toBeNull();
      await chat.wheel(-200);
      for (let frame = 0; frame < 10; frame += 1)
        await act(async () => {
          now += 84;
          await nextFrame();
        });
      expect(doc.querySelector('[data-chat-motion="minimal"]')).not.toBeNull();
    });
  });

  describe(`the Summary card's hold on the ${list} list`, () => {
    test("is on for the reader's own scroll, and for a wheel that moves nothing at the top of the loaded rows", async () => {
      const chat = await mount(list);
      expect(readerScroll.read()).toBe(false);
      await chat.wheel(-200);
      expect(readerScroll.read()).toBe(true);
      releaseReaderScroll();
      // At the very top a wheel up moves nothing: older history may page in under it all the same.
      await chat.wheel(-100_000);
      expect(chat.scroller.scrollTop).toBe(0);
      releaseReaderScroll();
      now += 2_000;
      await chat.wheelOver(chat.scroller.querySelector(".acpmux-row")!, { deltaY: -40 });
      expect(readerScroll.read()).toBe(true);
    });

    test("stays off while the view follows a reply that grows, and for a jump from code", async () => {
      const chat = await mount(list);
      const rows = turnsOf(TURNS);
      await chat.render({ rows: turnView([...rows, ...turn(TURNS)], new Set()) });
      await chat.scrollEvent();
      expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
      expect(readerScroll.read()).toBe(false);
      // A reader far up, long enough ago, sends a prompt: the view goes to the latest row from code.
      await chat.wheel(-400);
      releaseReaderScroll();
      now += 2_000;
      await chat.render({ sends: 1 });
      await settle(60);
      await chat.scrollEvent();
      expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
      expect(readerScroll.read()).toBe(false);
    });
  });

  describe(`the send's word to the composer's prompt on the ${list} list`, () => {
    const layer = () => doc.querySelector("[data-send-morph-layer]");
    /// The composer notes the prompt it sends (Composer.tsx), with the send's motion step on: the
    /// product's step is 0, and a prompt then lands in place on every path.
    const noteComposer = (chat: Mounted) => noteSendOrigins([], chat.dock.querySelector(".acpmux-composer-box"));
    beforeEach(() => void tokens.set("--agent-motion-send", `${MOTION_MS.standard}ms`));

    test("a prompt sent from the latest row becomes its message: its copies are drawn in the send's commit", async () => {
      const chat = await mount(list);
      noteComposer(chat);
      await chat.render({ sends: 1 });
      expect(layer()).not.toBeNull();
    });

    test("a prompt sent while scrolled up fades in where it lands: nothing is copied, and the view goes to the latest row", async () => {
      const chat = await mount(list);
      await chat.wheel(-400);
      noteComposer(chat);
      await chat.render({ sends: 1 });
      expect(layer()).toBeNull();
      await settle(60);
      await chat.scrollEvent();
      expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
      expect(chat.following.at(-1)).toBe(true);
    });

    test("a chat that drew no row has no latest row to become", async () => {
      const chat = await mount(list, { rows: [] });
      noteComposer(chat);
      // The send's commit has the rows of before it: the prompt's row comes with its echo.
      await chat.render({ sends: 1 });
      expect(layer()).toBeNull();
      await chat.render({ rows: turnView(turn(0).slice(0, 1), new Set()) });
      expect(layer()).toBeNull();
    });
  });

  describe(`a fling's momentum on the ${list} list`, () => {
    /// One frame of a trackpad scroll: the wheel event over a row, then the browser's own move of the
    /// offset by its delta and the scroll event it fires.
    const wheelFrame = async (chat: Mounted, deltaY: number) => {
      await act(async () => {
        const over = chat.scroller.querySelector(".acpmux-row") ?? chat.scroller;
        const event = new dom.window.WheelEvent("wheel", { deltaY, bubbles: true, cancelable: false });
        Object.defineProperty(event, "timeStamp", { value: now });
        over.dispatchEvent(event);
        // scroll-writer-ok: the browser's own move of the view by the fling.
        chat.scroller.scrollTop += deltaY;
        chat.scroller.dispatchEvent(new dom.window.Event("scroll"));
        await nextFrame();
      });
    };
    /// A fling up: 30 frames of momentum decaying from 60 px a frame.
    const fling = Array.from({ length: 30 }, (_, frame) => -Math.max(1, Math.round(60 * 0.9 ** frame)));

    for (const motion of ["off", "on"] as const)
      test(`Jump to latest mid-fling (motion ${motion}) ends the momentum at the latest message, still following`, async () => {
        if (motion === "off") doc.documentElement.dataset.agentMotion = "off";
        const chat = await mount(list);
        const latest = scrollerEnd(chat.scroller);
        expect(chat.scroller.scrollTop).toBe(latest);
        const button = () => doc.querySelector<HTMLButtonElement>(JUMP_LATEST)!;
        // The reader flings up the chat; a few frames in, they press Jump to latest.
        for (const delta of fling.slice(0, 8)) await wheelFrame(chat, delta);
        expect(chat.scroller.scrollTop).toBeLessThan(latest - VIEWPORT / 2);
        expect(chat.following.at(-1)).toBe(false);
        await act(async () => button().click());
        // The rest of the fling's momentum keeps arriving.
        for (const delta of fling.slice(8)) await wheelFrame(chat, delta);
        // The jump's own glide (motion on) runs out; nothing more arrives.
        await settle(60);
        expect(chat.scroller.scrollTop).toBe(latest);
        expect(chat.following.at(-1)).toBe(true);
        expect(button().dataset.shown).toBeUndefined();
        // The reader's next gesture, after a pause, is theirs: it scrolls up and lets go of the latest row.
        // Its first step is past the end's dead band (virtualTranscriptModel.ts FOLLOW_BOTTOM_DEADBAND_PX).
        now += 150;
        for (const delta of [-6, -12, -30]) await wheelFrame(chat, delta);
        expect(chat.scroller.scrollTop).toBe(latest - 48);
        expect(chat.following.at(-1)).toBe(false);
      }, 30_000);
    test("a row another writer scrolled to mid-fling (a link's reveal) stays where that scroll put it", async () => {
      const chat = await mount(list);
      for (const delta of fling.slice(0, 8)) await wheelFrame(chat, delta);
      // links.ts `scrollToRow`: the browser scrolls the row into view, and the momentum is held there.
      const target = chat.scroller.scrollTop - 500;
      await act(async () => {
        // scroll-writer-ok: the browser's own scroll of a row into view.
        chat.scroller.scrollTop = target;
        holdMomentum(chat.scroller, () => target);
        chat.scroller.dispatchEvent(new dom.window.Event("scroll"));
        await nextFrame();
      });
      await settle(10);
      expect(chat.scroller.scrollTop).toBe(target);
      expect(chat.following.at(-1)).toBe(false);
    });
  });

  describe(`End with the page focused on the ${list} list`, () => {
    const press = async (target: EventTarget, init: KeyboardEventInit) => {
      const event = new dom.window.KeyboardEvent("keydown", { bubbles: true, cancelable: true, ...init });
      await act(async () => {
        target.dispatchEvent(event);
      });
      return event;
    };

    for (const key of [{ key: "End" }, { key: "ArrowDown", metaKey: true }])
      test(`${key.metaKey ? "Cmd-Down" : "End"} goes to the latest message, as Jump to latest does`, async () => {
        const chat = await mount(list);
        await chat.wheel(-700);
        now += 2_000;
        expect(chat.following.at(-1)).toBe(false);
        let event!: KeyboardEvent;
        await chat.byTheEngine(async () => {
          event = await press(doc.body, key);
          await settle(60);
        });
        await chat.scrollEvent();
        expect(event.defaultPrevented).toBe(true);
        expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
        expect(chat.following.at(-1)).toBe(true);
      });

    test("a field keeps its End, a key another handler took is left alone, and Shift-End selects", async () => {
      const chat = await mount(list);
      await chat.wheel(-700);
      now += 2_000;
      const parked = chat.scroller.scrollTop;
      const field = doc.createElement("input");
      chat.main.append(field);
      expect((await press(field, { key: "End" })).defaultPrevented).toBe(false);
      expect((await press(doc.body, { key: "End", shiftKey: true })).defaultPrevented).toBe(false);
      const taken = (event: Event) => event.preventDefault();
      doc.body.addEventListener("keydown", taken);
      await press(doc.body, { key: "End" });
      doc.body.removeEventListener("keydown", taken);
      await settle(60);
      await chat.scrollEvent();
      expect(chat.scroller.scrollTop).toBe(parked);
      expect(chat.following.at(-1)).toBe(false);
    });
  });

  describe(`what else the transcript installs on the ${list} list`, () => {
    test("Tab toward a row's control mounted out of view lands on the first one in view", async () => {
      const chat = await mount(list);
      await chat.wheel(-900);
      innerBoxes = true;
      const page = doc as unknown as { elementFromPoint?: (x: number, y: number) => Element | null };
      page.elementFromPoint = () => null;
      const before = doc.createElement("button");
      doc.body.insertBefore(before, chat.main);
      try {
        const stops = tabStops(chat.scroller).filter((stop) => stop.closest(".acpmux-row"));
        const shown = (stop: HTMLElement) => {
          const y = screenY(stop.closest<HTMLElement>(".acpmux-row")!);
          return y + ROW_LINE > 0 && y < VIEWPORT;
        };
        // The list mounts rows past the view's top edge, and their controls are the document's next stops.
        expect(stops.length).toBeGreaterThan(0);
        expect(shown(stops[0]!)).toBe(false);
        before.focus();
        const from = chat.scroller.scrollTop;
        const tab = new dom.window.KeyboardEvent("keydown", { key: "Tab", bubbles: true, cancelable: true });
        await act(async () => {
          before.dispatchEvent(tab);
        });
        expect(tab.defaultPrevented).toBe(true);
        const focused = doc.activeElement as HTMLElement;
        expect(chat.scroller.contains(focused)).toBe(true);
        expect(shown(focused)).toBe(true);
        expect(chat.scroller.scrollTop).toBe(from);
      } finally {
        before.remove();
        delete page.elementFromPoint;
      }
    });

    test("a CSS motion that starts in a row out of view is drawn at its end", async () => {
      const chat = await mount(list);
      await chat.wheel(-900);
      const view = dom.window as unknown as { CSSAnimation?: unknown };
      class CssMotion {
        playState = "running";
        animationName = "cv-test-fade";
        effect = {
          getComputedTiming: () => ({ endTime: 200 }),
          getKeyframes: () => [{ opacity: "0" }, { opacity: "1" }],
        };
        finished = 0;
        finish() {
          this.finished += 1;
        }
      }
      view.CSSAnimation = CssMotion;
      try {
        const rows = [...chat.scroller.querySelectorAll<HTMLElement>(".acpmux-row")];
        const start = async (row: HTMLElement) => {
          const motion = new CssMotion();
          const target = row.firstElementChild as HTMLElement;
          (target as unknown as { getAnimations: () => unknown[] }).getAnimations = () => [motion];
          await act(async () => {
            target.dispatchEvent(new dom.window.Event("animationstart", { bubbles: true }));
          });
          return motion.finished;
        };
        const above = rows.find((row) => row.firstElementChild && screenY(row) < -100)!;
        const inside = rows.find((row) => row.firstElementChild && screenY(row) > 100 && screenY(row) < 400)!;
        expect(await start(above)).toBe(1);
        expect(await start(inside)).toBe(0);
      } finally {
        delete view.CSSAnimation;
      }
    });

    test("the shown scrollbar fades in with the scrolling mark", async () => {
      const root = doc.documentElement;
      root.setAttribute(SCROLLER_FADE_ATTRIBUTE, "");
      tokens.set("--cmux-scroller-fade-in", "200ms");
      try {
        const chat = await mount(list);
        chat.scroller.removeAttribute(SCROLLING_ATTRIBUTE);
        await settle(30);
        expect(chat.scroller.style.getPropertyValue(SHOWN_INK_PROPERTIES.property)).toBe("");
        await act(async () => {
          chat.scroller.setAttribute(SCROLLING_ATTRIBUTE, "");
        });
        await settle(4);
        const ink = parseFloat(chat.scroller.style.getPropertyValue(SHOWN_INK_PROPERTIES.property));
        expect(ink).toBeGreaterThan(0);
        expect(ink).toBeLessThan(SHOWN_INK_PROPERTIES.full);
      } finally {
        root.removeAttribute(SCROLLER_FADE_ATTRIBUTE);
      }
    });

    test("Read aloud stops when the pane shows another chat", async () => {
      const voice = { cancels: 0, cancel: () => void (voice.cancels += 1), speak: noop };
      const view = dom.window as unknown as { speechSynthesis?: unknown };
      view.speechSynthesis = voice;
      scope.SpeechSynthesisUtterance = class {};
      try {
        const chat = await mount(list);
        readAloud("t3-answer", "Answer 3.");
        expect(voice.cancels).toBe(1);
        await chat.render({ rows: [...chat.rows] });
        expect(voice.cancels).toBe(1);
        await chat.render({ sessionId: "another-chat" });
        expect(voice.cancels).toBe(2);
      } finally {
        delete view.speechSynthesis;
        delete scope.SpeechSynthesisUtterance;
      }
    });

    test("the send's motion tokens are read ahead of the send", async () => {
      const chat = await mount(list);
      // In an idle moment after the mount (ui/motion/motionTokens.ts: 50 ms where the page has no idle callback).
      await act(async () => {
        // fixed-wait: the read has no event; it runs in the page's idle moment, a 50 ms timer here.
        await new Promise((done) => setTimeout(done, 120));
      });
      const read = (element: Element, name: string) =>
        tokenReads.some((entry) => entry.element === element && entry.name === name);
      const thread = chat.scroller.querySelector(".acpmux-thread")!;
      for (const name of ["--agent-motion-send", "--agent-motion-move", "--agent-motion-in"]) {
        expect(read(chat.scroller, name)).toBe(true);
        expect(read(thread, name)).toBe(true);
      }
    });
  });

  describe(`a transcript that goes on the ${list} list`, () => {
    test("tells the pane that Jump to latest shows no more", async () => {
      const chat = await mount(list);
      await chat.wheel(-700);
      expect(chat.jumpShown.at(-1)).toBe(true);
      await act(async () => chat.root.unmount());
      chat.main.remove();
      open = undefined;
      expect(chat.jumpShown.at(-1)).toBe(false);
    });
  });
}
