// l10n-allow-file: test fixture prompts, answers and stack labels, not shipped UI.
// The bottom stack moves no row on its own, in both lists (https://github.com/manaflow-ai/cmux/issues/66758:
// "the transcript keeps shifting up and down" while an agent works). The stack floats over the view's
// foot, and its reach is room under the last row, so a view that follows would move every row with each
// change of the stack. Three parts of it move none:
// - the running tray: a line that leaves on its own while a turn runs keeps its room, and the next
//   line comes back into it; what the reader opens lies over the rows' foot until the rows move anyway,
//   Jump to latest, or the wheel past the end;
// - a notice (the host's line, Retrying…): it lies over the rows' foot, within the rest gap;
// - the saved copy's stack: room it took that the live stack lacks until acpmux's state comes;
// - a queued prompt's card that leaves as the prompt is sent: its room stays for the prompt's row.
//
// The shipped list keeps one room number for this (conversation/roomUnder.ts `stackHolds`); the anchored
// list takes the same holds out of the room its engine places (list/listStackRoom.ts). Each case here
// mounts the transcript once as each list and reads where the rows are drawn and how far the last
// row's foot is from the stack's top.
//
// jsdom has no layout, so this page gives the lists the least of one: a view 600 px high, rows 50 px
// high drawn where their frames place them, a scroll height read from the spacer, an offset the page
// clamps to it, and a stack whose parts are as tall as the case says.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";
import { mountedSettled } from "../../../../test/support/mountedSettled";
import { mountedTranscript } from "../../../../test/support/mountedTranscript";
import type { AcpmuxRow } from "../model";

const VIEW = 600;
const ROW = 50;
const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
type Observed = (entries: { target: Element; contentRect: { height: number } }[]) => void;
/// Each observed element's ResizeObserver callbacks, which a case fires as the stack's resize would.
const observers = new Map<Element, Set<Observed>>();
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  location: dom.window.location,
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
    private readonly seen = new Set<Element>();
    constructor(private readonly callback: Observed) {}
    observe(target: Element) {
      this.seen.add(target);
      if (!observers.has(target)) observers.set(target, new Set());
      observers.get(target)!.add(this.callback);
    }
    unobserve(target: Element) {
      this.seen.delete(target);
      observers.get(target)?.delete(this.callback);
    }
    disconnect() {
      for (const target of this.seen) observers.get(target)?.delete(this.callback);
      this.seen.clear();
    }
  },
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (
    /^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|MouseEvent|WheelEvent|CustomEvent)/.test(key) &&
    !(key in scope)
  )
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
// No motion plays here: the rows are read where the lists place them.
dom.window.document.documentElement.dataset.agentMotion = "off";
const doc = dom.window.document;
const proto = dom.window.HTMLElement.prototype;
const isScroller = (node: HTMLElement) => node.classList.contains("acpmux-scroll");
const offsets = new WeakMap<HTMLElement, number>();
const px = (value: string | undefined) => Number.parseFloat(value ?? "") || 0;
const contentOf = (node: HTMLElement) =>
  Math.round(px(node.querySelector<HTMLElement>(".acpmux-spacer")?.style.height));
Object.defineProperty(proto, "clientHeight", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? VIEW : 10_000;
  },
});
Object.defineProperty(proto, "clientWidth", { configurable: true, get: () => 760 });
Object.defineProperty(proto, "scrollHeight", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? Math.max(VIEW, contentOf(this)) : 0;
  },
});
// A browser never shows an offset past the content's end: it is clamped when read and when written.
const clamped = (node: HTMLElement, value: number) => Math.max(0, Math.min(value, node.scrollHeight - VIEW));
Object.defineProperty(proto, "scrollTop", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? clamped(this, offsets.get(this) ?? 0) : 0;
  },
  set(this: HTMLElement, value: number) {
    offsets.set(this, clamped(this, Math.round(value)));
  },
});
/// The height each row is drawn at, where a case set one.
const drawn = new Map<string, number>();
/// The height of a part of a stack: the element says it (`data-height`), and a stack is its parts.
const partHeight = (node: HTMLElement): number =>
  node.dataset.height !== undefined
    ? Number(node.dataset.height)
    : [...node.children].reduce((sum, child) => sum + partHeight(child as HTMLElement), 0);
/// A row is drawn where its frame places it: its `top` and margin in the thread, under the view's
/// offset. A stack lies on the view's foot.
proto.getBoundingClientRect = function (this: HTMLElement) {
  const box = (top: number, height: number) =>
    ({ top, bottom: top + height, height, left: 0, right: 760, width: 760, x: 0, y: top, toJSON() {} }) as DOMRect;
  const stack = this.closest<HTMLElement>(".acpmux-dock");
  if (stack) {
    const height = partHeight(this);
    return box(stack === this ? VIEW - height : 0, height);
  }
  const row = this.closest<HTMLElement>(".acpmux-row");
  const view = this.closest<HTMLElement>(".acpmux-scroll");
  // The thread is drawn at its `top` under the view's offset, and each row at its own under that.
  if (view && this.classList.contains("acpmux-thread")) return box(px(this.style.top) - view.scrollTop, 0);
  const thread = row?.closest<HTMLElement>(".acpmux-thread");
  const top = row && view ? px(row.style.top) + px(row.style.marginTop) + px(thread?.style.top) - view.scrollTop : 0;
  return box(top, row === this ? (drawn.get(row.dataset.rowId ?? "") ?? ROW) : isScroller(this) ? VIEW : 0);
};
proto.getClientRects = function (this: HTMLElement) {
  return [this.getBoundingClientRect()] as unknown as DOMRectList;
};

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../App");
const { HELD_ROOM_QUIET_MS } = await import("../conversation/roomUnder");
const { restRoom } = await import("../model");
const { SNAPSHOT_HOST_TAG, SNAPSHOT_SHOWN_GLOBAL } = await import("../chatSnapshot/shared");
const { JUMP_LATEST } = await import("../transcriptSelectors");
const { releaseReaderScroll } = await import("../summary/heldWhileScrolling");
const { FIELD_GROWTH_EVENT, markGrowthPending } = await import("../composer/fieldGrowthEvent");
const { foldMotion, foldMs } = await import("../conversation/fold");
const { HELD_RISE_QUIET_MS, watchDockMotion } = await import("./listDockMotion");
const { pageLanes } = await import("../schedule");

afterAll(async () => {
  dom.window.location.hash = "";
  await teardownDom(saved, { window: dom.window, scope });
});

let at = 0;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: (at += 1_000),
  ...extra,
});
/// A chat several views long: the view follows its end.
const history = Array.from({ length: 40 }, (_, index) =>
  row(`h${index}`, index % 2 ? "assistant" : "user", { text: `Message ${index}` }),
);
/// The running turn's live line, the last row while it thinks.
const liveLine = () => row("live", "thinking", { text: "Thinking", below: true });
/// The view is still past the wait after which held blank room goes.
// fixed-wait: the quiet window itself (HELD_ROOM_QUIET_MS) is the input under test.
const quiet = () => act(async () => new Promise((resolve) => setTimeout(resolve, HELD_ROOM_QUIET_MS + 150)));
const nextFrame = () => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));
const REST = restRoom();
/// How far `gap` is from `want`. A list writes its offset in whole px, so a gap named from the rest gap
/// is under a px off it (the rows' heights do not sum to a whole px).
const offBy = (gap: number, want: number) => Math.abs(gap - want);

type Parts = { tray?: number; notice?: number; queue?: number; card?: number; ask?: number };
type Props = {
  rows: AcpmuxRow[];
  working?: boolean;
  dockPending?: boolean;
  jumpButton?: boolean;
  queueWithdrawn?: readonly string[];
  /// The queue's snapshot: the prompts that wait, drawn or not.
  queueIds?: readonly string[];
  sends?: number;
  /// Another chat than the case's own.
  sessionId?: string;
};

/// A bottom stack as the pane draws it (bottomStack.css): the running tray with its header's
/// disclosure, a notice, the queue, and the composer's card.
function makeStack(parts: Parts) {
  const dock = doc.createElement("div");
  dock.className = "acpmux-dock";
  const part = (className: string, height: number, tag = "div") => {
    const node = doc.createElement(tag);
    node.className = className;
    node.dataset.height = String(height);
    return node;
  };
  const tray = part("acpmux-running-tray", parts.tray ?? 0);
  const header = doc.createElement("button");
  header.setAttribute("aria-expanded", "false");
  header.dataset.height = "0";
  tray.append(header);
  const notice = part("acpmux-host-line", parts.notice ?? 0);
  // The queue is as tall as what it holds: a filler of the case's height, and each queued prompt's card.
  const queue = doc.createElement("div");
  queue.className = "acpmux-composer-queue";
  const filler = part("", parts.queue ?? 0);
  queue.append(filler);
  const composer = doc.createElement("form");
  composer.className = "acpmux-composer";
  const card = part("acpmux-composer-box", parts.card ?? 88);
  // The prompt field in the card: the card is the field and 48 px around it.
  const field = part("acpmux-md-field", (parts.card ?? 88) - 48);
  card.append(field);
  composer.append(queue, card);
  // An ask over the composer (a permission card, a question).
  const asks = part("acpmux-asks-stack", parts.ask ?? 0);
  dock.append(tray, asks, composer);
  if (parts.notice) dock.insertBefore(notice, composer);
  doc.body.append(dock);
  /// The stack's observers hear of its size, as in the round of the frame a browser lays it out in.
  const hear = () => {
    for (const callback of observers.get(dock) ?? [])
      callback([{ target: dock, contentRect: { height: partHeight(dock) } }]);
  };
  /// The stack resized: its observers hear it.
  const resized = () => act(async () => hear());
  return {
    dock,
    header,
    field,
    hear,
    /// The card and its field draw `height` px high, with no observer told yet.
    draw: (height: number) => {
      card.dataset.height = String(height);
      field.dataset.height = String(height - 48);
    },
    height: () => partHeight(dock),
    /// Sets the parts' heights, as the stack changes on its own.
    set: async (next: Parts) => {
      if (next.tray !== undefined) tray.dataset.height = String(next.tray);
      if (next.queue !== undefined) filler.dataset.height = String(next.queue);
      if (next.card !== undefined) {
        card.dataset.height = String(next.card);
        field.dataset.height = String(next.card - 48);
      }
      if (next.ask !== undefined) asks.dataset.height = String(next.ask);
      if (next.notice !== undefined) {
        notice.dataset.height = String(next.notice);
        if (next.notice > 0) dock.insertBefore(notice, composer);
        else notice.remove();
      }
      await resized();
    },
    /// Prompt `id` waits in the queue: its card is drawn, `height` px high.
    queue: async (id: string, height: number) => {
      const card = part("acpmux-queued", height);
      card.dataset.promptId = id;
      queue.append(card);
      await resized();
    },
    /// Prompt `id`'s card leaves the queue.
    unqueue: async (id: string) => {
      queue.querySelector(`[data-prompt-id="${id}"]`)?.remove();
      await resized();
    },
    /// The queue as drawn from now, with no observer told: a card for each of `cards` (`height` px
    /// high), the prompts its fold hides (ComposerQueue `data-folded-ids`), and its filler's height.
    drawQueue: (cards: readonly string[], height: number, folded: readonly string[] = [], fill = 0) => {
      for (const card of queue.querySelectorAll(".acpmux-queued")) card.remove();
      for (const id of cards) {
        const card = part("acpmux-queued", height);
        card.dataset.promptId = id;
        queue.append(card);
      }
      if (folded.length > 0) queue.dataset.foldedIds = folded.join(" ");
      else delete queue.dataset.foldedIds;
      filler.dataset.height = String(fill);
    },
  };
}

type Play = {
  from: string | undefined;
  to: string | undefined;
  duration: unknown;
  easing: unknown;
  composite: unknown;
  startTime: number | null;
};
/// The motions the thread plays from now: jsdom plays none, so each is noted where a list starts it,
/// with its first and last `translate`. A motion a list scrubs itself (paused, filled) counts the same.
function playsOnThread() {
  const list: Play[] = [];
  /// What a list did to the thread's motions after it started them.
  const calls: string[] = [];
  const noted = new Map<object, Play>();
  (proto as unknown as { animate: unknown }).animate = function (
    this: HTMLElement,
    keyframes: { translate?: string }[],
    options: { duration?: unknown; easing?: unknown; composite?: unknown },
  ) {
    const play: Play = {
      from: keyframes[0]?.translate,
      to: keyframes.at(-1)?.translate,
      duration: options.duration,
      easing: options.easing,
      composite: options.composite,
      startTime: null,
    };
    const onThread = this.classList.contains("acpmux-thread");
    const call = (name: string) => void (onThread && calls.push(name));
    const animation = {
      get currentTime() {
        return 30;
      },
      set currentTime(value: number) {
        call(`at ${value}`);
      },
      playState: "running",
      finished: Promise.resolve(),
      effect: { getComputedTiming: () => ({ progress: 0 }) },
      get startTime() {
        return play.startTime;
      },
      set startTime(value: number | null) {
        play.startTime = value;
      },
      cancel: () => call("cancel"),
      pause: () => call("pause"),
      play: () => call("play"),
      finish() {},
      addEventListener() {},
      removeEventListener() {},
    };
    noted.set(animation, play);
    if (onThread) list.push(play);
    return animation;
  };
  return { list, calls, stop: () => void delete (proto as unknown as { animate?: unknown }).animate };
}
/// The prompt field's growth motion starts (composer/fieldGrowth.ts): it draws from the height it shows
/// to `to` px, and tells what moves with it.
function fieldGrows(field: HTMLElement, to: number, finished?: Promise<void>) {
  const animation = { startTime: 1234, playState: finished ? "running" : "finished", finished };
  const detail = { from: Number(field.dataset.height), to, easing: "ease-out", duration: 60, animation };
  (field as unknown as { getAnimations: () => unknown[] }).getAnimations = () => [detail.animation];
  field.dispatchEvent(new dom.window.CustomEvent(FIELD_GROWTH_EVENT, { bubbles: true, detail }));
  return detail;
}
/// The field's motion ended.
const fieldRests = (field: HTMLElement) =>
  void ((field as unknown as { getAnimations: () => Animation[] }).getAnimations = () => []);

describe("growth that needs the room rendered", () => {
  function watch(follows = true, floor = 0) {
    const stack = makeStack({ card: 88 });
    const view = doc.createElement("div");
    view.className = "acpmux-scroll";
    const spacer = doc.createElement("div");
    spacer.className = "acpmux-spacer";
    spacer.style.height = follows ? "600px" : "2000px";
    const thread = doc.createElement("div");
    thread.className = "acpmux-thread";
    spacer.append(thread);
    view.append(spacer);
    doc.body.append(view);
    if (!follows) offsets.set(view, 400);
    const measured: number[] = [];
    const motion = watchDockMotion(stack.dock, view, (left) => measured.push(left), {
      follows: () => follows,
      floor: () => floor,
      moveBy: () => 0,
    });
    return {
      stack,
      view,
      motion,
      measured,
      stop() {
        motion.stop();
        view.remove();
        stack.dock.remove();
      },
    };
  }

  for (const follows of [true, false]) {
    test(`${follows ? "a short followed chat" : "a scrolled-up chat"} renders after the growth observer yields`, async () => {
      const chat = watch(follows);
      try {
        fieldGrows(chat.stack.field, 62);
        chat.motion.resized();
        expect(chat.measured).toEqual([]);
        await nextFrame();
        expect(chat.measured).toEqual([22]);
      } finally {
        chat.stop();
      }
    });
  }

  const idleRoom = async () => {
    await Promise.resolve();
    await new Promise<void>((resolve) => pageLanes().idle("test:stationary-room", () => resolve()));
  };

  for (const condition of ["near the end", "inside the sent turn's floor"]) {
    test(`a scrolled-up chat ${condition} measures on the next frame`, async () => {
      const nearEnd = condition === "near the end";
      const chat = watch(false, nearEnd ? 0 : 64);
      const animation = Promise.withResolvers<void>();
      try {
        if (nearEnd) offsets.set(chat.view, chat.view.scrollHeight - VIEW - 12);
        fieldGrows(chat.stack.field, 62, animation.promise);
        expect(chat.measured).toEqual([]);
        await nextFrame();
        expect(chat.measured).toEqual([22]);
      } finally {
        animation.resolve();
        chat.stop();
      }
    });
  }

  test("stationary rows wait through a retarget and measure only the landed field", async () => {
    const chat = watch(false);
    const first = Promise.withResolvers<void>();
    const last = Promise.withResolvers<void>();
    try {
      fieldGrows(chat.stack.field, 62, first.promise);
      chat.motion.resized();
      await nextFrame();
      await nextFrame();
      expect(chat.measured).toEqual([]);
      fieldGrows(chat.stack.field, 84, last.promise);
      first.reject(new Error("retargeted"));
      await idleRoom();
      await nextFrame();
      expect(chat.measured).toEqual([]);
      chat.stack.field.dataset.height = "84";
      fieldRests(chat.stack.field);
      last.resolve();
      await idleRoom();
      expect(chat.measured).toEqual([0]);
    } finally {
      chat.stop();
    }
  });

  test("a same-height restart waits for the replacement, then cancellation takes the room once", async () => {
    const chat = watch(false);
    const first = Promise.withResolvers<void>();
    const replacement = Promise.withResolvers<void>();
    try {
      const detail = fieldGrows(chat.stack.field, 62, first.promise);
      await nextFrame();
      detail.animation = { ...detail.animation, finished: replacement.promise };
      first.reject(new Error("restarted"));
      await idleRoom();
      expect(chat.measured).toEqual([]);
      fieldRests(chat.stack.field);
      replacement.reject(new Error("cancelled"));
      await idleRoom();
      expect(chat.measured).toEqual([0]);
    } finally {
      chat.stop();
    }
  });

  for (const interruption of ["wheel up", "wheel down", "resize", "stop"]) {
    test(`stationary field growth interrupted by ${interruption} leaves no stale idle draw`, async () => {
      const chat = watch(false);
      const animation = Promise.withResolvers<void>();
      try {
        fieldGrows(chat.stack.field, 62, animation.promise);
        await nextFrame();
        expect(chat.measured).toEqual([]);
        if (interruption === "stop") chat.motion.stop();
        else if (interruption === "resize") chat.motion.settle();
        else {
          chat.view.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: interruption === "wheel up" ? -5 : 5 }));
        }
        const expected = interruption === "stop" ? [] : [22];
        expect(chat.measured).toEqual(expected);
        animation.resolve();
        await idleRoom();
        expect(chat.measured).toEqual(expected);
      } finally {
        chat.stop();
      }
    });
  }

  test("retargets in the observer and before the deferred frame using only the latest height", async () => {
    const chat = watch();
    try {
      fieldGrows(chat.stack.field, 62);
      fieldGrows(chat.stack.field, 84);
      fieldGrows(chat.stack.field, 106);
      expect(chat.measured).toEqual([]);
      await nextFrame();
      expect(chat.measured).toEqual([66]);
    } finally {
      chat.stop();
    }
  });

  test("a tray resize takes its room while the field waits for its frame", () => {
    const chat = watch();
    try {
      fieldGrows(chat.stack.field, 62);
      chat.stack.dock.querySelector<HTMLElement>(".acpmux-running-tray")!.dataset.height = "32";
      chat.motion.resized();
      expect(chat.measured).toEqual([22]);
    } finally {
      chat.stop();
    }
  });

  for (const beforeFrame of [true, false]) {
    test(`leaving the chat cancels ${beforeFrame ? "pending growth" : "pending resize replay"}`, async () => {
      const chat = watch();
      try {
        fieldGrows(chat.stack.field, 62);
        chat.motion.resized();
        if (!beforeFrame) await nextFrame();
        const expected = beforeFrame ? [] : [22];
        expect(chat.measured).toEqual(expected);
        chat.motion.stop();
        await nextFrame();
        await nextFrame();
        expect(chat.measured).toEqual(expected);
      } finally {
        chat.stop();
      }
    });
  }
});

for (const list of ["shipped", "anchored", "tanstack"] as const) {
  async function mount(name: string, parts: Parts, first: Props) {
    // Named both ways, so the case draws the list it says whichever one is the default.
    dom.window.location.hash =
      list === "tanstack"
        ? "#tanstackVirtual=1"
        : list === "anchored"
          ? "#tanstackVirtual=0&anchoredList=1"
          : "#tanstackVirtual=0&anchoredList=0";
    const stack = makeStack(parts);
    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);
    let props = first;
    const render = async (next: Partial<Props> = {}) => {
      props = { ...props, ...next };
      await act(async () =>
        root.render(
          <VirtualTranscript
            streams
            expanded={new Set()}
            onToggleActivity={() => {}}
            dock={stack.dock}
            {...props}
            sessionId={props.sessionId ?? `${list}-${name}`}
          />,
        ),
      );
    };
    await render();
    await mountedSettled(dom.window);
    expect(mountedTranscript(host), "mounted transcript implementation").toBe(
      list === "tanstack" ? "TanStackTranscript" : list === "anchored" ? "AnchoredList" : "TranscriptView",
    );
    const scroller = () => host.querySelector<HTMLElement>(".acpmux-scroll")!;
    const rowNodes = () => [...host.querySelectorAll<HTMLElement>(".acpmux-row")];
    return {
      stack,
      render,
      scroller,
      /// Where each mounted row is drawn in the view.
      tops: () => new Map(rowNodes().map((node) => [node.dataset.rowId!, node.getBoundingClientRect().top])),
      /// How far the last row's foot is from the stack's top: under 0 the stack lies over the foot.
      gap: () => VIEW - stack.height() - Math.max(...rowNodes().map((node) => node.getBoundingClientRect().bottom)),
      /// How far the content goes on under the view.
      under: () => scroller().scrollHeight - VIEW - scroller().scrollTop,
      /// The reader wheels the view by `delta` px.
      wheelBy: async (delta: number) => {
        const view = scroller();
        await act(async () => {
          view.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: delta, bubbles: true }));
          // The page moves its offset under the reader's wheel: no write to the scroller.
          offsets.set(view, clamped(view, view.scrollTop + delta));
          view.dispatchEvent(new dom.window.Event("scroll"));
        });
        releaseReaderScroll();
        await mountedSettled(dom.window);
      },
      /// Row `id` draws `height` px high from now, and its observers hear it: a reply that streams on.
      grow: async (id: string, height: number) => {
        const node = host.querySelector<HTMLElement>(`[data-row-id="${id}"]`)!;
        drawn.set(id, height);
        await act(async () => {
          for (const callback of observers.get(node) ?? []) callback([{ target: node, contentRect: { height } }]);
        });
      },
      jump: () => host.querySelector<HTMLButtonElement>(JUMP_LATEST)!,
      unmount: async () => {
        await act(async () => root.unmount());
        releaseReaderScroll();
        host.remove();
        stack.dock.remove();
        drawn.clear();
      },
    };
  }
  /// Rows in view at both reads that moved between them, with how far.
  const moved = (before: Map<string, number>, after: Map<string, number>) => {
    const out: string[] = [];
    for (const [id, top] of after) {
      const was = before.get(id);
      if (was !== undefined && Math.abs(top - was) > 0.5) out.push(`${id} ${Math.round(top - was)}px`);
    }
    return out;
  };

  describe(`the ${list} list`, () => {
    test("growth and observer catch-up do no transcript work until the next frame, using the latest target", async () => {
      const chat = await mount("field-frame", { card: 88 }, { rows: history });
      const plays = playsOnThread();
      const field = chat.stack.field;
      const bounds = field.getBoundingClientRect;
      let reads = 0;
      field.getBoundingClientRect = function () {
        reads++;
        return bounds.call(this);
      };
      try {
        await act(async () => {
          fieldGrows(field, 62);
          fieldGrows(field, 84);
          chat.stack.hear();
          expect(reads).toBe(0);
          expect(plays.list).toEqual([]);
          // The field's animation advances before the deferred callback. Its original start still
          // defines the rows' whole motion; the shared startTime advances both curves together.
          chat.stack.draw(100);
          await nextFrame();
        });
        expect(plays.list.map((play) => [play.from, play.to])).toEqual([["0 0px", "0 -44px"]]);
      } finally {
        field.getBoundingClientRect = bounds;
        plays.stop();
        await chat.unmount();
      }
    });

    test("the prompt field grows a line: the room takes its end height once, and the rows go home on the field's curve", async () => {
      const chat = await mount("field-grows", { card: 88 }, { rows: history });
      const plays = playsOnThread();
      try {
        const rest = chat.gap();
        const before = chat.tops();
        // The edit: the field's motion starts from the height it showed (40 px), and says where it lands.
        await act(async () => {
          fieldGrows(chat.stack.field, 62);
          await nextFrame();
        });
        // Either list, a view that follows and overflows: the key's frame renders nothing (chat-render-pipeline.md
        // stage 7). The rows ride the field's curve up by its growth on `translate`, held there.
        expect(moved(before, chat.tops())).toEqual([]);
        expect(plays.list).toEqual([
          { from: "0 0px", to: "0 -22px", duration: 60, easing: "ease-out", composite: "add", startTime: 1234 },
        ]);
        // A frame of the motion: the field draws taller, and nothing is placed.
        await chat.stack.set({ card: 100 });
        expect(moved(before, chat.tops())).toEqual([]);
        // It lands: the room takes the end height once, where the rise drew the rows.
        fieldRests(chat.stack.field);
        await chat.stack.set({ card: 110 });
        // The landing was heard during the guarded observer turn. It is replayed next frame,
        // then the room is adopted in the idle lane, after the growth's frame has painted.
        await act(async () => {
          await nextFrame();
          await new Promise<void>((resolve) => pageLanes().idle("test:growth-room-settled", () => resolve()));
        });
        expect(new Set(moved(before, chat.tops()).map((line) => line.split(" ")[1]))).toEqual(new Set(["-22px"]));
        expect(chat.gap()).toBeCloseTo(rest, 0);
      } finally {
        plays.stop();
        await chat.unmount();
      }
    });

    test("the stack's observer hears of a new line before the field's motion starts: no row moves until it does", async () => {
      const chat = await mount("field-observer-first", { card: 88 }, { rows: history });
      const plays = playsOnThread();
      const field = chat.stack.field;
      try {
        const before = chat.tops();
        let early: string[] = ["not read"];
        await act(async () => {
          // The edit laid the field out at its text's height; its growth starts in its own observer,
          // which this round tells after the stack's.
          markGrowthPending(field, true);
          chat.stack.draw(110);
          chat.stack.hear();
          early = moved(before, chat.tops());
          // The field's observer, in the same round: its motion starts from the height it showed.
          markGrowthPending(field, false);
          chat.stack.draw(88);
          fieldGrows(field, 62);
          await nextFrame();
        });
        // Taken at the text's height, the rows led the field by the line for a frame.
        expect(early).toEqual([]);
        // The rows ride the field up on `translate`; the room waits for it to land.
        expect(moved(before, chat.tops())).toEqual([]);
        expect(plays.list.map((play) => [play.from, play.to])).toEqual([["0 0px", "0 -22px"]]);
      } finally {
        markGrowthPending(field, false);
        plays.stop();
        await chat.unmount();
      }
    });

    // The synthetic layout below models the two original engines. TanStack shares the growth
    // contract above; its full scroll geometry is exercised in the real-browser fixtures.
    if (list === "tanstack") return;

    test("at rest the last row's foot is the rest gap over the stack", async () => {
      const chat = await mount("rest", { tray: 32 }, { rows: history });
      try {
        expect(offBy(chat.gap(), REST)).toBeLessThan(1);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("a running chat opens with the rest gap over the stack, and nothing moves once the view is still", async () => {
      const chat = await mount("rest-running", { tray: 32 }, { rows: history, working: true });
      try {
        const before = chat.tops();
        expect(offBy(chat.gap(), REST)).toBeLessThan(1);
        await quiet();
        expect(moved(before, chat.tops())).toEqual([]);
        expect(offBy(chat.gap(), REST)).toBeLessThan(1);
      } finally {
        await chat.unmount();
      }
    });

    test("a tray line that leaves on its own while the turn runs moves no row, and the next line comes back into its room", async () => {
      const chat = await mount("tray-line", { tray: 64 }, { rows: history, working: true });
      try {
        const rest = chat.gap();
        const before = chat.tops();
        // A background command ends: its line leaves the tray.
        await chat.stack.set({ tray: 32 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest + 32, 0);
        // The next one runs: its line takes the room the last one left.
        await chat.stack.set({ tray: 64 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest, 0);
        // It ends too, and nothing follows: once the view is still the rows rest over the stack again.
        await chat.stack.set({ tray: 32 });
        expect(moved(before, chat.tops())).toEqual([]);
        await quiet();
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    // The crown hat's entrance (subagents/crownHat.css `acpmux-crown-settle-in`): its box reaches its
    // corner radius down behind the composer, under a margin of that much, until the entrance ends
    // (test/agent-chat-hat-no-jump-browser.test.ts "thinking while it builds": the rows went up 16 px
    // as the entrance ended, and came down 16 px once the view was still).
    test("a tray whose entrance ends, its box shorter by what lay behind the composer, moves no row", async () => {
      const chat = await mount("tray-crown", { tray: 37 }, { rows: history, working: true });
      const tray = chat.stack.dock.querySelector<HTMLElement>(".acpmux-running-tray")!;
      try {
        const rest = chat.gap();
        // Entering: the same 37 px of the stack, with 16 px more of its box behind the composer.
        chat.stack.dock.dataset.height = String(chat.stack.height());
        tray.style.marginBottom = "-16px";
        await chat.stack.set({ tray: 53 });
        const before = chat.tops();
        expect(offBy(chat.gap(), rest)).toBeLessThan(1);
        // The entrance ends.
        tray.style.marginBottom = "";
        await chat.stack.set({ tray: 37 });
        expect(moved(before, chat.tops())).toEqual([]);
        await quiet();
        expect(moved(before, chat.tops())).toEqual([]);
        expect(offBy(chat.gap(), rest)).toBeLessThan(1);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("rows that grow fill the room a tray line left", async () => {
      const chat = await mount("tray-fill", { tray: 64 }, { rows: history, working: true });
      try {
        const rest = chat.gap();
        const before = chat.tops();
        await chat.stack.set({ tray: 14 });
        expect(chat.gap()).toBeCloseTo(rest + 50, 0);
        // The reply's last row grows by as much: it fills the room, and no row moves.
        await chat.grow("h39", ROW + 50);
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("with no turn running, a tray that shrinks brings the rows down at once", async () => {
      const chat = await mount("tray-idle", { tray: 64 }, { rows: history });
      try {
        const rest = chat.gap();
        await chat.stack.set({ tray: 32 });
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("a tray that grows on its own takes its room at once", async () => {
      const chat = await mount("tray-grows", { tray: 32 }, { rows: history, working: true });
      try {
        const rest = chat.gap();
        await chat.stack.set({ tray: 64 });
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("what the reader opens in the tray lies over the rows' foot; rows that grow take it into the room", async () => {
      const chat = await mount("tray-open", { tray: 32 }, { rows: history, working: true });
      try {
        const rest = chat.gap();
        const before = chat.tops();
        await act(async () => chat.stack.header.click());
        await chat.stack.set({ tray: 152 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest - 120, 0);
        expect(chat.under()).toBe(0);
        // The reply goes on: the rows move anyway, and rest over the opened tray.
        await chat.grow("h39", ROW + 10);
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("under the running turn's live line the opened tray covers half the rest gap at most", async () => {
      const chat = await mount("tray-live", { tray: 32 }, { rows: [...history, liveLine()], working: true });
      try {
        const rest = chat.gap();
        await act(async () => chat.stack.header.click());
        await chat.stack.set({ tray: 152 });
        expect(chat.gap()).toBeCloseTo(rest - REST / 2, 0);
      } finally {
        await chat.unmount();
      }
    });

    test("the wheel past the end takes the opened tray into the room: the rows under it are a scroll away", async () => {
      const chat = await mount("tray-wheel", { tray: 32 }, { rows: history, working: true });
      try {
        const rest = chat.gap();
        const before = chat.tops();
        await act(async () => chat.stack.header.click());
        await chat.stack.set({ tray: 152 });
        expect(chat.under()).toBe(0);
        await chat.wheelBy(40);
        // The wheel went into the room the tray took: the rows rose by its step, with 80 px to go.
        expect(moved(before, chat.tops()).every((each) => each.endsWith(" -40px"))).toBe(true);
        expect(chat.under()).toBe(80);
        await chat.wheelBy(200);
        expect(chat.under()).toBe(0);
        expect(chat.gap()).toBeCloseTo(rest, 0);
      } finally {
        await chat.unmount();
      }
    });

    test("a notice that comes lies over the rest gap and moves no row; gone again, nothing moved", async () => {
      const chat = await mount("notice", { tray: 32 }, { rows: history });
      try {
        const rest = chat.gap();
        const before = chat.tops();
        await chat.stack.set({ notice: 24 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest - 24, 0);
        await chat.stack.set({ notice: 0 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("a chat that opens with a notice in its stack draws the notice over the rest gap", async () => {
      const chat = await mount("notice-open", { notice: 24 }, { rows: history });
      try {
        expect(offBy(chat.gap(), REST - 24)).toBeLessThan(1);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("Jump to latest gives a notice its room; when it goes its room stays until the view is still", async () => {
      const chat = await mount("notice-jump", {}, { rows: history, jumpButton: true });
      try {
        const rest = chat.gap();
        await chat.wheelBy(-900);
        await chat.stack.set({ notice: 80 });
        await act(async () => chat.jump().click());
        await mountedSettled(dom.window);
        expect(chat.under()).toBe(0);
        expect(chat.gap()).toBeCloseTo(rest, 0);
        const before = chat.tops();
        await chat.stack.set({ notice: 0 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest + 80, 0);
        await quiet();
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("scrolled up a little, a tray that shrinks moves no row", async () => {
      const chat = await mount("tray-up", { tray: 64 }, { rows: history });
      try {
        await chat.wheelBy(-30);
        const before = chat.tops();
        // Less room under the rows would end the content over the view's foot, and bring the rows down.
        await chat.stack.set({ tray: 14 });
        expect(moved(before, chat.tops())).toEqual([]);
      } finally {
        await chat.unmount();
      }
    });

    test("a queued prompt's card that leaves as the prompt is sent moves no row; its row then comes into the room", async () => {
      const chat = await mount("queue-sent", {}, { rows: history });
      try {
        await chat.stack.queue("q1", 34);
        const rest = chat.gap();
        const before = chat.tops();
        await chat.stack.unqueue("q1");
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest + 34, 0);
        // The prompt's row lands: it takes the room first, so the rows go up by the rest only, never down.
        await chat.render({ rows: [...history, row("q1", "user", { text: "Then check the release notes." })] });
        const rose = [...chat.tops()].flatMap(([id, top]) => (before.has(id) ? [top - before.get(id)!] : []));
        expect(rose.filter((by) => by > 0.5)).toEqual([]);
        expect(Math.min(...rose)).toBeGreaterThan(-ROW);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("a card that left with no row to come gives its room back once the view is still", async () => {
      const chat = await mount("queue-none", {}, { rows: history });
      try {
        await chat.stack.queue("q1", 34);
        const rest = chat.gap();
        await chat.stack.unqueue("q1");
        expect(chat.gap()).toBeCloseTo(rest + 34, 0);
        // fixed-wait: past the wait for the prompt's row, 1000 ms on both lists (FLOOR_HOLD_MS, listStackRoom.ts SENT_ROOM_MS).
        await act(async () => new Promise((resolve) => setTimeout(resolve, 1250)));
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    // https://github.com/manaflow-ai/cmux/pull/24182, agent-pane-queue-scroll-bottom "run elsewhere":
    // a queue change that changes no size runs no size observer.
    test("a prompt the queue's fold hides, run by another client, keeps no room when the stack shrinks next", async () => {
      const chat = await mount("queue-folded-run", { card: 110 }, { rows: history, working: true });
      try {
        chat.stack.drawQueue(["q1"], 34, ["q2"]);
        await act(async () => chat.stack.hear());
        await chat.render({ queueIds: ["q1", "q2"] });
        const rest = chat.gap();
        // Another client runs q2: the fold hides one prompt less, and the stack is as tall as it was.
        chat.stack.drawQueue(["q1"], 34);
        await chat.render({ queueIds: ["q1"] });
        // The frames of that change pass: a size change later is not that prompt's card leaving.
        await mountedSettled(dom.window);
        expect(chat.gap()).toBeCloseTo(rest, 0);
        // A line of the draft deleted: the stack shrinks, and no card left it.
        await chat.stack.set({ card: 88 });
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("a card in an opened queue of capped height, run by another client, keeps no room when the queue closes", async () => {
      const chat = await mount("queue-capped-run", {}, { rows: history, working: true });
      try {
        chat.stack.drawQueue(["q1", "q2"], 34);
        await act(async () => chat.stack.hear());
        await chat.render({ queueIds: ["q1", "q2"] });
        const rest = chat.gap();
        // Another client runs q2: its card leaves, and the list keeps its capped height.
        chat.stack.drawQueue(["q1"], 34, [], 34);
        await chat.render({ queueIds: ["q1"] });
        // The frames of that change pass: a size change later is not that prompt's card leaving.
        await mountedSettled(dom.window);
        expect(chat.gap()).toBeCloseTo(rest, 0);
        // The queue closes to its one card.
        await chat.stack.set({ queue: 0 });
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("in a chat switched to, the last chat's queue keeps no room, and neither does a prompt withdrawn there", async () => {
      const chat = await mount("queue-switch", {}, { rows: history, working: true });
      try {
        chat.stack.drawQueue(["q1", "q2"], 34);
        await act(async () => chat.stack.hear());
        await chat.render({ queueIds: ["q1", "q2"] });
        const rest = chat.gap();
        // The other chat, idle, with one queued prompt: the pane draws its stack in the commit that
        // draws its rows, and the stack's observer hears of the size after.
        const other = history.map((each) => ({ ...each, id: `o-${each.id}` }));
        chat.stack.drawQueue(["b1"], 34);
        await chat.render({ rows: other, working: false, queueIds: ["b1"], sessionId: `${list}-queue-switch-other` });
        await act(async () => chat.stack.hear());
        await mountedSettled(dom.window);
        expect(offBy(chat.gap(), rest)).toBeLessThan(1);
        expect(chat.under()).toBe(0);
        // Its prompt withdrawn: acpmux's record, then the queue without it.
        await chat.render({ queueWithdrawn: ["b1"] });
        chat.stack.drawQueue([], 34);
        await chat.render({ queueIds: [] });
        await act(async () => chat.stack.hear());
        expect(offBy(chat.gap(), rest)).toBeLessThan(1);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    // agent-pane-stream-jitter "queue first": acpmux's queue update can come before its
    // `queue_removed` record. The card left as one whose prompt is on its way.
    test("a card that left before its prompt was withdrawn: the rows come down when the record comes", async () => {
      const chat = await mount("queue-withdrawn-late", {}, { rows: history });
      try {
        await chat.stack.queue("q1", 34);
        const rest = chat.gap();
        await chat.stack.unqueue("q1");
        expect(chat.gap()).toBeCloseTo(rest + 34, 0);
        await chat.render({ queueWithdrawn: ["q1"] });
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    // agent-pane-stream-jitter "deleted while the turn runs a tool": nothing streams to fill the room.
    test("a prompt withdrawn while the turn runs a tool: its card's room goes within the short wait", async () => {
      const chat = await mount("queue-withdrawn-running", {}, { rows: history, working: true });
      try {
        await chat.stack.queue("q1", 34);
        const rest = chat.gap();
        const before = chat.tops();
        await chat.render({ queueWithdrawn: ["q1"] });
        await chat.stack.unqueue("q1");
        // Kept for the reply that may stream into it: no row moves with the card.
        expect(moved(before, chat.tops())).toEqual([]);
        // fixed-wait: past the wait for a withdrawn prompt's room (WITHDRAWN_HOLD_MS, listStackRoom.ts WITHDRAWN_ROOM_MS: 250 ms), well short of a sent prompt's 1000 ms.
        await act(async () => new Promise((resolve) => setTimeout(resolve, 450)));
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("a withdrawn prompt's card leaves and the rows come down at once", async () => {
      const chat = await mount("queue-withdrawn", {}, { rows: history });
      try {
        await chat.stack.queue("q1", 34);
        const rest = chat.gap();
        await chat.render({ queueWithdrawn: ["q1"] });
        await chat.stack.unqueue("q1");
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("the room the saved copy's stack took stays until the stack has acpmux's state", async () => {
      // The copy drew a queued prompt over the composer; the live stack's first frame has no queue.
      const copy = doc.createElement(SNAPSHOT_HOST_TAG);
      const drawn = copy.attachShadow({ mode: "open" });
      drawn.innerHTML = `<div class="acpmux-scroll"></div><div class="acpmux-dock"><div data-height="34"></div><div data-height="88"></div></div>`;
      doc.body.append(copy);
      (dom.window as unknown as Record<string, unknown>)[SNAPSHOT_SHOWN_GLOBAL] = { at: 1 };
      const chat = await mount("copy", { card: 88 }, { rows: history, dockPending: true });
      try {
        // The rows rest where the copy drew them: the rest gap over a stack 34 px taller.
        expect(offBy(chat.gap(), REST + 34)).toBeLessThan(1);
        expect(chat.under()).toBe(0);
        const before = chat.tops();
        // acpmux's list comes with the queue, and the copy gives way to the live page.
        await chat.stack.set({ queue: 34 });
        await chat.render({ dockPending: false });
        expect(moved(before, chat.tops())).toEqual([]);
        delete (dom.window as unknown as Record<string, unknown>)[SNAPSHOT_SHOWN_GLOBAL];
        copy.remove();
        await mountedSettled(dom.window);
        expect(moved(before, chat.tops())).toEqual([]);
        expect(offBy(chat.gap(), REST)).toBeLessThan(1);
        // The queued prompt is sent later: no room of the copy's is left to hold the rows up.
        await chat.stack.set({ queue: 0 });
        expect(offBy(chat.gap(), REST)).toBeLessThan(1);
      } finally {
        delete (dom.window as unknown as Record<string, unknown>)[SNAPSHOT_SHOWN_GLOBAL];
        copy.remove();
        await chat.unmount();
      }
    });

    test("a send clears a tall composer card: its lines stay under the rows, and the prompt's row moves them once", async () => {
      const chat = await mount("send-cleared", { card: 201 }, { rows: history, sends: 0 });
      try {
        const rest = chat.gap();
        const before = chat.tops();
        await chat.render({ sends: 1 });
        // The card clears in a pass of its own, before the prompt's row comes.
        await chat.stack.set({ card: 88 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest + 113, 0);
        // No wait gives the lines back: the prompt's row does.
        await quiet();
        expect(moved(before, chat.tops())).toEqual([]);
        drawn.set("sent", 170);
        await chat.render({ rows: [...history, row("sent", "user", { text: "Six lines of a prompt." })] });
        const rose = [...chat.tops()].flatMap(([id, top]) => (before.has(id) ? [top - before.get(id)!] : []));
        // One move, up, by the row less the lines: never down.
        expect(rose.filter((by) => by > 0.5)).toEqual([]);
        expect(new Set(rose.map((by) => Math.round(by))).size).toBe(1);
        expect(Math.min(...rose)).toBeGreaterThan(-170);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("the prompt's row first, the cleared card after: no row comes down, and the reply fills the room", async () => {
      const chat = await mount("send-row-first", { card: 201 }, { rows: history, sends: 0 });
      try {
        const rows = [...history, row("sent", "user", { text: "Six lines of a prompt." })];
        await chat.render({ sends: 1, rows });
        const before = chat.tops();
        await chat.stack.set({ card: 88 });
        expect(moved(before, chat.tops())).toEqual([]);
        // The reply's first row comes into the room the lines left.
        await chat.render({ rows: [...rows, row("reply", "assistant", { text: "On it." })] });
        const after = chat.tops();
        expect(moved(before, after).filter((line) => !line.includes(" -"))).toEqual([]);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("a composer card that shrinks with no send brings the rows down at once", async () => {
      const chat = await mount("card-shrinks", { card: 201 }, { rows: history });
      try {
        const rest = chat.gap();
        await chat.stack.set({ card: 88 });
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("scrolled up, a composer that grows or shrinks a line moves no row and no scrollbar", async () => {
      const chat = await mount("up-composer", { card: 110 }, { rows: history });
      try {
        await chat.wheelBy(-600);
        const before = chat.tops();
        const place = () => [chat.scroller().scrollTop, chat.scroller().scrollHeight];
        const was = place();
        for (const card of [132, 154, 110, 88]) {
          await chat.stack.set({ card });
          expect(moved(before, chat.tops())).toEqual([]);
          expect(place()).toEqual(was);
        }
      } finally {
        await chat.unmount();
      }
    });

    test("scrolled up near the end, a composer that shrinks does not bring the view down", async () => {
      const chat = await mount("up-near-end", { card: 201 }, { rows: history });
      try {
        await chat.wheelBy(-30);
        const before = chat.tops();
        const top = chat.scroller().scrollTop;
        // Less room under the rows would end the content over the view's foot: the offset would be clamped.
        await chat.stack.set({ card: 88 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.scroller().scrollTop).toBe(top);
      } finally {
        await chat.unmount();
      }
    });

    test("back at the end, the room a shrunken composer left stays until rows grow into it", async () => {
      const chat = await mount("up-and-back", { card: 201 }, { rows: history, working: true });
      try {
        const rest = chat.gap();
        await chat.wheelBy(-300);
        await chat.stack.set({ card: 88 });
        await chat.wheelBy(300);
        expect(chat.under()).toBe(0);
        expect(chat.gap()).toBeCloseTo(rest + 113, 0);
        const before = chat.tops();
        // The still view's timer leaves it: the reader came back to it.
        await quiet();
        expect(moved(before, chat.tops())).toEqual([]);
        // The reply grows into it: no row over it moves.
        await chat.grow("h39", ROW + 40);
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest + 73, 0);
      } finally {
        await chat.unmount();
      }
    });

    test("back at the end over a composer that grew meanwhile, the last row rests over it", async () => {
      const chat = await mount("up-and-back-grown", { card: 88 }, { rows: history });
      try {
        const rest = chat.gap();
        await chat.wheelBy(-300);
        await chat.stack.set({ card: 154 });
        await chat.wheelBy(300);
        // The end is further down now: the reader's next scroll, or Jump to latest, reaches it.
        await chat.wheelBy(200);
        expect(chat.under()).toBe(0);
        expect(chat.gap()).toBeCloseTo(rest, 0);
      } finally {
        await chat.unmount();
      }
    });

    test("an ask that comes over the composer: the room takes it at once, and the rows glide home on the fold's clock", async () => {
      const chat = await mount("ask", { card: 88 }, { rows: history });
      const plays = playsOnThread();
      // The glide plays only with motion on.
      delete doc.documentElement.dataset.agentMotion;
      try {
        const rest = chat.gap();
        const before = chat.tops();
        const thread = chat.scroller().querySelector<HTMLElement>(".acpmux-thread")!;
        const glide = {
          duration: foldMs(thread),
          easing: foldMotion.easing(thread),
          composite: "add",
          startTime: null,
        };
        expect(glide.duration).toBeGreaterThan(0);
        await chat.stack.set({ ask: 60 });
        const placed = chat.tops();
        expect(new Set(moved(before, placed).map((line) => line.split(" ")[1]))).toEqual(new Set(["-60px"]));
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(plays.list).toEqual([{ from: "0 60px", to: "0 0", ...glide }]);
        // The running tray moves on a clock of its own: its line takes its room in the frame, with no glide.
        await chat.stack.set({ tray: 32 });
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(plays.list.length).toBe(1);
      } finally {
        doc.documentElement.dataset.agentMotion = "off";
        plays.stop();
        await chat.unmount();
      }
    });

    test("an ask that goes: the rows come down at once, and glide home from where they were drawn", async () => {
      const chat = await mount("ask-goes", { card: 88, ask: 60 }, { rows: history });
      const plays = playsOnThread();
      delete doc.documentElement.dataset.agentMotion;
      try {
        const rest = chat.gap();
        const before = chat.tops();
        const thread = chat.scroller().querySelector<HTMLElement>(".acpmux-thread")!;
        await chat.stack.set({ ask: 0 });
        expect(new Set(moved(before, chat.tops()).map((line) => line.split(" ")[1]))).toEqual(new Set(["60px"]));
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(plays.list).toEqual([
          {
            from: "0 -60px",
            to: "0 0",
            duration: foldMs(thread),
            easing: foldMotion.easing(thread),
            composite: "add",
            startTime: null,
          },
        ]);
      } finally {
        doc.documentElement.dataset.agentMotion = "off";
        plays.stop();
        await chat.unmount();
      }
    });

    // The shipped list holds the rise on its follow chase (VirtualTranscript `freezeGrowthRise`), a
    // mechanism of its own: test/agent-pane-composer-dock-motion.test.ts reads both in a browser.
    if (list === "anchored") {
      // The hold: the rise whose room waits for the field (listDockMotion.ts `deferred`) is paused as
      // drawn, at the time it showed at the wheel (a pause alone takes a frame later). Its room is not
      // taken in the wheel's frame, which would render the transcript there: it goes in under the held
      // rows once the field lands (`takeRoom`, `held.over`).
      const HELD = ["pause", "at 30"];
      test("the reader's wheel up holds the rows' rise with the field, and back at the latest row it plays on", async () => {
        const chat = await mount("rise-held", { card: 88 }, { rows: history });
        const plays = playsOnThread();
        try {
          await act(async () => {
            fieldGrows(chat.stack.field, 62);
            await nextFrame();
          });
          expect(plays.list.length).toBe(1);
          await chat.wheelBy(-600);
          expect(plays.calls).toEqual(HELD);
          // More of the same scroll holds it on.
          await chat.wheelBy(-100);
          expect(plays.calls).toEqual(HELD);
          await chat.wheelBy(4000);
          expect(chat.under()).toBe(0);
          expect(plays.calls).toEqual([...HELD, "play"]);
        } finally {
          plays.stop();
          await chat.unmount();
        }
      });

      test("a held rise stays where it is drawn when the field's growth ends", async () => {
        const chat = await mount("rise-held-rest", { card: 88 }, { rows: history });
        const plays = playsOnThread();
        try {
          await act(async () => {
            fieldGrows(chat.stack.field, 62);
            await nextFrame();
          });
          await chat.wheelBy(-600);
          const before = chat.tops();
          // The field lands, and the stack reports its height once more.
          fieldRests(chat.stack.field);
          await chat.stack.set({ card: 110 });
          expect(plays.calls).toEqual(HELD);
          expect(moved(before, chat.tops())).toEqual([]);
        } finally {
          plays.stop();
          await chat.unmount();
        }
      });

      test("a held rise goes once the reader's scroll is quiet up in the chat: it is not played on under them", async () => {
        const chat = await mount("rise-quiet", { card: 88 }, { rows: history });
        const plays = playsOnThread();
        try {
          await act(async () => {
            fieldGrows(chat.stack.field, 62);
            await nextFrame();
          });
          await chat.wheelBy(-600);
          const before = chat.tops();
          // fixed-wait: the quiet window itself (HELD_RISE_QUIET_MS) is the input under test.
          await act(async () => new Promise((resolve) => setTimeout(resolve, HELD_RISE_QUIET_MS + 100)));
          expect(plays.calls).toEqual([...HELD, "cancel"]);
          expect(moved(before, chat.tops())).toEqual([]);
        } finally {
          plays.stop();
          await chat.unmount();
        }
      });

      test("a deferred shrink while scrolled up does not bounce the rows", async () => {
        const chat = await mount("deferred-shrink", { card: 88 }, { rows: history });
        const plays = playsOnThread();
        try {
          await act(async () => {
            fieldGrows(chat.stack.field, 62);
            await nextFrame();
          });
          await chat.wheelBy(-600);
          const before = chat.tops();
          chat.stack.draw(66);
          fieldGrows(chat.stack.field, 18);
          await act(async () => {
            await nextFrame();
            await new Promise((resolve) => setTimeout(resolve, 0));
          });
          expect(moved(before, chat.tops())).toEqual([]);
          expect(plays.list.map((play) => [play.from, play.to])).toEqual([["0 0px", "0 -22px"]]);
        } finally {
          plays.stop();
          await chat.unmount();
        }
      });
    }

    test("scrolled up, a new line or an ask moves no row and plays nothing", async () => {
      const chat = await mount("up-motion", { card: 88 }, { rows: history });
      const plays = playsOnThread();
      delete doc.documentElement.dataset.agentMotion;
      try {
        await chat.wheelBy(-600);
        const before = chat.tops();
        const place = () => [chat.scroller().scrollTop, chat.scroller().scrollHeight];
        const was = place();
        await act(async () => {
          fieldGrows(chat.stack.field, 62);
          await nextFrame();
        });
        fieldRests(chat.stack.field);
        await chat.stack.set({ card: 110 });
        await chat.stack.set({ ask: 60 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(place()).toEqual(was);
        expect(plays.list).toEqual([]);
      } finally {
        doc.documentElement.dataset.agentMotion = "off";
        plays.stop();
        await chat.unmount();
      }
    });

    // A draft typed while the view follows, then sent. The shipped list draws the composer's growth as a
    // lift, and at the send its motion transaction holds the rows where they are drawn until the prompt's
    // row lands (motionTransaction.ts, `expect("send")`): a translate, which this page's boxes do not
    // show, so only the anchored list is read here. It keeps the lines as room, as for a draft that was
    // there when the view began to follow (the case above, on both lists).
    test.skipIf(list === "shipped")(
      "a draft typed at the latest row and sent: the cleared card's lines stay under the rows",
      async () => {
        const chat = await mount("typed-sent", { card: 88 }, { rows: history, sends: 0 });
        try {
          const rest = chat.gap();
          await chat.stack.set({ card: 201 });
          expect(chat.gap()).toBeCloseTo(rest, 0);
          const before = chat.tops();
          await chat.render({ sends: 1 });
          await chat.stack.set({ card: 88 });
          expect(moved(before, chat.tops())).toEqual([]);
          expect(chat.gap()).toBeCloseTo(rest + 113, 0);
          expect(chat.under()).toBe(0);
        } finally {
          await chat.unmount();
        }
      },
    );
  });
}
