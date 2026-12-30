// l10n-allow-file: unit test fixtures for Wave 40 120Hz + CPU/RAM optimizations.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  MouseEvent: dom.window.MouseEvent,
  PointerEvent: dom.window.MouseEvent,
  StorageEvent: dom.window.StorageEvent,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  addEventListener: dom.window.addEventListener.bind(dom.window),
  removeEventListener: dom.window.removeEventListener.bind(dom.window),
  dispatchEvent: dom.window.dispatchEvent.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { blockWrapOf, setBlockWrap, useBlockWrap } = await import("../src/agent-session/acpmux/conversation/blockWrap");
const { chatDetailOf, resetChatDetails, setChatDetail, toggleVerbose, useChatDetail } =
  await import("../src/agent-session/acpmux/conversation/chatDetailChoice");
const { MAX_KNOWN_FORKS_ANY_TURN, forksAnyTurn, resetKnownForksAnyTurnForTests } =
  await import("../src/agent-session/acpmux/conversation/messageMenu");
const { MAX_RENDER_IDS, renderId } = await import("../src/agent-session/acpmux/conversation/renderCall");
const { installStackEdge } = await import("../src/agent-session/acpmux/conversation/stackEdge");
const { ComposerListAnchor, ComposerListLayer } = await import("../src/agent-session/acpmux/backdropLayer");
const { installGutterSelect } = await import("../src/agent-session/acpmux/conversation/gutterSelect");

const savedLocalStorage = scope.localStorage;

afterEach(() => {
  scope.localStorage = savedLocalStorage;
  resetChatDetails();
  resetKnownForksAnyTurnForTests();
});

afterAll(async () => {
  scope.localStorage = savedLocalStorage;
  await teardownDom(saved, { window: dom.window, scope });
});

describe("Wave 40: 120Hz layout/DOM caching + shared storage & bounded LRU caches", () => {
  test("blockWrap caches localStorage JSON.parse and shares 1 window storage listener", async () => {
    const store = new Map<string, string>();
    scope.localStorage = {
      getItem: (key: string) => store.get(key) ?? null,
      setItem: (key: string, value: string) => store.set(key, value),
      removeItem: (key: string) => store.delete(key),
      clear: () => store.clear(),
    };
    setBlockWrap("code", true);

    let parseCalls = 0;
    const origParse = JSON.parse;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return origParse(...args);
    }) as typeof JSON.parse;

    try {
      for (let i = 0; i < 20; i += 1) {
        expect(blockWrapOf("code")).toBe(true);
      }
      expect(parseCalls).toBe(0);

      // External localStorage write invalidates cache immediately and parses once.
      store.set("cmux.agentPane.blockWrap", JSON.stringify({ code: false }));
      expect(blockWrapOf("code")).toBe(false);
      expect(blockWrapOf("code")).toBe(false);
      expect(parseCalls).toBe(1);
    } finally {
      JSON.parse = origParse;
    }

    // Multiple mounted useBlockWrap blocks share 1 storage listener (removed when last unmounts).
    let storageAdds = 0;
    let storageRemoves = 0;
    const origAdd = scope.addEventListener as typeof dom.window.addEventListener;
    const origRemove = scope.removeEventListener as typeof dom.window.removeEventListener;
    scope.addEventListener = (type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "storage") storageAdds += 1;
      return origAdd(type, listener, opts as AddEventListenerOptions);
    };
    scope.removeEventListener = (type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "storage") storageRemoves += 1;
      return origRemove(type, listener, opts as EventListenerOptions);
    };

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);
    const Block = () => {
      const [wrap] = useBlockWrap("code");
      return <span>{String(wrap)}</span>;
    };
    try {
      await act(async () => {
        root.render(
          <>
            <Block />
            <Block />
            <Block />
            <Block />
            <Block />
          </>,
        );
      });
      expect(storageAdds).toBe(1);
      await act(async () => root.unmount());
      expect(storageRemoves).toBe(1);
    } finally {
      scope.addEventListener = origAdd;
      scope.removeEventListener = origRemove;
      host.remove();
    }
  });

  test("chatDetailChoice caches JSON.parse when no hooks mounted and bounds unsaved/beforeVerbose", () => {
    const store = new Map<string, string>();
    scope.localStorage = {
      getItem: (key: string) => store.get(key) ?? null,
      setItem: (key: string, value: string) => store.set(key, value),
      removeItem: (key: string) => store.delete(key),
      clear: () => store.clear(),
    };
    setChatDetail("s-1", "thinking");

    let parseCalls = 0;
    const origParse = JSON.parse;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return origParse(...args);
    }) as typeof JSON.parse;
    try {
      // First read establishes rereadKey, subsequent 20 reads do 0 JSON.parse calls.
      expect(chatDetailOf("s-1")).toBe("thinking");
      const afterFirst = parseCalls;
      for (let i = 0; i < 20; i += 1) {
        expect(chatDetailOf("s-1")).toBe("thinking");
      }
      expect(parseCalls - afterFirst).toBe(0);

      // External storage mutation invalidates immediately.
      store.set("cmux.acpmux.detail", JSON.stringify({ "s-1": "verbose" }));
      expect(chatDetailOf("s-1")).toBe("verbose");
    } finally {
      JSON.parse = origParse;
    }

    // Bound unsaved & beforeVerbose when storage throws.
    scope.localStorage = {
      getItem: () => {
        throw new Error("blocked");
      },
      setItem: () => {
        throw new Error("blocked");
      },
      removeItem: () => {
        throw new Error("blocked");
      },
      clear: () => {},
    };
    for (let i = 0; i < 210; i += 1) {
      setChatDetail(`u-${i}`, "thinking");
      toggleVerbose(`u-${i}`);
    }
    expect(chatDetailOf("u-209")).toBe("verbose");
    // Toggling u-209 back restores its remembered pre-verbose level ("thinking"), while oldest u-0 was evicted.
    expect(toggleVerbose("u-209")).toBe("thinking");
    expect(toggleVerbose("u-0")).toBe("verbose");
  });

  test("chatDetailChoice stays fresh across read -> subscribe -> unsubscribe -> storage restore", async () => {
    const store = new Map<string, string>();
    scope.localStorage = {
      getItem: (key: string) => store.get(key) ?? null,
      setItem: (key: string, value: string) => store.set(key, value),
      removeItem: (key: string) => store.delete(key),
      clear: () => store.clear(),
    };
    const stateA = JSON.stringify({ "s-cycle": "messages" });
    const stateB = JSON.stringify({ "s-cycle": "verbose" });

    // 1. Listener-free read records storage value A.
    store.set("cmux.acpmux.detail", stateA);
    expect(chatDetailOf("s-cycle")).toBe("messages");
    expect(chatDetailOf("s-cycle")).toBe("messages");

    // 2. Another pane writes B, then first subscriber mounts and replaces `own` with B.
    store.set("cmux.acpmux.detail", stateB);
    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);
    let rendered: string | undefined;
    const Probe = () => {
      rendered = useChatDetail("s-cycle");
      return <span>{rendered}</span>;
    };
    try {
      await act(async () => {
        root.render(<Probe />);
      });
      expect(rendered).toBe("verbose");
      // 3. Last subscriber leaves.
      await act(async () => {
        root.unmount();
      });
    } finally {
      host.remove();
    }

    // 4. Another pane restores storage back to A; listener-free read must observe A (not stale B).
    store.set("cmux.acpmux.detail", stateA);
    expect(chatDetailOf("s-cycle")).toBe("messages");
  });

  test("messageMenu bounds knownForksAnyTurn in LRU order", () => {
    const snapWith = (sessionId: string, forksFlag?: boolean) =>
      ({
        sessionId,
        sessions: forksFlag === undefined ? [] : [{ sessionId, forksAnyTurn: forksFlag }],
        summary: { family: "unknown-harness" },
      }) as unknown as Parameters<typeof forksAnyTurn>[0];

    expect(forksAnyTurn(snapWith("hot", true))).toBe(true);
    expect(forksAnyTurn(snapWith("cold", true))).toBe(true);
    for (let i = 0; i < MAX_KNOWN_FORKS_ANY_TURN - 2; i += 1) {
      expect(forksAnyTurn(snapWith(`s-${i}`, true))).toBe(true);
    }
    // Promote "hot" via cached read before overflowing past MAX_KNOWN_FORKS_ANY_TURN.
    expect(forksAnyTurn(snapWith("hot"))).toBe(true);
    expect(forksAnyTurn(snapWith("overflow", true))).toBe(true);

    // "hot" was promoted -> still cached (true); "cold" was LRU -> evicted (falls back to false).
    expect(forksAnyTurn(snapWith("hot"))).toBe(true);
    expect(forksAnyTurn(snapWith("cold"))).toBe(false);
  });

  test("renderCall.renderId uses shared TextEncoder and LRU eviction", () => {
    const hot = "<div>hot-page</div>";
    const cold = "<div>cold-page</div>";
    const hotId = renderId(hot);
    const coldId = renderId(cold);
    expect(hotId).toMatch(/^r[0-9a-f]{8}/);
    expect(coldId).not.toBe(hotId);

    for (let i = 0; i < MAX_RENDER_IDS - 2; i += 1) {
      renderId(`<div>page-${i}</div>`);
    }
    // Promote hot before overflowing; should retain hot rather than clearing the entire cache.
    expect(renderId(hot)).toBe(hotId);
    renderId("<div>overflow</div>");

    const origEncode = TextEncoder.prototype.encode;
    let encodeCalls = 0;
    TextEncoder.prototype.encode = function (input?: string) {
      encodeCalls += 1;
      return origEncode.call(this, input);
    };
    try {
      // hot stayed cached -> 0 encodes; cold was evicted -> 1 encode.
      expect(renderId(hot)).toBe(hotId);
      expect(encodeCalls).toBe(0);
      expect(renderId(cold)).toBe(coldId);
      expect(encodeCalls).toBe(1);
    } finally {
      TextEncoder.prototype.encode = origEncode;
    }
  });

  test("stackEdge caches file header/body refs across 120Hz scroll frames", () => {
    const stack = dom.window.document.createElement("div");
    const file = dom.window.document.createElement("section");
    file.className = "cv-edit-diff";
    const header = dom.window.document.createElement("div");
    header.className = "cv-edit-diff__header";
    const body = dom.window.document.createElement("div");
    body.className = "cv-edit-diff__body";
    file.append(header, body);
    stack.append(file);
    dom.window.document.body.append(stack);

    let bodyTop = 60;
    header.getBoundingClientRect = () =>
      ({ top: 0, bottom: 40, left: 0, right: 300, width: 300, height: 40, x: 0, y: 0, toJSON() {} }) as DOMRect;
    body.getBoundingClientRect = () =>
      ({
        top: bodyTop,
        bottom: bodyTop + 200,
        left: 0,
        right: 300,
        width: 300,
        height: 200,
        x: 0,
        y: bodyTop,
        toJSON() {},
      }) as DOMRect;

    const frames: FrameRequestCallback[] = [];
    const origRaf = scope.requestAnimationFrame;
    const origCaf = scope.cancelAnimationFrame;
    scope.requestAnimationFrame = (cb: FrameRequestCallback) => {
      frames.push(cb);
      return frames.length;
    };
    scope.cancelAnimationFrame = () => {};

    const remove = installStackEdge(stack);
    try {
      // Initial frame collects entries once.
      frames.shift()?.(16);

      let qsaCalls = 0;
      const origQsa = stack.querySelectorAll.bind(stack);
      stack.querySelectorAll = ((sel: string) => {
        qsaCalls += 1;
        return origQsa(sel);
      }) as typeof stack.querySelectorAll;

      let qsCalls = 0;
      const origQs = file.querySelector.bind(file);
      file.querySelector = ((sel: string) => {
        qsCalls += 1;
        return origQs(sel);
      }) as typeof file.querySelector;

      // 15 scroll frames moving body under header -> 0 querySelectorAll / querySelector calls!
      for (let i = 0; i < 15; i += 1) {
        bodyTop = 40 - (i + 1) * 2;
        stack.dispatchEvent(new dom.window.Event("scroll"));
        frames.shift()?.(32 + i * 8);
      }
      expect(qsaCalls).toBe(0);
      expect(qsCalls).toBe(0);
      expect(body.style.getPropertyValue("--stack-under")).toBe("30px");
      expect(body.hasAttribute("data-under")).toBe(true);
    } finally {
      remove();
      scope.requestAnimationFrame = origRaf;
      scope.cancelAnimationFrame = origCaf;
      stack.remove();
    }
  });

  test("ComposerListLayer skips redundant two-step style calibration when rows filter without moving box", async () => {
    const wrapper = dom.window.document.createElement("div");
    const box = dom.window.document.createElement("div");
    wrapper.append(box);
    dom.window.document.body.append(wrapper);

    const boxRect = {
      left: 100,
      top: 400,
      right: 500,
      bottom: 480,
      width: 400,
      height: 80,
      x: 100,
      y: 400,
      toJSON() {},
    } as DOMRect;
    box.getBoundingClientRect = () => boxRect;

    const frames: FrameRequestCallback[] = [];
    const origRaf = scope.requestAnimationFrame;
    const origCaf = scope.cancelAnimationFrame;
    scope.requestAnimationFrame = (cb: FrameRequestCallback) => {
      frames.push(cb);
      return frames.length;
    };
    scope.cancelAnimationFrame = () => {};

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    try {
      await act(async () => {
        root.render(
          <ComposerListAnchor box={box}>
            <ComposerListLayer>
              <div className="test-list">
                <div>item 1</div>
              </div>
            </ComposerListLayer>
          </ComposerListAnchor>,
        );
      });

      const layer = wrapper.querySelector(".acpmux-composer-list-layer") as HTMLElement;
      expect(layer).not.toBeNull();
      // Simulate layer now aligned with boxRect.
      layer.getBoundingClientRect = () => boxRect;

      // Track style.width writes during row-filtering mutations while box does not move.
      let widthWrites = 0;
      let currentWidth = layer.style.width;
      Object.defineProperty(layer.style, "width", {
        configurable: true,
        get: () => currentWidth,
        set: (val: string) => {
          widthWrites += 1;
          currentWidth = val;
        },
      });

      const listEl = layer.querySelector(".test-list")!;
      for (let i = 0; i < 5; i += 1) {
        const row = dom.window.document.createElement("div");
        row.textContent = `filtered-${i}`;
        listEl.append(row);
        await Promise.resolve();
        while (frames.length) frames.shift()?.(16);
      }

      // Zero redundant two-step style.width writes when box stayed aligned!
      expect(widthWrites).toBe(0);
    } finally {
      scope.requestAnimationFrame = origRaf;
      scope.cancelAnimationFrame = origCaf;
      await act(async () => root.unmount());
      host.remove();
      wrapper.remove();
    }
  });

  test("gutterSelect caches getComputedStyle per element across multi-span rows", () => {
    const scroller = dom.window.document.createElement("div");
    const thread = dom.window.document.createElement("div");
    const row = dom.window.document.createElement("div");
    row.className = "acpmux-row";
    row.setAttribute("data-row-id", "r1");
    row.setAttribute("aria-posinset", "1");
    const wrapper = dom.window.document.createElement("div");
    // 25 text nodes sharing the same wrapper/row ancestors.
    for (let i = 0; i < 25; i += 1) {
      wrapper.append(dom.window.document.createTextNode(`token-${i} `));
    }
    row.append(wrapper);
    thread.append(row);
    scroller.append(thread);
    dom.window.document.body.append(scroller);

    scroller.getBoundingClientRect = () =>
      ({ left: 0, right: 800, top: 0, bottom: 600, width: 800, height: 600, x: 0, y: 0, toJSON() {} }) as DOMRect;
    row.getBoundingClientRect = () =>
      ({ left: 100, right: 700, top: 20, bottom: 60, width: 600, height: 40, x: 100, y: 20, toJSON() {} }) as DOMRect;

    const origCreateRange = dom.window.document.createRange.bind(dom.window.document);
    let rangesCreated = 0;
    dom.window.document.createRange = (() => {
      rangesCreated += 1;
      const r = origCreateRange();
      r.getClientRects = () =>
        [
          { left: 100, right: 300, top: 25, bottom: 45, width: 200, height: 20, x: 100, y: 25, toJSON() {} },
        ] as unknown as DOMRectList;
      return r;
    }) as typeof dom.window.document.createRange;

    let styleCalls = 0;
    const origStyle = scope.getComputedStyle as typeof dom.window.getComputedStyle;
    scope.getComputedStyle = ((el: Element, pseudo?: string | null) => {
      styleCalls += 1;
      return origStyle(el, pseudo);
    }) as typeof dom.window.getComputedStyle;

    const gutter = installGutterSelect(scroller, thread);
    try {
      // Press in the left gutter (x=20 < row.left=100) to invoke nearestCaretAtPoint once.
      scroller.dispatchEvent(
        new dom.window.MouseEvent("pointerdown", { bubbles: true, button: 0, clientX: 20, clientY: 10 }),
      );
      // 25 text nodes sharing 1 wrapper + 1 row:
      // Before: >= 25 * 3 = 75 getComputedStyle calls and 25 Range allocations.
      // After: <= 5 getComputedStyle calls (scroller + wrapper + row) and 1 Range allocation!
      expect(rangesCreated).toBeLessThanOrEqual(2);
      expect(styleCalls).toBeLessThanOrEqual(6);
    } finally {
      gutter.remove();
      dom.window.document.createRange = origCreateRange;
      scope.getComputedStyle = origStyle;
      scroller.remove();
    }
  });
});
