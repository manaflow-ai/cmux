// l10n-allow-file: regression test fixtures, not shipped UI.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act, Profiler } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

type ROEntry = { target: Element; contentRect: DOMRectReadOnly };
type ResizeHarness = {
  trigger: (targets: Element[], rectOverride?: DOMRect) => void;
};

function makeRect(x: number, y: number, w: number, h: number): DOMRect {
  return {
    x,
    y,
    left: x,
    top: y,
    right: x + w,
    bottom: y + h,
    width: w,
    height: h,
    toJSON() {
      return {};
    },
  } as DOMRect;
}

function installJsdomDom(html = `<div id="root"></div>`) {
  const dom = new JSDOM(`<!doctype html><html><body>${html}</body></html>`, {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole: new VirtualConsole(),
  });
  const w = dom.window as unknown as Record<string, unknown>;
  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "HTMLButtonElement",
    "HTMLDivElement",
    "HTMLTextAreaElement",
    "DOMRect",
    "ResizeObserver",
    "IntersectionObserver",
    "MutationObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "matchMedia",
    "localStorage",
    "IS_REACT_ACT_ENVIRONMENT",
  ];
  const saved = keys.map((k) => [k, k in scope, scope[k]] as const);
  for (const k of keys) {
    if (k in w) scope[k] = w[k];
  }
  scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  scope.requestAnimationFrame = (cb: FrameRequestCallback) => {
    cb(0);
    return 1;
  };
  scope.cancelAnimationFrame = () => {};
  scope.matchMedia = () => ({
    matches: false,
    media: "",
    onchange: null,
    addListener() {},
    removeListener() {},
    addEventListener() {},
    removeEventListener() {},
    dispatchEvent() {
      return false;
    },
  });
  scope.IntersectionObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  scope.IS_REACT_ACT_ENVIRONMENT = true;
  w.requestAnimationFrame = scope.requestAnimationFrame;
  w.cancelAnimationFrame = scope.cancelAnimationFrame;
  w.IntersectionObserver = scope.IntersectionObserver;
  w.matchMedia = scope.matchMedia;
  return {
    dom,
    setHidden(hidden: boolean) {
      Object.defineProperty(dom.window.document, "hidden", { configurable: true, get: () => hidden });
      Object.defineProperty(dom.window.document, "visibilityState", {
        configurable: true,
        get: () => (hidden ? "hidden" : "visible"),
      });
      dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
    },
    restore: () => teardownDom(saved, { scope }),
  };
}

function installResizeHarness(): ResizeHarness {
  const instances = new Set<{ cb: ResizeObserverCallback; targets: Set<Element> }>();
  class FakeRO {
    private rec: { cb: ResizeObserverCallback; targets: Set<Element> };
    constructor(cb: ResizeObserverCallback) {
      this.rec = { cb, targets: new Set() };
      instances.add(this.rec);
    }
    observe(target: Element) {
      this.rec.targets.add(target);
    }
    unobserve(target: Element) {
      this.rec.targets.delete(target);
    }
    disconnect() {
      this.rec.targets.clear();
      instances.delete(this.rec);
    }
  }
  (globalThis as Record<string, unknown>).ResizeObserver = FakeRO;
  (window as unknown as Record<string, unknown>).ResizeObserver = FakeRO;
  return {
    trigger(targets: Element[], rectOverride?: DOMRect) {
      for (const inst of Array.from(instances)) {
        const entries: ROEntry[] = [];
        for (const t of targets) {
          if (inst.targets.has(t)) {
            entries.push({ target: t, contentRect: rectOverride ?? t.getBoundingClientRect() });
          }
        }
        if (entries.length > 0) {
          inst.cb(entries as unknown as ResizeObserverEntry[], {} as ResizeObserver);
        }
      }
    },
  };
}

describe("Wave 26 zero-shift TextPreview, FramesDock, QuestionCard, artifacts DiffLines, and feed DiffLines", () => {
  let cleanup: (() => Promise<void> | void) | undefined;

  afterEach(async () => {
    const fn = cleanup;
    cleanup = undefined;
    await fn?.();
  });

  test("TextPreview defers hidden ResizeObserver viewport updates and flushes synchronously on visibility return", async () => {
    const env = installJsdomDom();
    const harness = installResizeHarness();
    const { TextPreview } = await import("../src/pages/artifacts/TextPreview");

    let scrollerHeight = 200;
    const origCH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    Object.defineProperty(HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.classList?.contains("artifacts-text") ? scrollerHeight : 200;
      },
    });

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origCH) Object.defineProperty(HTMLElement.prototype, "clientHeight", origCH);
      await env.restore();
    };

    const lines = Array.from({ length: 80 }, (_, i) => `line ${i + 1}`);
    let commits = 0;
    act(() => {
      root = createRoot(mount);
      root.render(
        <Profiler
          id="text-preview"
          onRender={() => {
            commits += 1;
          }}
        >
          <TextPreview lines={lines} trailingNewline={false} />
        </Profiler>,
      );
    });

    const scroller = mount.querySelector<HTMLElement>(".artifacts-text")!;
    expect(scroller).not.toBeNull();
    const commitsBeforeHidden = commits;

    // Hide page and resize viewport while hidden: must NOT commit while hidden.
    env.setHidden(true);
    scrollerHeight = 640;
    act(() => {
      harness.trigger([scroller], makeRect(0, 0, 500, 640));
    });
    expect(commits).toBe(commitsBeforeHidden);

    // Returning visibility flushes the deferred viewport height update synchronously.
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      env.setHidden(false);
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(commits).toBeGreaterThan(commitsBeforeHidden);
  });

  test("FramesDock defers hidden pane resize fit and flushes synchronously on visibility return", async () => {
    const env = installJsdomDom();
    const harness = installResizeHarness();
    const { FRAMES_PREVIEW_KEY, resetChatDisplayForTests, setChatDisplay } =
      await import("../src/agent-session/acpmux/chatDisplay");
    const { FramesDock } = await import("../src/agent-session/acpmux/liveFrames/FramesDock");

    setChatDisplay({ [FRAMES_PREVIEW_KEY]: true });
    let layerWidth = 600;
    let layerHeight = 400;
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList?.contains("acpmux-frames-dock-layer")) return makeRect(0, 0, layerWidth, layerHeight);
      return origRect.call(this);
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      resetChatDisplayForTests();
      HTMLElement.prototype.getBoundingClientRect = origRect;
      await env.restore();
    };

    const latest = async () => ({
      seq: 1,
      frame: { seq: 1, src: "data:image/png;base64,iVBORw0KGgo=", alt: "Preview frame", at: 1000 },
    });

    let commits = 0;
    await act(async () => {
      root = createRoot(mount);
      root.render(
        <Profiler
          id="frames-dock"
          onRender={() => {
            commits += 1;
          }}
        >
          <FramesDock pane="pane-wave26" latest={latest as never} working={false} />
        </Profiler>,
      );
      for (let i = 0; i < 20 && !mount.querySelector(".acpmux-frames-dock-layer"); i += 1) {
        await new Promise<void>((resolve) => queueMicrotask(resolve));
      }
    });

    const layer = mount.querySelector<HTMLElement>(".acpmux-frames-dock-layer")!;
    expect(layer).not.toBeNull();
    const commitsBeforeHidden = commits;

    // Hide page and resize pane while hidden: must NOT dispatch fit while hidden.
    env.setHidden(true);
    layerWidth = 900;
    layerHeight = 620;
    act(() => {
      harness.trigger([layer], makeRect(0, 0, 900, 620));
    });
    expect(commits).toBe(commitsBeforeHidden);

    // Visibility return flushes deferred pane fit synchronously.
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      env.setHidden(false);
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(commits).toBeGreaterThan(commitsBeforeHidden);
  });

  test("QuestionCard OtherOption textarea defers hidden resize height recalculation and syncs on visibility return", async () => {
    const env = installJsdomDom();
    const harness = installResizeHarness();
    const { QuestionCard } = await import("../src/agent-session/acpmux/question/QuestionCard");

    let taWidth = 260;
    let taScrollH = 44;
    const origCW = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origSH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "scrollHeight");
    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        return this.tagName === "TEXTAREA" ? taWidth : 400;
      },
    });
    Object.defineProperty(HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        return this.tagName === "TEXTAREA" ? taScrollH : 40;
      },
    });

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origCW) Object.defineProperty(HTMLElement.prototype, "clientWidth", origCW);
      if (origSH) Object.defineProperty(HTMLElement.prototype, "scrollHeight", origSH);
      await env.restore();
    };

    const fs = await import("node:fs");
    const { fileURLToPath } = await import("node:url");
    const fixturePath = fileURLToPath(
      new URL(
        "../../Packages/Shared/CmuxAgentQuestion/Sources/CmuxAgentQuestion/Fixtures/pending-with-preview.json",
        import.meta.url,
      ),
    );
    const question = JSON.parse(fs.readFileSync(fixturePath, "utf8"));

    act(() => {
      root = createRoot(mount);
      root.render(<QuestionCard question={question as never} onReply={() => {}} />);
    });

    const otherBtn = Array.from(mount.querySelectorAll<HTMLButtonElement>("button")).find((b) =>
      b.className.includes("acpmux-question-other"),
    );
    expect(otherBtn).not.toBeNull();
    act(() => {
      otherBtn!.click();
    });

    const ta = mount.querySelector<HTMLTextAreaElement>("textarea")!;
    expect(ta).not.toBeNull();
    expect(ta.style.height).toBe("44px");

    // Hide page and narrow width while hidden: height must stay 44px while hidden.
    env.setHidden(true);
    taWidth = 140;
    taScrollH = 88;
    act(() => {
      harness.trigger([ta], makeRect(0, 0, 140, 44));
    });
    expect(ta.style.height).toBe("44px");

    // Returning visibility resizes the textarea synchronously.
    env.setHidden(false);
    expect(ta.style.height).toBe("88px");
  });

  test("artifacts DiffLines flushes deferred visibility-return viewport updates synchronously via flushSync", async () => {
    const env = installJsdomDom(`<div id="scroller" style="overflow-y:auto"><div id="root"></div></div>`);
    const harness = installResizeHarness();
    const { DiffLines, diffModel } = await import("../src/pages/artifacts/DiffLines");

    let scrollerHeight = 240;
    const origCH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    Object.defineProperty(HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.id === "scroller" ? scrollerHeight : 200;
      },
    });

    const scroller = document.getElementById("scroller")!;
    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origCH) Object.defineProperty(HTMLElement.prototype, "clientHeight", origCH);
      await env.restore();
    };

    const model = diffModel([
      [
        { kind: "context", text: "const a = 1;", oldNumber: 1, newNumber: 1 },
        { kind: "add", text: "const b = 2;", oldNumber: null, newNumber: 2 },
      ] as never,
    ]);

    let commits = 0;
    act(() => {
      root = createRoot(mount);
      root.render(
        <Profiler
          id="art-diff"
          onRender={() => {
            commits += 1;
          }}
        >
          <DiffLines model={model} noNewline="No newline" />
        </Profiler>,
      );
    });

    const commitsBeforeHidden = commits;
    env.setHidden(true);
    scrollerHeight = 640;
    act(() => {
      harness.trigger([scroller], makeRect(0, 0, 600, 640));
    });
    expect(commits).toBe(commitsBeforeHidden);

    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      env.setHidden(false);
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(commits).toBeGreaterThan(commitsBeforeHidden);
  });

  test("feed DiffLines flushes deferred visibility-return viewport updates synchronously via flushSync", async () => {
    const env = installJsdomDom(`<div id="scroller" style="overflow-y:auto"><div id="root"></div></div>`);
    const harness = installResizeHarness();
    const { DiffLines } = await import("../src/pages/feed/DiffLines");

    let scrollerHeight = 240;
    const origCH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    Object.defineProperty(HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.id === "scroller" ? scrollerHeight : 200;
      },
    });

    const scroller = document.getElementById("scroller")!;
    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = async () => {
      if (root) act(() => root!.unmount());
      if (origCH) Object.defineProperty(HTMLElement.prototype, "clientHeight", origCH);
      await env.restore();
    };

    const lines = ["@@ -1,2 +1,2 @@", "-const old = 1;", "+const next = 2;"];
    let commits = 0;
    act(() => {
      root = createRoot(mount);
      root.render(
        <Profiler
          id="feed-diff"
          onRender={() => {
            commits += 1;
          }}
        >
          <DiffLines lines={lines} tone={(line) => (line.startsWith("+") ? "add" : undefined)} />
        </Profiler>,
      );
    });

    const commitsBeforeHidden = commits;
    env.setHidden(true);
    scrollerHeight = 640;
    act(() => {
      harness.trigger([scroller], makeRect(0, 0, 600, 640));
    });
    expect(commits).toBe(commitsBeforeHidden);

    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = false;
    try {
      env.setHidden(false);
    } finally {
      (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
    }
    expect(commits).toBeGreaterThan(commitsBeforeHidden);
  });
});
