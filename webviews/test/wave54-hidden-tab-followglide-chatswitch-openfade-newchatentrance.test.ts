import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { playChatSwitch } from "../src/agent-session/acpmux/chatSwitch";
import { createFollowGlide } from "../src/agent-session/acpmux/conversation/followGlide";
import { playNewChatEntrance } from "../src/agent-session/acpmux/newChatEntrance";
import { fadeInOpenedChat } from "../src/agent-session/acpmux/transcript/openFade";
import { openDeclarations } from "../src/layout/motionContract";
import { teardownDom } from "./support/domTeardown";

type FakeAnimation = {
  cancelled: boolean;
  playState: "running" | "paused" | "finished" | "idle";
  currentTime: number | null;
  finished: Promise<void>;
  resolveFinished: () => void;
  onfinish: null | (() => void);
  oncancel: null | (() => void);
  effect: { getComputedTiming: () => { progress: number } };
  pause: () => void;
  play: () => void;
  cancel: () => void;
  addEventListener: (type: string, fn: () => void) => void;
  removeEventListener: (type: string, fn: () => void) => void;
};

function makeFakeAnimation(): FakeAnimation {
  const listeners = new Map<string, Set<() => void>>();
  let resolveFinished!: () => void;
  const finished = new Promise<void>((resolve) => {
    resolveFinished = resolve;
  });
  const anim: FakeAnimation = {
    cancelled: false,
    playState: "running",
    currentTime: 0,
    finished,
    resolveFinished,
    onfinish: null,
    oncancel: null,
    effect: { getComputedTiming: () => ({ progress: 0.25 }) },
    pause() {
      anim.playState = "paused";
    },
    play() {
      anim.playState = "running";
    },
    addEventListener(type, fn) {
      let set = listeners.get(type);
      if (!set) {
        set = new Set();
        listeners.set(type, set);
      }
      set.add(fn);
    },
    removeEventListener(type, fn) {
      listeners.get(type)?.delete(fn);
    },
    cancel() {
      if (anim.cancelled) return;
      anim.cancelled = true;
      anim.playState = "idle";
      anim.oncancel?.();
      for (const fn of Array.from(listeners.get("cancel") ?? [])) fn();
      resolveFinished();
    },
  };
  return anim;
}

describe("Wave 54: hidden-tab WAAPI guards in followGlide, chatSwitch, openFade, newChatEntrance", () => {
  let dom: JSDOM;
  let saved: [string, boolean, unknown][];
  let hiddenState: boolean;

  function setHidden(hidden: boolean) {
    hiddenState = hidden;
    if (hidden) {
      dom.window.document.documentElement.setAttribute("data-cmux-page-hidden", "");
    } else {
      dom.window.document.documentElement.removeAttribute("data-cmux-page-hidden");
    }
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  }

  beforeEach(() => {
    hiddenState = false;
    dom = new JSDOM("<!doctype html><html><body></body></html>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    const win = dom.window as unknown as Window & typeof globalThis;
    Object.defineProperty(dom.window.document, "visibilityState", {
      configurable: true,
      get: () => (hiddenState ? "hidden" : "visible"),
    });
    const scope = globalThis as Record<string, unknown>;
    const globals: Record<string, unknown> = {
      window: win,
      document: win.document,
      navigator: win.navigator,
      Node: win.Node,
      HTMLElement: win.HTMLElement,
      Element: win.Element,
      MutationObserver: win.MutationObserver,
      getComputedStyle: win.getComputedStyle.bind(win),
      Event: win.Event,
      matchMedia: () => ({ matches: false }),
    };
    saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]]);
    Object.assign(scope, globals);
  });

  afterEach(async () => {
    await teardownDom(saved, { window: dom.window as unknown as Window & typeof globalThis });
  });

  test("followGlide skips hidden rises/sends and cancels an active glide immediately on page hide", () => {
    const doc = dom.window.document;
    const thread = doc.createElement("div");
    doc.body.appendChild(thread);
    const animations: FakeAnimation[] = [];
    thread.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim as unknown as Animation;
    };

    const glide = createFollowGlide();

    // 1. Hidden rise and hidden send launch zero animations.
    setHidden(true);
    expect(glide.rise(thread, 24, 60)).toBe(0);
    expect(glide.sent(thread, 80)).toBe(0);
    expect(animations).toHaveLength(0);
    expect(glide.outstanding()).toBe(0);

    // 2. Visible rise launches animation; mid-flight page hide cancels it and clears outstanding immediately.
    setHidden(false);
    expect(glide.rise(thread, 24, 60)).toBe(24);
    expect(animations).toHaveLength(1);
    expect(glide.outstanding()).toBeGreaterThan(0);

    setHidden(true);
    expect(animations[0]!.cancelled).toBe(true);
    expect(glide.outstanding()).toBe(0);
  });

  test("playChatSwitch skips hidden switches and cancels staggered row animations on page hide", () => {
    const doc = dom.window.document;
    const title = doc.createElement("div");
    title.className = "acpmux-thread-title";
    const scroller = doc.createElement("div");
    scroller.className = "acpmux-scroll";
    const row = doc.createElement("div");
    row.className = "acpmux-row";
    scroller.appendChild(row);
    doc.body.appendChild(title);
    doc.body.appendChild(scroller);

    const animations: FakeAnimation[] = [];
    const install = (el: HTMLElement, top: number, bottom: number) => {
      el.getBoundingClientRect = () =>
        ({
          top,
          bottom,
          left: 0,
          right: 400,
          width: 400,
          height: bottom - top,
          x: 0,
          y: top,
          toJSON: () => ({}),
        }) as DOMRect;
      el.animate = () => {
        const anim = makeFakeAnimation();
        animations.push(anim);
        return anim as unknown as Animation;
      };
    };
    install(title, 0, 32);
    install(scroller, 40, 600);
    install(row, 100, 180);

    // 1. Hidden chat switch starts nothing.
    setHidden(true);
    expect(playChatSwitch(scroller, "stagger")).toBeUndefined();
    expect(animations).toHaveLength(0);

    // 2. Visible switch starts staggered animations; page hide cancels every one immediately.
    setHidden(false);
    const play = playChatSwitch(scroller, "stagger");
    expect(play).toBeDefined();
    expect(animations.length).toBeGreaterThanOrEqual(2);
    expect(animations.every((a) => !a.cancelled)).toBe(true);

    setHidden(true);
    expect(animations.every((a) => a.cancelled)).toBe(true);
  });

  test("fadeInOpenedChat skips hidden opens and cancels an active fade on page hide without clobbering onfinish", () => {
    const doc = dom.window.document;
    const node = doc.createElement("div");
    doc.body.appendChild(node);
    const animations: FakeAnimation[] = [];
    node.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim as unknown as Animation;
    };

    // 1. Hidden open returns undefined with zero animations.
    setHidden(true);
    expect(fadeInOpenedChat(node)).toBeUndefined();
    expect(animations).toHaveLength(0);

    // 2. Visible open starts fade; caller attaches onfinish, and page hide still cancels immediately.
    setHidden(false);
    const anim = fadeInOpenedChat(node);
    expect(anim).toBeDefined();
    expect(animations).toHaveLength(1);
    anim!.onfinish = () => {};

    setHidden(true);
    expect(animations[0]!.cancelled).toBe(true);
  });

  test("playNewChatEntrance skips hidden mounts and cancels held animations, frame hold, and composer move declaration on hide", () => {
    const doc = dom.window.document;
    const main = doc.createElement("div");
    main.className = "acpmux-main";
    const hero = doc.createElement("div");
    const title = doc.createElement("h1");
    title.className = "acpmux-empty-title-anchor";
    const sub = doc.createElement("p");
    sub.className = "acpmux-empty-choose";
    hero.append(title, sub);
    const dock = doc.createElement("div");
    dock.className = "acpmux-dock";
    const composer = doc.createElement("div");
    composer.className = "acpmux-composer";
    dock.appendChild(composer);
    main.append(hero, dock);
    doc.body.appendChild(main);

    const animations: FakeAnimation[] = [];
    const proto = dom.window.HTMLElement.prototype as unknown as Record<string, unknown>;
    proto.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim;
    };

    let cancelledFrames = 0;
    const frames = {
      request: () => 1,
      cancel: () => {
        cancelledFrames += 1;
      },
      post: () => () => {},
    };

    // 1. Hidden mount starts nothing and opens no move declaration.
    setHidden(true);
    expect(playNewChatEntrance(hero, "rise", frames)).toBeUndefined();
    expect(animations).toHaveLength(0);
    expect(openDeclarations().some((d) => d.by === "new chat entrance")).toBe(false);

    // 2. Visible mount starts animations, holds frame, and declares composer move; hide cancels everything immediately.
    setHidden(false);
    const play = playNewChatEntrance(hero, "rise", frames);
    expect(play).toBeDefined();
    expect(animations.length).toBeGreaterThanOrEqual(3);
    expect(openDeclarations().some((d) => d.by === "new chat entrance")).toBe(true);

    setHidden(true);
    expect(cancelledFrames).toBeGreaterThanOrEqual(1);
    expect(animations.every((a) => a.cancelled)).toBe(true);
    expect(openDeclarations().some((d) => d.by === "new chat entrance")).toBe(false);
  });
});
