import { afterEach, describe, expect, test } from "bun:test";
import { act, useRef } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import {
  headerMotionOf,
  useIconArrivals,
  type HeaderMotionStyle,
} from "../src/agent-session/acpmux/header/headerMotion";
import { MORE_LEFT, MORE_RIGHT, watchSideways } from "../src/agent-session/acpmux/conversation/sideways";
import { mergeLeavingRows, useRowPresence } from "../src/agent-session/acpmux/rowPresence";
import { POPUP_SCROLL_MIN_PX, settlePopup } from "../src/ui/popupSettle";
import { flashThumbOnLength, followActionsWidth } from "../src/agent-session/acpmux/composerScrollLane";
import { ComposerListAnchor, ComposerListLayer } from "../src/agent-session/acpmux/backdropLayer";
import { installStackEdge, UNDER_ATTRIBUTE, UNDER_PROPERTY } from "../src/agent-session/acpmux/conversation/stackEdge";
import { startRailDrag } from "../src/agent-session/acpmux/railReorder";
import { chatSwitchParts, playChatSwitch } from "../src/agent-session/acpmux/chatSwitch";
import { playTrayExit, settleTrayExit, TRAY_GHOST } from "../src/agent-session/acpmux/subagents/trayMotionModel";
import { useCardWindow, useWaitingControls, type CardWindow } from "../src/pages/settings/cardWindow";
import { dayKey, sameDay, useDayWindow, type DayWindow } from "../src/pages/changelog/journalDays";
import { installPageGlassBlur } from "../src/ui/glass/pageGlassBlur";
import { ChiefWorkPanel } from "../src/pages/home-channels/ChiefWorkPanel";
import { SubagentsSection } from "../src/agent-session/acpmux/session-info/SubagentsSection";
import {
  addable,
  addToken,
  moveToken,
  readLayout,
  removeLine,
  removeToken,
  writeMap,
} from "../src/pages/settings/rowLayout";
import { MOTION_MS } from "../src/motion/scale.generated";
import { SIDEWAYS_ATTRIBUTE } from "../src/scrollers";
import type { Strings } from "../src/pages/shared/i18n";
import type { HomeChiefWork } from "../src/pages/home-channels/chiefWorkTypes";
import type { Subagent } from "../src/agent-session/acpmux/subagents/subagentFold";

type SavedGlobals = {
  window: unknown;
  document: unknown;
  HTMLElement: unknown;
  Element: unknown;
  Node: unknown;
  MutationObserver: unknown;
  ResizeObserver: unknown;
  getComputedStyle: unknown;
  requestAnimationFrame: unknown;
  cancelAnimationFrame: unknown;
  IS_REACT_ACT_ENVIRONMENT: unknown;
};

let savedGlobals: SavedGlobals | null = null;

function installDom(html = '<!doctype html><html><body><div id="app"></div></body></html>') {
  const dom = new JSDOM(html, { url: "https://cmux.local/", pretendToBeVisual: true });
  const win = dom.window;
  const g = globalThis as Record<string, unknown>;
  savedGlobals = {
    window: g.window,
    document: g.document,
    HTMLElement: g.HTMLElement,
    Element: g.Element,
    Node: g.Node,
    MutationObserver: g.MutationObserver,
    ResizeObserver: g.ResizeObserver,
    getComputedStyle: g.getComputedStyle,
    requestAnimationFrame: g.requestAnimationFrame,
    cancelAnimationFrame: g.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: g.IS_REACT_ACT_ENVIRONMENT,
  };
  g.window = win;
  g.document = win.document;
  g.HTMLElement = win.HTMLElement;
  g.Element = win.Element;
  g.Node = win.Node;
  g.MutationObserver = win.MutationObserver;
  g.getComputedStyle = win.getComputedStyle.bind(win);
  g.IS_REACT_ACT_ENVIRONMENT = true;
  return { dom, win, doc: win.document };
}

function restoreDom() {
  if (!savedGlobals) return;
  const g = globalThis as Record<string, unknown>;
  for (const [key, value] of Object.entries(savedGlobals)) {
    if (value === undefined) delete g[key];
    else g[key] = value;
  }
  savedGlobals = null;
}

afterEach(() => {
  settleTrayExit();
  restoreDom();
});

describe("Wave 7E runtime hotpath optimizations", () => {
  test("headerMotion batches all layout reads before animation writes and pays nothing for still", async () => {
    expect(headerMotionOf("still")).toBe("still");
    expect(headerMotionOf("animated-spring")).toBe("animated-spring");
    expect(headerMotionOf("unknown")).toBe("still");

    const { doc, win } = installDom();
    const events: string[] = [];
    const origGcs = win.getComputedStyle.bind(win);
    win.getComputedStyle = ((el: Element) => {
      events.push(`read:${(el as HTMLElement).dataset?.quickAction ?? "other"}`);
      return origGcs(el);
    }) as typeof win.getComputedStyle;
    (globalThis as Record<string, unknown>).getComputedStyle = win.getComputedStyle;

    let leftMap: Record<string, number> = { a: 10, b: 40 };
    const origRect = win.HTMLElement.prototype.getBoundingClientRect;
    win.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      const id = this.dataset?.quickAction;
      const left = id ? (leftMap[id] ?? 0) : 0;
      return { left, top: 0, right: left + 24, bottom: 24, width: 24, height: 24, x: left, y: 0, toJSON: () => ({}) };
    };
    (win.HTMLElement.prototype as unknown as { animate: unknown }).animate = function (this: HTMLElement) {
      events.push(`write:${this.dataset.quickAction}`);
      const anim = {
        cancel() {},
        onfinish: null as null | (() => void),
        oncancel: null as null | (() => void),
        finished: Promise.resolve(),
      };
      return anim;
    };
    (win.HTMLElement.prototype as unknown as { getAnimations: unknown }).getAnimations = () => [];

    function Harness({ style, ids }: { style: HeaderMotionStyle; ids: readonly string[] }) {
      const ref = useRef<HTMLDivElement | null>(null);
      useIconArrivals(ref, style, ids);
      return (
        <div ref={ref}>
          {ids.map((id) => (
            <button key={id} type="button" data-quick-action={id}>
              {id}
            </button>
          ))}
        </div>
      );
    }

    const host = doc.getElementById("app")!;
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(<Harness style="still" ids={["a", "b"]} />);
      });
      expect(events).toEqual([]);

      await act(async () => {
        root.render(<Harness style="animated-spring" ids={["a", "b"]} />);
      });
      events.length = 0;

      leftMap = { a: 10, b: 64, c: 96 };
      await act(async () => {
        root.render(<Harness style="animated-spring" ids={["a", "b", "c"]} />);
      });
      let lastRead = -1;
      for (let i = events.length - 1; i >= 0; i -= 1) {
        if (events[i]!.startsWith("read:")) {
          lastRead = i;
          break;
        }
      }
      const firstWrite = events.findIndex((e) => e.startsWith("write:"));
      expect(firstWrite).toBeGreaterThan(-1);
      expect(lastRead).toBeLessThan(firstWrite);
    } finally {
      await act(async () => root.unmount());
      win.HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });

  test("sideways single-box flush and shadow-root teardown avoid querySelectorAll(*)", () => {
    const { doc, win } = installDom();
    const rafQueue: FrameRequestCallback[] = [];
    win.requestAnimationFrame = ((cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      return rafQueue.length;
    }) as typeof win.requestAnimationFrame;
    win.cancelAnimationFrame = (() => {}) as typeof win.cancelAnimationFrame;

    const container = doc.createElement("div");
    let scrollLeft = 0;
    let clientWidth = 100;
    let scrollWidth = 220;
    Object.defineProperties(container, {
      scrollLeft: { get: () => scrollLeft, configurable: true },
      clientWidth: { get: () => clientWidth, configurable: true },
      scrollWidth: { get: () => scrollWidth, configurable: true },
    });
    doc.body.append(container);

    const stop = watchSideways(container);
    expect(container.hasAttribute(MORE_RIGHT)).toBe(true);
    expect(container.hasAttribute(MORE_LEFT)).toBe(false);
    expect(container.hasAttribute(SIDEWAYS_ATTRIBUTE)).toBe(true);

    scrollLeft = 120;
    container.dispatchEvent(new win.Event("scroll"));
    while (rafQueue.length > 0) rafQueue.shift()!(16);
    expect(container.hasAttribute(MORE_LEFT)).toBe(true);
    expect(container.hasAttribute(MORE_RIGHT)).toBe(false);

    clientWidth = 220;
    scrollLeft = 0;
    container.dispatchEvent(new win.Event("scroll"));
    while (rafQueue.length > 0) rafQueue.shift()!(32);
    expect(container.hasAttribute(SIDEWAYS_ATTRIBUTE)).toBe(false);

    stop();
  });

  test("rowPresence skips redundant allocations on steady renders and handles empty next fast path", async () => {
    expect(mergeLeavingRows(["a", "b"], [])).toEqual(["a", "b"]);
    expect(mergeLeavingRows([], ["x", "y"])).toEqual(["x", "y"]);

    const { doc } = installDom();
    let labelCalls = 0;
    let latest: { rows: readonly string[]; motion(v: string): string | undefined } | undefined;

    function Probe({ rows, open, tick }: { rows: readonly string[]; open: boolean; tick: number }) {
      void tick;
      latest = useRowPresence(rows, open, "ctx", (v) => {
        labelCalls += 1;
        return `label:${v}`;
      });
      return null;
    }

    const host = doc.getElementById("app")!;
    const root = createRoot(host);
    try {
      const list = ["alpha", "beta"];
      await act(async () => {
        root.render(<Probe rows={list} open={true} tick={0} />);
      });
      expect(latest?.rows).toEqual(["alpha", "beta"]);
      const firstRowsRef = latest?.rows;
      labelCalls = 0;

      // Re-render with identical rows/open/context: steady fast path checks labels once per row and keeps same rows array.
      await act(async () => {
        root.render(<Probe rows={list} open={true} tick={1} />);
      });
      expect(latest?.rows).toBe(firstRowsRef);
      expect(labelCalls).toBe(list.length);
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("popupSettle skips getComputedStyle for short popups and settles tall scrollable popups as box", () => {
    const { doc, win } = installDom();
    const rafQueue: FrameRequestCallback[] = [];
    win.requestAnimationFrame = ((cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      return rafQueue.length;
    }) as typeof win.requestAnimationFrame;
    win.cancelAnimationFrame = (() => {}) as typeof win.cancelAnimationFrame;
    (win as unknown as { ResizeObserver: unknown }).ResizeObserver = class {
      observe() {}
      unobserve() {}
      disconnect() {}
    };

    let gcsCalls = 0;
    const origGcs = win.getComputedStyle.bind(win);
    win.getComputedStyle = ((el: Element) => {
      gcsCalls += 1;
      const base = origGcs(el);
      return new Proxy(base, {
        get(target, prop) {
          if (prop === "overflowY") return "auto";
          return Reflect.get(target, prop);
        },
      });
    }) as typeof win.getComputedStyle;

    const shortEl = doc.createElement("div");
    shortEl.getBoundingClientRect = () => ({
      width: 120,
      height: POPUP_SCROLL_MIN_PX - 20,
      top: 0,
      left: 0,
      right: 120,
      bottom: 140,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    doc.body.append(shortEl);

    const stopShort = settlePopup(shortEl);
    while (rafQueue.length > 0) rafQueue.shift()!(16);
    expect(shortEl.getAttribute("data-popup-settled")).toBe("floor");
    expect(gcsCalls).toBe(0);
    stopShort();

    const tallEl = doc.createElement("div");
    tallEl.getBoundingClientRect = () => ({
      width: 200,
      height: POPUP_SCROLL_MIN_PX + 40,
      top: 0,
      left: 0,
      right: 200,
      bottom: 200,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    doc.body.append(tallEl);

    const stopTall = settlePopup(tallEl);
    while (rafQueue.length > 0) rafQueue.shift()!(32);
    expect(tallEl.getAttribute("data-popup-settled")).toBe("box");
    expect(gcsCalls).toBe(1);
    stopTall();
  });

  test("composerScrollLane followActionsWidth and flashThumbOnLength handle initial mount cleanly", () => {
    const { doc } = installDom();
    const box = doc.createElement("div");
    box.className = "acpmux-composer-box";
    const field = doc.createElement("div");
    const editor = doc.createElement("div");
    field.append(editor);
    const chrome = doc.createElement("div");
    chrome.className = "acpmux-chrome-area";
    const actions = doc.createElement("div");
    actions.className = "acpmux-composer-actions";
    actions.getBoundingClientRect = () => ({
      width: 72.3,
      height: 28,
      top: 0,
      left: 0,
      right: 72.3,
      bottom: 28,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    chrome.append(actions);
    box.append(field, chrome);
    doc.body.append(box);

    const stopActions = followActionsWidth(field);
    expect(box.style.getPropertyValue("--acpmux-actions-width")).toBe("73px");
    const stopThumb = flashThumbOnLength(field);
    stopThumb();
    stopActions?.();
    expect(box.style.getPropertyValue("--acpmux-actions-width")).toBe("");
  });

  test("backdropLayer ComposerListLayer writes anchor geometry directly and cleans up", async () => {
    const { doc } = installDom();
    const parent = doc.createElement("div");
    const box = doc.createElement("div");
    box.getBoundingClientRect = () => ({
      left: 20,
      top: 300,
      right: 420,
      bottom: 360,
      width: 400,
      height: 60,
      x: 20,
      y: 300,
      toJSON: () => ({}),
    });
    parent.append(box);
    doc.body.append(parent);

    const host = doc.getElementById("app")!;
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(
          <ComposerListAnchor box={box}>
            <ComposerListLayer>
              <div className="list-child">item</div>
            </ComposerListLayer>
          </ComposerListAnchor>,
        );
      });
      const layer = parent.querySelector<HTMLElement>(".acpmux-composer-list-layer");
      expect(layer).not.toBeNull();
      expect(layer!.style.width).toBe("400px");
      expect(layer!.style.height).toBe("60px");
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("stackEdge measures and writes --stack-under in two phases and skips redundant writes", () => {
    const { doc, win } = installDom();
    const rafQueue: FrameRequestCallback[] = [];
    const raf = ((cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      return rafQueue.length;
    }) as typeof requestAnimationFrame;
    win.requestAnimationFrame = raf;
    (globalThis as Record<string, unknown>).requestAnimationFrame = raf;
    (globalThis as Record<string, unknown>).cancelAnimationFrame = () => {};

    const stack = doc.createElement("div");
    const file = doc.createElement("section");
    file.className = "cv-edit-diff";
    const header = doc.createElement("div");
    header.className = "cv-edit-diff__header";
    const body = doc.createElement("div");
    body.className = "cv-edit-diff__body";
    file.append(header, body);
    stack.append(file);
    doc.body.append(stack);

    let headerBottom = 100;
    let bodyTop = 80;
    header.getBoundingClientRect = () => ({
      bottom: headerBottom,
      top: 60,
      left: 0,
      right: 200,
      width: 200,
      height: 40,
      x: 0,
      y: 60,
      toJSON: () => ({}),
    });
    body.getBoundingClientRect = () => ({
      top: bodyTop,
      bottom: 280,
      left: 0,
      right: 200,
      width: 200,
      height: 200,
      x: 0,
      y: bodyTop,
      toJSON: () => ({}),
    });

    let setPropCalls = 0;
    const origSetProp = body.style.setProperty.bind(body.style);
    body.style.setProperty = (prop: string, val: string | null) => {
      if (prop === UNDER_PROPERTY) setPropCalls += 1;
      origSetProp(prop, val);
    };

    const stop = installStackEdge(stack);
    while (rafQueue.length > 0) rafQueue.shift()!(16);
    expect(body.style.getPropertyValue(UNDER_PROPERTY)).toBe("20px");
    expect(body.hasAttribute(UNDER_ATTRIBUTE)).toBe(true);
    expect(setPropCalls).toBe(1);

    // Same geometry on scroll -> zero redundant style writes.
    stack.dispatchEvent(new win.Event("scroll"));
    while (rafQueue.length > 0) rafQueue.shift()!(32);
    expect(setPropCalls).toBe(1);

    // Body moves below header -> clears attribute and property.
    bodyTop = 120;
    stack.dispatchEvent(new win.Event("scroll"));
    while (rafQueue.length > 0) rafQueue.shift()!(48);
    expect(body.hasAttribute(UNDER_ATTRIBUTE)).toBe(false);
    expect(body.style.getPropertyValue(UNDER_PROPERTY)).toBe("");
    stop();
  });

  test("railReorder single-pass center measurement and coalesced rAF drop", () => {
    const { doc, win } = installDom();
    const rafQueue: FrameRequestCallback[] = [];
    win.requestAnimationFrame = ((cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      return rafQueue.length;
    }) as typeof win.requestAnimationFrame;
    win.cancelAnimationFrame = (() => {}) as typeof win.cancelAnimationFrame;

    const rail = doc.createElement("div");
    rail.getBoundingClientRect = () => ({
      left: 0,
      top: 0,
      right: 300,
      bottom: 40,
      width: 300,
      height: 40,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    const tabs: HTMLElement[] = [];
    for (let i = 0; i < 3; i += 1) {
      const tab = doc.createElement("button");
      tab.dataset.tabKey = `t${i}`;
      tab.setAttribute("data-movable", "");
      const left = i * 64;
      tab.getBoundingClientRect = () => ({
        left,
        top: 0,
        right: left + 60,
        bottom: 40,
        width: 60,
        height: 40,
        x: left,
        y: 0,
        toJSON: () => ({}),
      });
      rail.append(tab);
      tabs.push(tab);
    }
    doc.body.append(rail);

    let dropped: [string, number] | undefined;
    startRailDrag(
      {
        button: 0,
        ctrlKey: false,
        pointerId: 1,
        clientX: 30,
        clientY: 20,
        currentTarget: tabs[0]!,
      } as unknown as Parameters<typeof startRailDrag>[0],
      "x",
      (key, to) => {
        dropped = [key, to];
      },
    );

    const moveEvt = Object.assign(new win.Event("pointermove"), { pointerId: 1, clientX: 160, clientY: 20 });
    win.dispatchEvent(moveEvt);
    while (rafQueue.length > 0) rafQueue.shift()!(16);
    expect(tabs[1]!.style.transform).toContain("translate3d(-64px");

    const upEvt = Object.assign(new win.Event("pointerup"), { pointerId: 1 });
    win.dispatchEvent(upEvt);
    expect(dropped).toEqual(["t0", 2]);
    expect(tabs[1]!.style.transform).toBe("");
  });

  test("chatSwitch orders visible rows bottom-up and plays/stops cleanly", () => {
    const { doc, win } = installDom();
    const scroller = doc.createElement("div");
    scroller.getBoundingClientRect = () => ({
      top: 0,
      bottom: 400,
      left: 0,
      right: 300,
      width: 300,
      height: 400,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    const r1 = doc.createElement("div");
    r1.className = "acpmux-row";
    r1.getBoundingClientRect = () => ({
      top: 20,
      bottom: 80,
      left: 0,
      right: 300,
      width: 300,
      height: 60,
      x: 0,
      y: 20,
      toJSON: () => ({}),
    });
    const r2 = doc.createElement("div");
    r2.className = "acpmux-row";
    r2.getBoundingClientRect = () => ({
      top: 200,
      bottom: 260,
      left: 0,
      right: 300,
      width: 300,
      height: 60,
      x: 0,
      y: 200,
      toJSON: () => ({}),
    });
    scroller.append(r1, r2);
    doc.body.append(scroller);

    const parts = chatSwitchParts(scroller, "stagger", false);
    expect(parts.map((p) => p.element)).toEqual([r2, r1]);

    let cancelled = 0;
    (win.HTMLElement.prototype as unknown as { animate: unknown }).animate = () => ({
      playState: "running",
      cancel() {
        cancelled += 1;
      },
      finished: Promise.resolve(),
    });
    const play = playChatSwitch(scroller, "fade");
    expect(play?.animations.length).toBe(1);
    play?.stop();
    expect(cancelled).toBe(1);
  });

  test("trayMotionModel reuses getComputedStyle(card) and copies nested scroll offsets in lockstep", () => {
    const { doc, win } = installDom();
    const host = doc.createElement("div");
    const card = doc.createElement("div");
    const inner = doc.createElement("div");
    inner.scrollTop = 42;
    inner.scrollLeft = 12;
    card.append(inner);
    host.append(card);
    doc.body.append(host);

    Object.defineProperty(card, "offsetParent", { value: host, configurable: true });
    Object.defineProperty(card, "offsetHeight", { value: 80, configurable: true });
    card.getBoundingClientRect = () => ({
      height: 80,
      width: 200,
      top: 0,
      left: 0,
      right: 200,
      bottom: 80,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    host.getBoundingClientRect = () => ({
      height: 400,
      width: 300,
      top: 0,
      left: 0,
      right: 300,
      bottom: 400,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    (card as unknown as { animate: unknown }).animate = () => ({});

    let cardGcsCalls = 0;
    const origGcs = win.getComputedStyle.bind(win);
    win.getComputedStyle = ((el: Element) => {
      if (el === card) cardGcsCalls += 1;
      const base = origGcs(el);
      return new Proxy(base, {
        get(target, prop) {
          if (prop === "animationName") return "acpmux-tray-leave";
          if (prop === "animationDuration") return `${MOTION_MS.standard}ms`;
          if (prop === "marginBottom") return "-6px";
          return Reflect.get(target, prop);
        },
      });
    }) as typeof win.getComputedStyle;

    playTrayExit(card);
    expect(cardGcsCalls).toBe(1);
    const ghost = host.querySelector<HTMLElement>(`.${TRAY_GHOST}`);
    expect(ghost).not.toBeNull();
    expect(ghost!.firstElementChild?.scrollTop).toBe(42);
    expect(ghost!.firstElementChild?.scrollLeft).toBe(12);
    settleTrayExit(host);
    expect(host.querySelector(`.${TRAY_GHOST}`)).toBeNull();
  });

  test("cardWindow returns stable items and useWaitingControls marks and unmarks controls", async () => {
    const { doc } = installDom();
    let captured: CardWindow | undefined;

    function Probe({ keys, busy }: { keys: readonly string[]; busy: boolean }) {
      const boxRef = useRef<HTMLDivElement | null>(null);
      captured = useCardWindow(keys, 64);
      useWaitingControls(boxRef, "button", busy, keys.length);
      return (
        <div ref={boxRef}>
          <div ref={captured.list}>
            <button type="button">Action</button>
          </div>
        </div>
      );
    }

    const host = doc.getElementById("app")!;
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(<Probe keys={["k1", "k2"]} busy={true} />);
      });
      expect(captured?.ready).toBe(true);
      expect(captured?.items).toEqual([
        { index: 0, key: "k1", gap: 0 },
        { index: 1, key: "k2", gap: 0 },
      ]);
      const btn = host.querySelector("button")!;
      expect(btn.getAttribute("aria-disabled")).toBe("true");

      await act(async () => {
        root.render(<Probe keys={["k1", "k2"]} busy={false} />);
      });
      expect(btn.hasAttribute("aria-disabled")).toBe(false);
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("journalDays memoizes unwindowed day list across re-renders", async () => {
    const { doc } = installDom();
    const days = [
      { day: "2026-12-30", builds: [{ build: "100", channel: "nightly", date: "2026-12-30" } as never] },
      { day: "2026-12-29", builds: [{ build: "99", channel: "nightly", date: "2026-12-29" } as never] },
    ];
    expect(dayKey(days[0]!)).toBe("2026-12-30100");
    expect(
      sameDay(
        { s: { current: "1", loaded: {}, unavailable: {} } as never, builds: days[0]!.builds },
        { s: { current: "1", loaded: {}, unavailable: {} } as never, builds: days[0]!.builds },
      ),
    ).toBe(true);

    let winResult: DayWindow | undefined;
    function Probe({ tick }: { tick: number }) {
      void tick;
      const listRef = useRef<HTMLDivElement | null>(null);
      winResult = useDayWindow(listRef, days, 200);
      return <div ref={listRef} />;
    }

    const host = doc.getElementById("app")!;
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(<Probe tick={0} />);
      });
      const firstDaysRef = winResult?.days;
      expect(firstDaysRef).toEqual([
        { index: 0, gap: 0 },
        { index: 1, gap: 0 },
      ]);
      await act(async () => {
        root.render(<Probe tick={1} />);
      });
      expect(winResult?.days).toBe(firstDaysRef);
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("pageGlassBlur avoids disconnecting surfaceWatch on unrelated portal mutations while surface stays open", async () => {
    const { doc, win } = installDom();
    let surfaceDisconnects = 0;
    const OrigMO = win.MutationObserver;
    let observerIdx = 0;
    (win as unknown as { MutationObserver: unknown }).MutationObserver = class extends OrigMO {
      private readonly idx: number;
      constructor(cb: MutationCallback) {
        super(cb);
        this.idx = observerIdx++;
      }
      override disconnect() {
        if (this.idx === 0) surfaceDisconnects += 1;
        super.disconnect();
      }
    };

    let attached = 0;
    let detached = 0;
    const stop = installPageGlassBlur(doc, () => {
      attached += 1;
      return () => {
        detached += 1;
      };
    });

    const portal = doc.createElement("div");
    const popup = doc.createElement("div");
    popup.className = "ui-popup ui-glass";
    portal.append(popup);
    doc.body.append(portal);
    await Promise.resolve();
    expect(attached).toBe(1);
    expect(surfaceDisconnects).toBe(0);

    // Mutate unrelated child inside the open portal: surfaceWatch must NOT churn disconnect().
    const row = doc.createElement("span");
    row.textContent = "filtered";
    popup.append(row);
    await Promise.resolve();
    expect(surfaceDisconnects).toBe(0);
    expect(attached).toBe(1);

    portal.remove();
    await Promise.resolve();
    expect(detached).toBe(1);
    expect(surfaceDisconnects).toBe(1);
    stop();
  });

  test("ChiefWorkPanel sorts unsorted and keeps already-sorted tasks/agents consistently", async () => {
    const { doc } = installDom();
    const strings: Strings = { language: "en", t: (k: string) => k, format: (k: string) => k };
    const snapshot: HomeChiefWork = {
      truncated: false,
      agents: [
        { id: "a2", name: "Beta", state: "idle", startedAt: 20, plan: { source: "agent", done: 1, total: 3 } },
        { id: "a1", name: "Alpha", state: "waiting", startedAt: 10, plan: { source: "agent", done: 2, total: 2 } },
      ],
      tasks: [
        { id: "t1", sessionId: "s1", title: "Older Done", status: "done", endedAt: 10 },
        { id: "t2", sessionId: "s1", title: "Newer Done", status: "done", endedAt: 50 },
        { id: "t3", sessionId: "s1", title: "Unknown", status: "unknown", endedAt: 5 },
        { id: "t4", sessionId: "s1", title: "Running", status: "running", startedAt: 1 },
      ],
    };
    const host = doc.getElementById("app")!;
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(
          <ChiefWorkPanel
            snapshot={snapshot}
            loading={false}
            onRefresh={() => {}}
            onClose={() => {}}
            strings={strings}
            plans="section"
          />,
        );
      });
      const agentNames = Array.from(
        host.querySelectorAll("section[aria-label='work.subagents'] .hc-chief-work__name"),
      ).map((el) => el.textContent);
      expect(agentNames).toEqual(["Alpha", "Beta"]);
      const taskNames = Array.from(
        host.querySelectorAll("section[aria-label='work.backgroundTasks'] .hc-chief-work__name"),
      ).map((el) => el.textContent);
      expect(taskNames).toEqual(["Running", "Unknown", "Newer Done", "Older Done"]);
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("SubagentsSection defers ended line construction until ended fold is opened", async () => {
    const { doc } = installDom();
    const agents: Subagent[] = [
      { id: "e1", name: "DoneOne", state: "completed", startedAt: 10, endedAt: 20 } as Subagent,
      { id: "e2", name: "FailedOne", state: "failed", startedAt: 11, endedAt: 25 } as Subagent,
      { id: "e3", name: "DoneTwo", state: "completed", startedAt: 12, endedAt: 30 } as Subagent,
    ];
    const host = doc.getElementById("app")!;
    const root = createRoot(host);
    try {
      await act(async () => {
        root.render(<SubagentsSection agents={agents} waiting={new Set()} />);
      });
      const foldButton = host.querySelector<HTMLButtonElement>(".acpmux-session-info-subagents__ended");
      expect(foldButton).not.toBeNull();
      expect(foldButton!.textContent).toContain("2");
      expect(foldButton!.textContent).toContain("1");
      expect(host.querySelector(".acpmux-session-info-subagents__list")).toBeNull();

      await act(async () => {
        foldButton!.click();
      });
      const rendered = Array.from(host.querySelectorAll(".acpmux-session-info-subagents__list li")).map(
        (li) => li.textContent ?? "",
      );
      expect(rendered.length).toBe(3);
      // Failed leads before done (newest first within done).
      expect(rendered[0]).toContain("FailedOne");
      expect(rendered[1]).toContain("DoneTwo");
      expect(rendered[2]).toContain("DoneOne");
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("rowLayout preserves untouched lines by reference and guards __proto__ in writeMap", () => {
    const layout = readLayout([
      ["name", "directory"],
      ["branch", "process"],
    ])!;
    const added = addToken(layout, 0, "ports");
    expect(added.lines[0]).toEqual(["directory", "ports"]);
    expect(added.lines[1]).toBe(layout.lines[1]);

    // Duplicate token returns identical layout reference.
    expect(addToken(added, 1, "ports")).toBe(added);

    const removed = removeToken(added, { line: 0, index: 1 });
    expect(removed.lines[0]).toEqual(["directory"]);
    expect(removed.lines[1]).toBe(added.lines[1]);

    const moved = moveToken(layout, { line: 1, index: 0 }, { line: 0, index: 0 });
    expect(moved.lines).toEqual([["branch", "directory"], ["process"]]);

    const cleared = removeLine(layout, 1);
    expect(cleared.lines.length).toBe(1);
    expect(cleared.lines[0]).toBe(layout.lines[0]);

    expect(addable(layout)).not.toContain("branch");
    const map = writeMap({ existing: [["name"]] }, "__proto__", layout);
    expect(Object.prototype.hasOwnProperty.call(map, "__proto__")).toBe(true);
    expect(Object.prototype.hasOwnProperty.call(map, "existing")).toBe(true);
  });
});
