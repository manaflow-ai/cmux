// l10n-allow-file: synthetic performance and cache-bound test fixtures, not shipped UI.
// Wave 43 120Hz frame-smoothness & RAM-bound verification:
// - ui/glass/hostGlass.ts: zero-JSON.stringify steady frames, guarded DOM writes, passive resize
// - ui/liveBackground/liveBackground.ts: hoisted MediaQueryList handles (zero matchMedia/frame) + passive rAF resize
// - ui/hoverMarquee.ts: two-phase read-before-write batching in start() and stop()
// - localStorage JSON.parse memoization: mentionItems, harnessHealthNoticeModel, modelPickerLayout, pages/files/store
// - Bounded LRU RAM caches: cloudV2Place (moves/chats) and draftStash (stacks/changes)
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;

function installDom(html = "<!doctype html><html><body><div id='root'></div></body></html>") {
  dom = new JSDOM(html, { url: "http://localhost/", pretendToBeVisual: true });
  const win = dom.window as unknown as Window & typeof globalThis;
  const keys = [
    "window",
    "document",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "Event",
    "MouseEvent",
    "MutationObserver",
    "ResizeObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "localStorage",
  ] as const;
  for (const key of keys) {
    if (!saved.has(key)) saved.set(key, scope[key]);
  }
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    MutationObserver: win.MutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    localStorage: win.localStorage,
  });
  return { win, doc: win.document };
}

afterEach(() => {
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

function makeControllableRaf(win: Window & typeof globalThis) {
  let nextId = 1;
  const callbacks = new Map<number, FrameRequestCallback>();
  const requestAnimationFrame = (cb: FrameRequestCallback) => {
    const id = nextId++;
    callbacks.set(id, cb);
    return id;
  };
  const cancelAnimationFrame = (id: number) => {
    callbacks.delete(id);
  };
  win.requestAnimationFrame = requestAnimationFrame;
  win.cancelAnimationFrame = cancelAnimationFrame;
  scope.requestAnimationFrame = requestAnimationFrame;
  scope.cancelAnimationFrame = cancelAnimationFrame;
  return {
    pendingCount: () => callbacks.size,
    flush: (now = 16) => {
      const batch = Array.from(callbacks.values());
      callbacks.clear();
      for (const cb of batch) cb(now);
    },
  };
}

describe("Wave 43: hostGlass zero-stringify steady frames & passive resize", () => {
  test("steady rAF frames issue zero JSON.stringify calls and register passive resize listeners", async () => {
    const { win, doc } = installDom(
      `<!doctype html><html data-cmux-see-through data-host-glass-engines="all"><body>
        <div id="menu" data-host-glass="popover" style="width:200px;height:120px;border-radius:12px;"></div>
      </body></html>`,
    );
    const raf = makeControllableRaf(win);
    class MockRO {
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    win.ResizeObserver = MockRO as unknown as typeof ResizeObserver;
    scope.ResizeObserver = MockRO;

    const menu = doc.getElementById("menu")!;
    menu.getBoundingClientRect = () =>
      ({ x: 20, y: 30, left: 20, top: 30, right: 220, bottom: 150, width: 200, height: 120, toJSON() {} }) as DOMRect;

    const resizeOpts: unknown[] = [];
    const origAdd = win.addEventListener.bind(win);
    win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
      if (type === "resize") resizeOpts.push(options);
      return origAdd(type, listener, options as AddEventListenerOptions);
    }) as typeof win.addEventListener;

    const origStringify = JSON.stringify;
    let stringifyCalls = 0;
    JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
      stringifyCalls += 1;
      return origStringify(...args);
    }) as typeof JSON.stringify;

    const posts: number[] = [];
    try {
      const { reportHostGlass } = await import("../src/ui/glass/hostGlass");
      const stop = reportHostGlass(doc, (surfaces) => {
        posts.push(surfaces.length);
        return Promise.resolve();
      });

      // Flush 15 frames (past HOST_GLASS_HOLD_FRAMES and STABLE_FRAMES) with stationary geometry.
      for (let i = 1; i <= 15; i += 1) {
        raf.flush(i * 8);
      }

      // Trigger resize bursts and flush more steady frames.
      stringifyCalls = 0;
      for (let i = 0; i < 10; i += 1) {
        win.dispatchEvent(new win.Event("resize"));
        raf.flush(200 + i * 8);
      }

      expect(posts.length).toBeGreaterThanOrEqual(1);
      expect(stringifyCalls).toBe(0);
      expect(resizeOpts.some((opt) => (opt as AddEventListenerOptions)?.passive === true)).toBe(true);
      stop();
    } finally {
      JSON.stringify = origStringify;
    }
  });
});

describe("Wave 43: liveBackground hoisted MediaQueryList & passive rAF resize", () => {
  test("calls matchMedia only twice on install (zero per-frame calls) and coalesces resize bursts into one rAF", async () => {
    const { win, doc } = installDom();
    const raf = makeControllableRaf(win);

    let matchMediaCalls = 0;
    win.matchMedia = ((query: string) => {
      matchMediaCalls += 1;
      return { matches: false, media: query } as MediaQueryList;
    }) as typeof win.matchMedia;

    const resizeOpts: unknown[] = [];
    const origAdd = win.addEventListener.bind(win);
    win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
      if (type === "resize") resizeOpts.push(options);
      return origAdd(type, listener, options as AddEventListenerOptions);
    }) as typeof win.addEventListener;

    let drawCalls = 0;
    const fakeGl = {
      VERTEX_SHADER: 0x8b31,
      FRAGMENT_SHADER: 0x8b30,
      COMPILE_STATUS: 0x8b81,
      LINK_STATUS: 0x8b82,
      ARRAY_BUFFER: 0x8892,
      STATIC_DRAW: 0x88e4,
      FLOAT: 0x1406,
      TRIANGLES: 0x0004,
      createShader: () => ({}),
      shaderSource: () => {},
      compileShader: () => {},
      getShaderParameter: () => true,
      createProgram: () => ({}),
      attachShader: () => {},
      bindAttribLocation: () => {},
      linkProgram: () => {},
      getProgramParameter: () => true,
      useProgram: () => {},
      createBuffer: () => ({}),
      bindBuffer: () => {},
      bufferData: () => {},
      getAttribLocation: () => 0,
      enableVertexAttribArray: () => {},
      vertexAttribPointer: () => {},
      getUniformLocation: () => ({}),
      viewport: () => {},
      uniform1f: () => {},
      uniform2f: () => {},
      uniform3f: () => {},
      drawArrays: () => {
        drawCalls += 1;
      },
      getExtension: () => null,
    };
    Object.defineProperty(win.HTMLCanvasElement.prototype, "getContext", {
      configurable: true,
      value: () => fakeGl,
    });

    const { installLiveBackground } = await import("../src/ui/liveBackground/liveBackground");
    const bg = installLiveBackground(doc, "aurora")!;
    expect(bg).not.toBeNull();
    // Exactly 2 hoisted matchMedia calls at install time.
    expect(matchMediaCalls).toBe(2);

    // Run 60 animation frames: ZERO additional matchMedia allocations!
    for (let i = 1; i <= 60; i += 1) {
      raf.flush(i * 40);
    }
    expect(matchMediaCalls).toBe(2);
    expect(bg.frames()).toBeGreaterThan(10);

    // Pause loop via hidden, then fire 30 resize events: coalesced into 1 draw on next rAF.
    Object.defineProperty(doc, "hidden", { configurable: true, value: true });
    doc.dispatchEvent(new win.Event("visibilitychange"));
    const drawsBeforeResize = drawCalls;
    for (let i = 0; i < 30; i += 1) {
      win.dispatchEvent(new win.Event("resize"));
    }
    expect(drawCalls).toBe(drawsBeforeResize);
    raf.flush(5000);
    expect(drawCalls).toBe(drawsBeforeResize + 1);
    expect(resizeOpts.some((opt) => (opt as AddEventListenerOptions)?.passive === true)).toBe(true);

    bg.uninstall();
  });
});

describe("Wave 43: hoverMarquee two-phase read-before-write batching", () => {
  test("batches all scrollWidth reads before dataset/animate writes in start() and all getComputedStyle reads before cancel/animate writes in stop()", async () => {
    const { win, doc } = installDom();
    win.matchMedia = (() => ({ matches: false })) as never;

    const target = doc.createElement("div");
    doc.body.appendChild(target);
    const ops: string[] = [];
    const lines: HTMLElement[] = [];

    for (let i = 0; i < 6; i += 1) {
      const line = doc.createElement("span");
      target.appendChild(line);
      Object.defineProperty(line, "scrollWidth", {
        configurable: true,
        get() {
          ops.push(`read:width:${i}`);
          return 240;
        },
      });
      Object.defineProperty(line, "clientWidth", { configurable: true, value: 100 });
      line.animate = (() => {
        ops.push(`write:animate:${i}`);
        return {
          cancel() {
            ops.push(`write:cancel:${i}`);
          },
          onfinish: null,
        } as unknown as Animation;
      }) as HTMLElement["animate"];
      lines.push(line);
    }

    const origGetComputedStyle = win.getComputedStyle.bind(win);
    win.getComputedStyle = ((el: Element, pseudo?: string | null) => {
      const idx = lines.indexOf(el as HTMLElement);
      if (idx >= 0) {
        ops.push(`read:style:${idx}`);
        return { textIndent: "-40px" } as CSSStyleDeclaration;
      }
      return origGetComputedStyle(el, pseudo);
    }) as typeof win.getComputedStyle;

    const { attachHoverMarquee } = await import("../src/ui/hoverMarquee");
    const detach = attachHoverMarquee(target, () => lines);

    // Phase 1/2 check on pointerenter (start)
    ops.length = 0;
    target.dispatchEvent(new win.MouseEvent("pointerenter"));
    const startFirstWrite = ops.findIndex((o) => o.startsWith("write:"));
    let startLastRead = -1;
    for (let i = ops.length - 1; i >= 0; i -= 1) {
      if (ops[i]!.startsWith("read:")) {
        startLastRead = i;
        break;
      }
    }
    expect(startFirstWrite).toBeGreaterThan(0);
    expect(startLastRead).toBeLessThan(startFirstWrite);

    // Phase 1/2 check on pointerleave (animated stop)
    ops.length = 0;
    target.dispatchEvent(new win.MouseEvent("pointerleave"));
    const stopFirstWrite = ops.findIndex((o) => o.startsWith("write:"));
    let stopLastRead = -1;
    for (let i = ops.length - 1; i >= 0; i -= 1) {
      if (ops[i]!.startsWith("read:")) {
        stopLastRead = i;
        break;
      }
    }
    expect(stopFirstWrite).toBeGreaterThan(0);
    expect(stopLastRead).toBeLessThan(stopFirstWrite);

    detach();
  });
});

describe("Wave 43: localStorage JSON.parse memoization & redundant write elimination", () => {
  test("mentionItems, harnessHealthNoticeModel, and modelPickerLayout skip repeated JSON.parse and unchanged setItem writes", async () => {
    const { win } = installDom();
    const {
      MAX_RECENT_MENTION_SCOPES,
      loadRecentMentionPaths,
      recentMentionCacheSizeForTests,
      rememberMentionPath,
      resetRecentMentionCacheForTests,
    } = await import("../src/agent-session/acpmux/mentionItems");
    const { skip, skipped } = await import("../src/agent-session/acpmux/harnessHealthNoticeModel");
    const { cloudPickerFloor, rememberLocalPickerHeight } =
      await import("../src/agent-session/acpmux/modelPickerLayout");
    resetRecentMentionCacheForTests();

    let parseCalls = 0;
    const origParse = JSON.parse;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return origParse(...args);
    }) as typeof JSON.parse;

    let setItemCalls = 0;
    const origSetItem = win.Storage.prototype.setItem;
    win.Storage.prototype.setItem = function (key: string, value: string) {
      setItemCalls += 1;
      return origSetItem.call(this, key, value);
    };

    try {
      // 1. mentionItems: 1 write + 50 reads -> 0 JSON.parse calls after write, bounded LRU scope cache.
      rememberMentionPath("scope-a", { kind: "file", key: "f", path: "src/app.ts", name: [], dir: [] });
      const setsAfterFirst = setItemCalls;
      // Remembering same top item is a no-op (0 extra setItem calls).
      rememberMentionPath("scope-a", { kind: "file", key: "f", path: "src/app.ts", name: [], dir: [] });
      expect(setItemCalls).toBe(setsAfterFirst);

      parseCalls = 0;
      for (let i = 0; i < 50; i += 1) {
        const recents = loadRecentMentionPaths("scope-a");
        expect(recents).toEqual([{ kind: "file", path: "src/app.ts" }]);
      }
      expect(parseCalls).toBe(0);

      // Verify scope cache LRU bound.
      for (let i = 0; i < MAX_RECENT_MENTION_SCOPES + 25; i += 1) {
        loadRecentMentionPaths(`scope-lru-${i}`);
      }
      expect(recentMentionCacheSizeForTests()).toBe(MAX_RECENT_MENTION_SCOPES);

      // 2. harnessHealthNoticeModel.skipped(): 50 reads -> 0 JSON.parse calls.
      skip("claude", "2.0.0");
      parseCalls = 0;
      const firstRef = skipped();
      for (let i = 0; i < 50; i += 1) {
        expect(skipped()).toBe(firstRef);
      }
      expect(firstRef.claude).toBe("2.0.0");
      expect(parseCalls).toBe(0);

      // 3. modelPickerLayout: repeated rememberLocalPickerHeight with same rounded height skips setItem.
      const beforeHeightSets = setItemCalls;
      rememberLocalPickerHeight(420.2);
      rememberLocalPickerHeight(420.4);
      rememberLocalPickerHeight(419.8);
      expect(setItemCalls).toBe(beforeHeightSets + 1);
      expect(cloudPickerFloor()).toBe(420);
    } finally {
      JSON.parse = origParse;
      win.Storage.prototype.setItem = origSetItem;
      resetRecentMentionCacheForTests();
    }
  });
});

describe("Wave 43: Bounded LRU RAM caches (cloudV2Place & draftStash)", () => {
  test("cloudV2Place bounds chats and settled moves to MAX_CLOUD_V2_SESSIONS while preserving active moves", async () => {
    const {
      MAX_CLOUD_V2_SESSIONS,
      cloudV2MoveOf,
      cloudV2PlaceCacheSizesForTests,
      resetCloudV2Place,
      setCloudV2Chat,
      setCloudV2Move,
    } = await import("../src/agent-session/acpmux/cloudV2Place");
    resetCloudV2Place();

    setCloudV2Move("active-move", { kind: "move", state: "moving", startedMs: 1 });
    for (let i = 0; i < MAX_CLOUD_V2_SESSIONS + 60; i += 1) {
      setCloudV2Chat(`chat-${i}`, { onBridge: true });
      setCloudV2Move(`failed-${i}`, { kind: "move", state: "failed", startedMs: i });
    }

    const sizes = cloudV2PlaceCacheSizesForTests();
    expect(sizes.chats).toBe(MAX_CLOUD_V2_SESSIONS);
    expect(sizes.moves).toBe(MAX_CLOUD_V2_SESSIONS);
    // In-flight moving session was never evicted.
    expect(cloudV2MoveOf("active-move")?.state).toBe("moving");
    resetCloudV2Place();
  });

  test("draftStash bounds stacks and changes maps to MAX_STASH_CHATS while protecting in-flight refreshStash reads", async () => {
    const {
      MAX_STASH_CHATS,
      draftStashCacheSizesForTests,
      refreshStash,
      resetStashForTests,
      setStashTransport,
      stashDraft,
      stashedNow,
    } = await import("../src/agent-session/acpmux/composer/draftStash");
    resetStashForTests();

    let resolveDelayedRead!: (value: unknown) => void;
    let listCallsForTarget = 0;
    setStashTransport({
      list: (chat) => {
        if (chat === "delayed-chat") {
          listCallsForTarget += 1;
          if (listCallsForTarget === 1) {
            return new Promise((resolve) => {
              resolveDelayedRead = resolve;
            });
          }
          return Promise.resolve({
            drafts: [{ id: "d-fresh", text: "fresh-draft", at: 2, attachments: [] }],
          });
        }
        return Promise.resolve({ drafts: [] });
      },
      push: async (_chat, text) => ({ draft: { id: `d-${text}`, text, at: Date.now(), attachments: [] } }),
      get: async () => undefined,
      drop: async () => true,
      move: async () => ({}),
    });

    // Start a list read for delayed-chat, then stash a draft and overflow the cache with > MAX_STASH_CHATS other chats.
    const inFlightRead = refreshStash("delayed-chat");
    await stashDraft("delayed-chat", "fresh-draft", []);
    for (let i = 0; i < MAX_STASH_CHATS + 40; i += 1) {
      await stashDraft(`stash-chat-${i}`, `draft-${i}`, []);
    }

    // Delayed empty reply must NOT overwrite delayed-chat's fresh stash; it detects the change and re-reads.
    resolveDelayedRead({ drafts: [] });
    await inFlightRead;
    expect(listCallsForTarget).toBe(2);
    expect(stashedNow("delayed-chat").map((d) => d.text)).toEqual(["fresh-draft"]);

    // Once no read is in flight, both caches stay strictly bounded after one more stash.
    await stashDraft("stash-chat-final", "final", []);
    const sizes = draftStashCacheSizesForTests();
    expect(sizes.stacks).toBe(MAX_STASH_CHATS);
    expect(sizes.changes).toBe(MAX_STASH_CHATS);
    resetStashForTests();
  });
});
