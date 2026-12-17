import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { compileFunction } from "node:vm";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ArtifactPanel } from "../src/agent-session/acpmux/conversation/ArtifactPanel";
import { useRenderFrame } from "../src/agent-session/acpmux/conversation/renderFrame";
import { settleReact } from "./support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const DOM_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "MessageEvent",
  "MouseEvent",
  "KeyboardEvent",
  "PointerEvent",
  "getComputedStyle",
  "localStorage",
  "innerWidth",
  "innerHeight",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "matchMedia",
  "location",
  "addEventListener",
  "removeEventListener",
  "IS_REACT_ACT_ENVIRONMENT",
];

function extractBootstrapScript(relativePath: string, pattern: RegExp): string {
  const source = readFileSync(new URL(relativePath, import.meta.url), "utf8");
  const docMatch = pattern.exec(source);
  if (!docMatch) throw new Error(`Missing bootstrap document in ${relativePath}`);
  const scriptMatch = /<script>([\s\S]*?)<\/script>/.exec(docMatch[1]!);
  if (!scriptMatch) throw new Error(`Missing inline script in ${relativePath}`);
  return scriptMatch[1]!;
}

afterEach(async () => {
  if (root) {
    act(() => root!.unmount());
    root = undefined;
  }
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

test("all three native artifact bootstraps stay in lockstep on 120 Hz coalesced sizing", () => {
  const pageSwift = extractBootstrapScript(
    "../../Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageArtifactFrame.swift",
    /static let document = Data\(#"""\n([\s\S]*?)\n\s*"""#\.utf8\)/,
  );
  const cefCpp = extractBootstrapScript(
    "../../Packages/macOS/CmuxNext/CEFShim/src/artifact_page.h",
    /kArtifactDocument\[\] = R"HTML\(([\s\S]*?)\)HTML"/,
  );
  const agentSwift = extractBootstrapScript(
    "../../Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneRenderFrame.swift",
    /static let artifactDocument = Data\(#"""\n([\s\S]*?)\n\s*"""#\.utf8\)/,
  );
  for (const [name, script] of [
    ["PageArtifactFrame.swift", pageSwift],
    ["artifact_page.h", cefCpp],
    ["AgentPaneRenderFrame.swift", agentSwift],
  ] as const) {
    expect(script, name).toContain("data.measureHeight !== false");
    expect(script, name).toContain("requestAnimationFrame");
    expect(script, name).toContain("lastHeight");
  }
});

test("deterministic 120 Hz artifact sizing benchmark: rAF coalescing, dedupe, and measureHeight:false", () => {
  const bootstrapScript = extractBootstrapScript(
    "../../Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageArtifactFrame.swift",
    /static let document = Data\(#"""\n([\s\S]*?)\n\s*"""#\.utf8\)/,
  );

  function runBootstrapBurst(measureHeight: boolean | undefined) {
    const messages: Array<{ type?: string; height?: number }> = [];
    const listeners = new Map<string, Set<(ev: unknown) => void>>();
    const rafQueue: Array<() => void> = [];
    let resizeObserversInstalled = 0;
    let observerCallback: (() => void) | undefined;
    let computedStyleCalls = 0;
    let rectCalls = 0;
    let currentHeight = 320;

    const children = Array.from({ length: 50 }, (_, idx) => ({
      getBoundingClientRect() {
        rectCalls += 1;
        return { height: 10, bottom: idx === 49 ? currentHeight : (idx + 1) * 6 };
      },
    }));

    const fakeDoc = {
      documentElement: {
        get scrollHeight() {
          return currentHeight;
        },
        clientHeight: 600,
        firstChild: null,
        insertBefore() {},
      },
      body: {
        get scrollHeight() {
          return currentHeight;
        },
        children,
      },
      head: {
        firstChild: null,
        insertBefore() {},
      },
      open() {},
      write() {},
      close() {},
      createElement() {
        return { textContent: "" };
      },
    };

    const parentHost = {
      postMessage(msg: { type?: string; height?: number }) {
        messages.push(msg);
      },
    };

    const fakeWindow: Record<string, unknown> = {
      scrollY: 0,
      navigator: {},
      addEventListener(type: string, fn: (ev: unknown) => void) {
        let set = listeners.get(type);
        if (!set) {
          set = new Set();
          listeners.set(type, set);
        }
        set.add(fn);
      },
      removeEventListener(type: string, fn: (ev: unknown) => void) {
        listeners.get(type)?.delete(fn);
      },
    };

    class FakeResizeObserver {
      constructor(cb: () => void) {
        resizeObserversInstalled += 1;
        observerCallback = cb;
      }
      observe() {}
    }

    const runner = compileFunction(bootstrapScript, [
      "window",
      "parent",
      "document",
      "ResizeObserver",
      "getComputedStyle",
      "requestAnimationFrame",
      "addEventListener",
      "removeEventListener",
    ]);
    runner(
      fakeWindow,
      parentHost,
      fakeDoc,
      FakeResizeObserver,
      () => {
        computedStyleCalls += 1;
        return { marginBottom: "0", paddingBottom: "0" };
      },
      (cb: () => void) => {
        rafQueue.push(cb);
        return rafQueue.length;
      },
      fakeWindow.addEventListener,
      fakeWindow.removeEventListener,
    );

    expect(messages).toEqual([{ type: "cmux-render-ready" }]);

    // Deliver the cmux-render payload.
    for (const fn of [...(listeners.get("message") ?? [])]) {
      fn({
        source: parentHost,
        data: {
          type: "cmux-render",
          html: "<div>artifact</div>",
          css: "",
          ...(measureHeight === undefined ? {} : { measureHeight }),
        },
      });
    }

    // Simulate 120 display frames (1 second at 120 Hz): each frame fires 4 synchronous
    // ResizeObserver callbacks (documentElement + body, 2 layout mutations per frame),
    // while document height only actually changes on 1 of every 4 frames.
    for (let frame = 0; frame < 120; frame++) {
      if (frame % 4 === 0) currentHeight += 8;
      if (observerCallback) {
        observerCallback();
        observerCallback();
        observerCallback();
        observerCallback();
      }
      const pending = rafQueue.splice(0, rafQueue.length);
      for (const cb of pending) cb();
    }

    const sizePosts = messages.filter((m) => m.type === "cmux-render-size");
    return {
      resizeObserversInstalled,
      computedStyleCalls,
      rectCalls,
      sizePosts: sizePosts.length,
      lastPostedHeight: sizePosts.at(-1)?.height,
    };
  }

  // Baseline (pre-fix behavior): 1 initial size() + 480 uncoalesced observer callbacks = 481 layout reads & 481 posts.
  const baselineLayoutPasses = 1 + 120 * 4;
  const baselineRectCalls = baselineLayoutPasses * 50;
  const baselineSizePosts = baselineLayoutPasses;

  const inlineResult = runBootstrapBurst(undefined);
  const panelResult = runBootstrapBurst(false);

  console.info(
    `artifact-frame 120Hz burst (120 frames, 50 children, 4 RO callbacks/frame): ` +
      `before(sync)=${baselineLayoutPasses} layouts / ${baselineRectCalls} rects / ${baselineSizePosts} posts | ` +
      `after(inline rAF+dedupe)=${inlineResult.computedStyleCalls} layouts / ${inlineResult.rectCalls} rects / ${inlineResult.sizePosts} posts | ` +
      `after(panel measureHeight=false)=${panelResult.computedStyleCalls} layouts / ${panelResult.rectCalls} rects / ${panelResult.sizePosts} posts`,
  );

  // Inline preview (default measureHeight: true): 1 initial + 1 per rAF frame = 121 layout passes (-74.8%),
  // and only 31 distinct heights posted (1 initial + 30 changes, -93.6% IPC).
  expect(inlineResult.resizeObserversInstalled).toBe(1);
  expect(inlineResult.computedStyleCalls).toBe(121);
  expect(inlineResult.rectCalls).toBe(121 * 50);
  expect(inlineResult.sizePosts).toBe(31);
  expect(inlineResult.lastPostedHeight).toBe(320 + 30 * 8);

  // Side panel (measureHeight: false): 0 ResizeObservers, 0 forced layouts, 0 size IPC messages (-100%).
  expect(panelResult.resizeObserversInstalled).toBe(0);
  expect(panelResult.computedStyleCalls).toBe(0);
  expect(panelResult.rectCalls).toBe(0);
  expect(panelResult.sizePosts).toBe(0);
});

test("ArtifactPanel sends measureHeight:false and skips height re-renders on cmux-render-size bursts", () => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "cmux-page://cmux.agent/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  for (const key of DOM_KEYS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    MessageEvent: win.MessageEvent,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    PointerEvent: win.MouseEvent,
    getComputedStyle: win.getComputedStyle,
    localStorage: {
      getItem: () => null,
      setItem: () => {},
      removeItem: () => {},
      clear: () => {},
    },
    innerWidth: 1000,
    innerHeight: 800,
    requestAnimationFrame: (fn: () => void) => {
      fn();
      return 1;
    },
    cancelAnimationFrame: () => {},
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
    location: win.location,
    addEventListener: win.addEventListener.bind(win),
    removeEventListener: win.removeEventListener.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  // Track renders of a direct useRenderFrame consumer with measureHeight:false vs true.
  let panelRenders = 0;
  let inlineRenders = 0;
  const postedToPanel: unknown[] = [];
  const postedToInline: unknown[] = [];

  function Probe({ measureHeight, onRender }: { measureHeight?: boolean; onRender(): void }) {
    onRender();
    const { frame, height } = useRenderFrame(
      "<p>hello</p>",
      measureHeight === undefined ? undefined : { measureHeight },
    );
    return <iframe ref={frame} data-height={height} title={measureHeight === false ? "panel" : "inline"} />;
  }

  root = createRoot(win.document.getElementById("root")!);
  act(() => {
    root!.render(
      <>
        <Probe measureHeight={false} onRender={() => (panelRenders += 1)} />
        <Probe onRender={() => (inlineRenders += 1)} />
        <ArtifactPanel artifact={{ kind: "html", lang: "html", code: "<p>static</p>" }} onClose={() => undefined} />
      </>,
    );
  });

  const iframes = [...win.document.querySelectorAll("iframe")];
  expect(iframes.length).toBeGreaterThanOrEqual(3);
  const [panelFrame, inlineFrame, artifactPanelFrame] = iframes;

  const panelTarget = { postMessage: (msg: unknown) => postedToPanel.push(msg) };
  const inlineTarget = { postMessage: (msg: unknown) => postedToInline.push(msg) };
  const artifactPanelPosted: unknown[] = [];
  const artifactPanelTarget = { postMessage: (msg: unknown) => artifactPanelPosted.push(msg) };

  Object.defineProperty(panelFrame!, "contentWindow", { value: panelTarget, configurable: true });
  Object.defineProperty(inlineFrame!, "contentWindow", { value: inlineTarget, configurable: true });
  Object.defineProperty(artifactPanelFrame!, "contentWindow", { value: artifactPanelTarget, configurable: true });

  act(() => {
    win.dispatchEvent(
      new win.MessageEvent("message", {
        data: { type: "cmux-render-ready" },
        source: panelTarget as unknown as Window,
        origin: "null",
      }),
    );
    win.dispatchEvent(
      new win.MessageEvent("message", {
        data: { type: "cmux-render-ready" },
        source: inlineTarget as unknown as Window,
        origin: "null",
      }),
    );
    win.dispatchEvent(
      new win.MessageEvent("message", {
        data: { type: "cmux-render-ready" },
        source: artifactPanelTarget as unknown as Window,
        origin: "null",
      }),
    );
  });

  expect((postedToPanel[0] as Record<string, unknown>).measureHeight).toBe(false);
  expect("measureHeight" in (postedToInline[0] as Record<string, unknown>)).toBe(false);
  expect((artifactPanelPosted[0] as Record<string, unknown>).measureHeight).toBe(false);

  const panelRendersBefore = panelRenders;
  const inlineRendersBefore = inlineRenders;

  // Burst 120 height messages (repeated identical heights + distinct heights).
  act(() => {
    for (let i = 0; i < 120; i++) {
      const h = 200 + Math.floor(i / 40) * 50; // only 3 distinct heights: 200, 250, 300
      win.dispatchEvent(
        new win.MessageEvent("message", {
          data: { type: "cmux-render-size", height: h },
          source: panelTarget as unknown as Window,
          origin: "null",
        }),
      );
      win.dispatchEvent(
        new win.MessageEvent("message", {
          data: { type: "cmux-render-size", height: h },
          source: inlineTarget as unknown as Window,
          origin: "null",
        }),
      );
    }
  });

  expect(panelRenders - panelRendersBefore).toBe(0);
  expect(inlineRenders - inlineRendersBefore).toBe(1); // React batches state updates in act()
  expect(inlineFrame!.getAttribute("data-height")).toBe("300");
});
