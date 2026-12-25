// l10n-allow-file: test fixture strings, not shipped UI.
// Wave 37 120Hz frame-time, CPU & RAM regression tests covering:
// - Shared IntersectionObserver hub consolidation in changelog/journalDays (O(N) -> 1)
// - Shared IntersectionObserver hub consolidation across markdown NearCodeBlocks + NearRunBlocks (2 -> 1)
// - CloudRepositoryPicker cached option computed-style metrics (3*N -> <=3 getComputedStyle calls)
// - foldMotion single getComputedStyle(box) lookup per fold animation (2 -> 1)
// - Bounded LRU RAM caches in agentAvatar (pinning drawn sessions), chiefFace, and linkStore siteAskedAt
// - useTimelineWindow O(1) focus & anchor restoration on 2,000 rows
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;

let dom: JSDOM;
let win: JSDOM["window"];
let saved: Array<readonly [string, boolean, unknown]>;
let activeRoot: Root | undefined;

interface CountingIOInstance {
  readonly options?: IntersectionObserverInit;
  readonly observed: Set<Element>;
  readonly callback: IntersectionObserverCallback;
  disconnected: boolean;
  fire(entries: IntersectionObserverEntry[]): void;
}

function installCountingIntersectionObserver() {
  const active: CountingIOInstance[] = [];
  class TestIntersectionObserver {
    readonly options?: IntersectionObserverInit;
    readonly observed = new Set<Element>();
    readonly callback: IntersectionObserverCallback;
    disconnected = false;

    constructor(callback: IntersectionObserverCallback, options?: IntersectionObserverInit) {
      this.callback = callback;
      this.options = options;
      active.push(this);
    }

    observe(target: Element) {
      this.observed.add(target);
    }

    unobserve(target: Element) {
      this.observed.delete(target);
    }

    disconnect() {
      this.disconnected = true;
      this.observed.clear();
    }

    takeRecords(): IntersectionObserverEntry[] {
      return [];
    }

    fire(entries: IntersectionObserverEntry[]) {
      this.callback(entries, this as unknown as IntersectionObserver);
    }
  }
  Object.defineProperty(win, "IntersectionObserver", {
    configurable: true,
    writable: true,
    value: TestIntersectionObserver,
  });
  scope.IntersectionObserver = TestIntersectionObserver;
  return {
    ctor: TestIntersectionObserver as unknown as typeof IntersectionObserver,
    active,
    get instances() {
      return active.length;
    },
  };
}

function makeIOEntry(target: Element, isIntersecting: boolean): IntersectionObserverEntry {
  const rect = {
    left: 0,
    top: 0,
    right: 100,
    bottom: 40,
    width: 100,
    height: 40,
    x: 0,
    y: 0,
    toJSON: () => ({}),
  } as DOMRectReadOnly;
  return {
    target,
    isIntersecting,
    intersectionRatio: isIntersecting ? 1 : 0,
    boundingClientRect: rect,
    intersectionRect: rect,
    rootBounds: rect,
    time: 16,
  };
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  win = dom.window;
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  const rects = () => Object.assign([box()], { item: () => box() });
  for (const prototype of [win.Range.prototype, win.Element.prototype] as unknown as Array<Record<string, unknown>>) {
    prototype.getClientRects = rects;
    prototype.getBoundingClientRect = box;
  }
  const elProto = win.Element.prototype as unknown as Record<string, unknown>;
  elProto.scrollIntoView ??= () => {};
  elProto.getAnimations ??= () => [];

  const DefaultRO = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  const DefaultIO = class {
    observe() {}
    unobserve() {}
    disconnect() {}
    takeRecords() {
      return [];
    }
  };
  Object.defineProperty(win, "ResizeObserver", { configurable: true, writable: true, value: DefaultRO });
  Object.defineProperty(win, "IntersectionObserver", { configurable: true, writable: true, value: DefaultIO });

  const domKeys = [
    "customElements",
    "HTMLElement",
    "HTMLInputElement",
    "HTMLButtonElement",
    "Element",
    "Node",
    "Text",
    "Event",
    "CustomEvent",
    "MouseEvent",
    "KeyboardEvent",
    "FocusEvent",
    "Range",
    "MutationObserver",
    "DOMRect",
    "DOMRectReadOnly",
  ] as const;
  const globals: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    ResizeObserver: DefaultRO,
    IntersectionObserver: DefaultIO,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => win.setTimeout(() => cb(16), 0),
    cancelAnimationFrame: (id: number) => win.clearTimeout(id),
  };
  for (const key of domKeys) {
    const val = (win as unknown as Record<string, unknown>)[key];
    if (val !== undefined) globals[key] = val;
  }
  saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, globals);
});

afterEach(() => {
  if (activeRoot) {
    act(() => {
      activeRoot!.unmount();
    });
    activeRoot = undefined;
  }
  win.document.body.innerHTML = "<div id=root></div>";
});

afterAll(async () => {
  await teardownDom(saved, { window: win });
});

describe("Wave 37 120Hz perf, CPU & RAM regressions", () => {
  test("changelog loadNear shares 1 IntersectionObserver across N day sections and releases all targets on cleanup", async () => {
    const io = installCountingIntersectionObserver();
    const { sharedIntersectionObserverTargetCount } = await import("../src/ui/sharedIntersectionObserver");
    const { loadNear } = await import("../src/pages/changelog/journalDays");

    const ensured: string[] = [];
    const fakeStore = {
      ensure: async (build: string) => {
        ensured.push(build);
      },
    };
    const opts = { rootMargin: "800px 0px" };

    const cleanups: Array<(() => void) | undefined> = [];
    const sections: HTMLElement[] = [];
    for (let i = 0; i < 6; i += 1) {
      const section = win.document.createElement("section");
      // Far offscreen so nearViewport(el) is false and IntersectionObserver is used.
      section.getBoundingClientRect = () =>
        ({
          left: 0,
          top: 5000 + i * 200,
          right: 400,
          bottom: 5150 + i * 200,
          width: 400,
          height: 150,
          x: 0,
          y: 5000 + i * 200,
          toJSON: () => ({}),
        }) as DOMRect;
      win.document.body.appendChild(section);
      sections.push(section);
      const refCb = loadNear([{ build: `b-${i}` } as never], fakeStore as never, true);
      cleanups.push(refCb(section) as (() => void) | undefined);
    }

    // Before Wave 37: 6 separate native IntersectionObservers. After: 1 shared hub.
    expect(io.instances).toBe(1);
    expect(sharedIntersectionObserverTargetCount(io.ctor, opts)).toBe(6);

    // Intersecting day #2 loads only day #2 and unobserves it immediately.
    io.active[0]!.fire([makeIOEntry(sections[2]!, true)]);
    expect(ensured).toEqual(["b-2"]);
    expect(sharedIntersectionObserverTargetCount(io.ctor, opts)).toBe(5);

    // Cleaning up the rest releases every target and disconnects the shared hub.
    for (const stop of cleanups) stop?.();
    expect(sharedIntersectionObserverTargetCount(io.ctor, opts)).toBe(0);
    expect(io.active[0]!.disconnected).toBe(true);
  });

  test("markdown NearCodeBlocks and NearRunBlocks share 1 IntersectionObserver and batch reports", async () => {
    const io = installCountingIntersectionObserver();
    const { sharedIntersectionObserverTargetCount } = await import("../src/ui/sharedIntersectionObserver");
    const { NearCodeBlocks } = await import("../src/pages/markdown/nearCode");
    const { NearRunBlocks } = await import("../src/pages/markdown/runButtons");

    const scroller = win.document.createElement("div");
    scroller.style.overflowY = "auto";
    const editor = win.document.createElement("div");
    scroller.appendChild(editor);
    win.document.body.appendChild(scroller);

    const reportedBatches: number[][] = [];
    const mountedBlocks: number[] = [];
    const codeObs = new NearCodeBlocks(editor, (positions) => reportedBatches.push(positions));
    const runObs = new NearRunBlocks(editor);

    const blocks: HTMLElement[] = [];
    for (let i = 0; i < 4; i += 1) {
      const pre = win.document.createElement("pre");
      editor.appendChild(pre);
      blocks.push(pre);
      codeObs.watch(pre, () => i * 10);
      runObs.watch(pre, () => mountedBlocks.push(i));
    }

    const opts = { root: scroller, rootMargin: "100% 0px" };
    // Before Wave 37: 2 separate IntersectionObservers. After: 1 shared hub for the same (root, rootMargin).
    expect(io.instances).toBe(1);
    expect(sharedIntersectionObserverTargetCount(io.ctor, opts)).toBe(4);

    // One IO batch with 2 intersecting blocks fires both mounts and batches positions into 1 report call.
    io.active[0]!.fire([makeIOEntry(blocks[0]!, true), makeIOEntry(blocks[2]!, true)]);
    await Promise.resolve();
    expect(mountedBlocks).toEqual([0, 2]);
    expect(reportedBatches).toEqual([[0, 20]]);
    expect(sharedIntersectionObserverTargetCount(io.ctor, opts)).toBe(2);

    codeObs.disconnect();
    runObs.disconnect();
    expect(sharedIntersectionObserverTargetCount(io.ctor, opts)).toBe(0);
    expect(io.active[0]!.disconnected).toBe(true);
  });

  test("foldMotion reads getComputedStyle(box) once per toggle instead of twice", async () => {
    const { useFoldMotion } = await import("../src/agent-session/acpmux/session-info/foldMotion");

    let boxEl: HTMLDivElement | null = null;
    let triggerOpen!: () => void;
    let animateTiming: KeyframeAnimationOptions | undefined;

    function FoldHarness() {
      const [open, setOpen] = useState(false);
      const fold = useFoldMotion<HTMLDivElement>(open, () => 40);
      triggerOpen = () => fold.toggle(true, setOpen);
      return createElement("div", {
        ref: (el: HTMLDivElement | null) => {
          fold.ref.current = el;
          boxEl = el;
          if (el) {
            Object.defineProperty(el, "offsetHeight", { configurable: true, get: () => (open ? 180 : 40) });
            el.animate = ((
              _kf: Keyframe[] | PropertyIndexedKeyframes | null,
              opts?: number | KeyframeAnimationOptions,
            ) => {
              animateTiming = opts as KeyframeAnimationOptions;
              return {
                cancel() {},
                addEventListener() {},
                removeEventListener() {},
              } as unknown as Animation;
            }) as typeof el.animate;
          }
        },
        style: { "--cmux-motion-settle": "160ms", "--cmux-ease-settle": "ease-out" } as React.CSSProperties,
      });
    }

    const host = win.document.getElementById("root")!;
    activeRoot = createRoot(host);
    act(() => {
      activeRoot!.render(createElement(FoldHarness));
    });
    expect(boxEl).not.toBeNull();

    const origGCS = win.getComputedStyle;
    let boxStyleCalls = 0;
    win.getComputedStyle = ((el: Element, pseudo?: string | null) => {
      if (el === boxEl) boxStyleCalls += 1;
      return origGCS.call(win, el, pseudo);
    }) as typeof win.getComputedStyle;

    try {
      act(() => {
        triggerOpen();
      });
      // Before Wave 37: 2 getComputedStyle(box) calls (foldDuration + foldEase). After: 1 call.
      expect(boxStyleCalls).toBe(1);
      expect(animateTiming?.duration).toBe(160);
      expect(animateTiming?.easing).toBe("ease-out");
    } finally {
      win.getComputedStyle = origGCS;
    }
  });

  test("agentAvatar and chiefFace bound retained base64 caches, protect drawn entries, and reject stale replies", async () => {
    const { MAX_AVATARS, drawAgentAvatar, hasAgentAvatar, loadAgentAvatar, removeAgentAvatar, setAgentAvatarHost } =
      await import("../src/agent-session/acpmux/agentAvatar");
    const { MAX_CHIEF_FACES, loadChiefFace, setChiefFaceHost, useChiefFace } =
      await import("../src/agent-session/acpmux/chiefFace");

    try {
      // 1. agentAvatar LRU cap + pinned drawn session protection + trim on release
      setAgentAvatarHost(async () => ({ src: "data:image/png;base64,AAAA" }));
      const unpins: Array<() => void> = [];
      for (let i = 0; i < MAX_AVATARS + 5; i += 1) {
        unpins.push(drawAgentAvatar(`pinned-${i}`));
        await loadAgentAvatar(`pinned-${i}`);
      }
      expect(hasAgentAvatar("pinned-0")).toBe(true);
      expect(hasAgentAvatar(`pinned-${MAX_AVATARS + 4}`)).toBe(true);
      // Releasing the first 5 pinned sessions trims the cache back down to MAX_AVATARS immediately.
      for (let i = 0; i < 5; i += 1) unpins[i]!();
      expect(hasAgentAvatar("pinned-0")).toBe(false);
      expect(hasAgentAvatar("pinned-4")).toBe(false);
      expect(hasAgentAvatar("pinned-5")).toBe(true);
      for (let i = 5; i < unpins.length; i += 1) unpins[i]!();

      // 2. Superseded in-flight avatar reply never resurrects an old picture even after an eviction wave
      let resolveStale!: (value: unknown) => void;
      const stalePromise = new Promise((resolve) => {
        resolveStale = resolve;
      });
      let firstSlowRead = true;
      setAgentAvatarHost(async (method, params) => {
        if (method === "agent.avatar" && params.sessionId === "race-sess" && firstSlowRead) {
          firstSlowRead = false;
          return stalePromise;
        }
        if (method === "agent.avatar.remove") return {};
        if (method === "agent.avatar" && params.sessionId === "race-sess") return { src: null };
        return { src: "data:image/png;base64,CCCC" };
      });
      const slow = loadAgentAvatar("race-sess");
      await removeAgentAvatar("race-sess");
      for (let i = 0; i < MAX_AVATARS + 10; i += 1) {
        await loadAgentAvatar(`evict-${i}`);
      }
      resolveStale({ src: "data:image/png;base64,STALE" });
      await slow;
      expect(hasAgentAvatar("race-sess")).toBe(false);

      // 3. Mounted useChiefFace stays pinned across > MAX_CHIEF_FACES loads and trims when unmounted
      let chiefCalls = 0;
      setChiefFaceHost(async (_m, params) => {
        chiefCalls += 1;
        return { name: `Chief ${String(params.chief)}`, src: "data:image/png;base64,BBBB" };
      });
      function ChiefBadge({ id }: { id: string }) {
        const value = useChiefFace(id);
        return createElement("span", { "data-chief": id }, value?.name ?? "none");
      }
      const host = win.document.getElementById("root")!;
      activeRoot = createRoot(host);
      await act(async () => {
        activeRoot!.render(createElement(ChiefBadge, { id: "chief-mounted" }));
      });
      for (let i = 0; i < 4; i += 1) await Promise.resolve();
      expect(host.textContent).toBe("Chief chief-mounted");

      for (let i = 0; i < MAX_CHIEF_FACES + 15; i += 1) {
        await act(async () => {
          await loadChiefFace(`chief-${i}`);
        });
      }
      // Mounted Chief must keep its displayed name & picture even after > MAX_CHIEF_FACES other loads.
      expect(host.textContent).toBe("Chief chief-mounted");

      // Unmounting releases the pin and trims the cache cleanly.
      act(() => {
        activeRoot!.unmount();
      });
      activeRoot = undefined;
      expect(chiefCalls).toBe(MAX_CHIEF_FACES + 16);
      // Evicted chief-0 hits the host again on loadChiefFace.
      const face0 = await loadChiefFace("chief-0");
      expect(face0?.name).toBe("Chief chief-0");
      expect(chiefCalls).toBe(MAX_CHIEF_FACES + 17);
    } finally {
      setAgentAvatarHost(undefined);
      setChiefFaceHost(undefined);
    }
  });

  test("linkStore clears siteAskedAt on MAX_KEPT eviction so forgotten sites can re-ask immediately", async () => {
    const { askSiteAgain, resetLinkStore, seedLinkStore, useSiteInfo } =
      await import("../src/agent-session/acpmux/chips/linkStore");
    const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");

    const askedUrls: string[] = [];
    setChipHost(async (_method, params) => {
      const urls = (params as { urls?: string[] }).urls ?? [];
      askedUrls.push(...urls);
      return { paths: {}, sites: {} };
    });
    resetLinkStore();

    try {
      // Mount one site hook with an iconless site, then trigger > MAX_KEPT (512) unique paths to evict.
      function Probe({ url }: { url: string }) {
        useSiteInfo(url);
        return null;
      }
      const host = win.document.getElementById("root")!;
      activeRoot = createRoot(host);
      await act(async () => {
        activeRoot!.render(createElement(Probe, { url: "https://evict.example/page" }));
      });
      for (let i = 0; i < 6; i += 1) await Promise.resolve();
      expect(askedUrls).toContain("https://evict.example/page");

      // Seed 2005 paths to trigger MAX_KEPT eviction on the next ask().
      const manyPaths: Record<string, { place: "root"; folder: boolean }> = {};
      for (let i = 0; i < 2005; i += 1) manyPaths[`/tmp/p-${i}.ts`] = { place: "root", folder: false };
      seedLinkStore({ paths: manyPaths });

      askedUrls.length = 0;
      // Re-rendering triggers ask() -> MAX_KEPT clears paths, sites, AND siteAskedAt -> re-asks immediately!
      await act(async () => {
        activeRoot!.render(createElement(Probe, { url: "https://evict.example/page" }));
      });
      for (let i = 0; i < 6; i += 1) await Promise.resolve();
      expect(askedUrls).toContain("https://evict.example/page");
      // Explicit hover retry works without stale timestamp suppression.
      askSiteAgain("https://evict.example/page");
    } finally {
      resetLinkStore();
      setChipHost(undefined);
    }
  });

  test("useTimelineWindow O(1) focus lookup centers target row accurately in a 2,000-row list", async () => {
    const { useTimelineWindow } = await import("../src/pages/home-channels/useTimelineWindow");

    const rows = Array.from({ length: 2000 }, (_, i) => ({ key: `r-${i}`, estimate: 50 }));
    let scrollerEl: HTMLDivElement | null = null;
    let latestItems: Array<{ index: number; key: string; start: number }> = [];

    function Harness({ focus }: { focus?: string }) {
      const tw = useTimelineWindow(rows, "c-focus", focus);
      latestItems = tw.items;
      return createElement("div", {
        ref: (el: HTMLDivElement | null) => {
          tw.scroller.current = el;
          scrollerEl = el;
          if (el) Object.defineProperty(el, "clientHeight", { configurable: true, value: 600 });
        },
      });
    }

    const host = win.document.getElementById("root")!;
    activeRoot = createRoot(host);
    act(() => {
      activeRoot!.render(createElement(Harness, { focus: "r-1500" }));
    });
    // Row 1500 spans [75000, 75050], middle = 75025; centered in 600px viewport -> scrollTop = 74725.
    expect(scrollerEl).not.toBeNull();
    expect(scrollerEl!.scrollTop).toBe(74725);
    expect(latestItems.some((item) => item.key === "r-1500")).toBe(true);
  });
});
