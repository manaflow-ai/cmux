// l10n-allow-file: regression test fixtures for Wave 45 hidden-tab guards.
import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { parsePatchFiles } from "@pierre/diffs";
import { watchDockMotion } from "../src/agent-session/acpmux/list/listDockMotion";
import { PlainEnglishView, type PlainEnglishFile } from "../src/diff-viewer/PlainEnglishView";
import { SummaryStore, type SummaryFileDiff } from "../src/diff-viewer/hunkSummaries";
import type { DiffViewerLabelResolver } from "../src/diff-viewer/labels";
import { MOTION_SETTLE_MS } from "../src/motion/scale.generated";
import { noteSendFromLatest, noteSendOrigins, playSendMorph } from "../src/agent-session/acpmux/conversation/sendMorph";
import { settleReact } from "./support/domTeardown";
import { installVirtualSizes } from "./support/virtualSizes";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;
let root: Root | undefined;

class FakeIntersectionObserver {
  static last: FakeIntersectionObserver | null = null;
  readonly observed = new Set<Element>();
  constructor(private readonly callback: (entries: { target: Element; isIntersecting: boolean }[]) => void) {
    FakeIntersectionObserver.last = this;
  }
  observe(element: Element) {
    this.observed.add(element);
  }
  unobserve(element: Element) {
    this.observed.delete(element);
  }
  disconnect() {
    this.observed.clear();
  }
  show(ids: readonly string[]) {
    this.callback(
      [...this.observed].map((target) => ({
        target,
        isIntersecting: ids.includes((target as HTMLElement).dataset.hunkId ?? ""),
      })),
    );
  }
}

function setupEnv(initialHidden: boolean) {
  dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  let hidden = initialHidden;
  Object.defineProperty(dom.window.document, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });

  let rafCount = 0;
  let rafId = 0;
  const rafs = new Map<number, FrameRequestCallback>();
  const requestAnimationFrame = (cb: FrameRequestCallback) => {
    rafCount += 1;
    rafId += 1;
    rafs.set(rafId, cb);
    return rafId;
  };
  const cancelAnimationFrame = (id: number) => {
    rafs.delete(id);
  };
  const flushRafs = () => {
    const due = Array.from(rafs.values());
    rafs.clear();
    for (const cb of due) cb(performance.now());
  };

  let visibilityAdds = 0;
  let activeVisibility = 0;
  const origAdd = dom.window.document.addEventListener.bind(dom.window.document);
  const origRemove = dom.window.document.removeEventListener.bind(dom.window.document);
  dom.window.document.addEventListener = ((
    type: string,
    listener: EventListenerOrEventListenerObject,
    options?: boolean | AddEventListenerOptions,
  ) => {
    if (type === "visibilitychange") {
      visibilityAdds += 1;
      activeVisibility += 1;
    }
    return origAdd(type, listener, options);
  }) as typeof dom.window.document.addEventListener;
  dom.window.document.removeEventListener = ((
    type: string,
    listener: EventListenerOrEventListenerObject,
    options?: boolean | AddEventListenerOptions,
  ) => {
    if (type === "visibilitychange") activeVisibility = Math.max(0, activeVisibility - 1);
    return origRemove(type, listener, options);
  }) as typeof dom.window.document.removeEventListener;

  const winRecord = dom.window as unknown as Record<string, unknown>;
  winRecord.requestAnimationFrame = requestAnimationFrame;
  winRecord.cancelAnimationFrame = cancelAnimationFrame;
  winRecord.IntersectionObserver = FakeIntersectionObserver;
  winRecord.matchMedia = () => ({ matches: false, addEventListener: () => {}, removeEventListener: () => {} });

  const keys = [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "HTMLImageElement",
    "MutationObserver",
    "IntersectionObserver",
    "ResizeObserver",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "getComputedStyle",
    "matchMedia",
    "IS_REACT_ACT_ENVIRONMENT",
  ];
  for (const key of keys) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    HTMLImageElement: dom.window.HTMLImageElement,
    MutationObserver: dom.window.MutationObserver,
    IntersectionObserver: FakeIntersectionObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    requestAnimationFrame,
    cancelAnimationFrame,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    matchMedia: winRecord.matchMedia,
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  const container = dom.window.document.getElementById("root")!;
  const setHidden = (next: boolean) => {
    hidden = next;
    dom!.window.document.dispatchEvent(new dom!.window.Event("visibilitychange"));
  };
  return {
    container,
    doc: dom.window.document,
    win: dom.window,
    setHidden,
    flushRafs,
    getRafCount: () => rafCount,
    getPendingRafCount: () => rafs.size,
    getVisibilityCounts: () => ({ adds: visibilityAdds, active: activeVisibility }),
  };
}

afterEach(async () => {
  try {
    if (root) await act(async () => root!.unmount());
    root = undefined;
    await settleReact();
    dom?.window.close();
    dom = undefined;
  } finally {
    for (const [key, value] of saved) {
      if (value === undefined) delete scope[key];
      else scope[key] = value;
    }
    saved.clear();
  }
});

describe("Wave 45: hidden-tab guards in listDockMotion, PlainEnglishView, and sendMorph", () => {
  test("watchDockMotion skips hidden-tab dock resize measurement and reconciles once visible", () => {
    const env = setupEnv(true);
    const dock = env.doc.createElement("div");
    const view = env.doc.createElement("div");
    const spacer = env.doc.createElement("div");
    spacer.className = "acpmux-spacer";
    const thread = env.doc.createElement("div");
    thread.className = "acpmux-thread";
    spacer.appendChild(thread);
    view.appendChild(spacer);
    env.doc.body.append(view, dock);

    let measureCount = 0;
    const motion = watchDockMotion(dock, view, () => {
      measureCount += 1;
    });

    try {
      // Hidden dock resize skips synchronous measure() and defers to visibility restore.
      motion.resized();
      motion.resized();
      expect(measureCount).toBe(0);
      expect(env.getRafCount()).toBe(0);

      // Becoming visible reconciles once and removes the one-shot visibility listener.
      env.setHidden(false);
      expect(measureCount).toBe(1);
      expect(env.getVisibilityCounts().active).toBe(0);
    } finally {
      motion.stop();
      dock.remove();
      view.remove();
    }
  });

  test("PlainEnglishView defers near-window summary requests while hidden and flushes once visible", async () => {
    const env = setupEnv(true);
    installVirtualSizes(env.win, (el) => (el.classList.contains("plain-english") ? 800 : 40));

    const patch =
      "--- a/src/a.ts\n+++ b/src/a.ts\n@@ -1,2 +1,2 @@\n ctx\n-old 0\n+new 0\n@@ -10,2 +10,2 @@\n ctx\n-old 1\n+new 1\n";
    const fileDiff = parsePatchFiles(patch)[0]!.files[0] as unknown as SummaryFileDiff;
    const files: PlainEnglishFile[] = [{ itemId: "item-0", fileDiff }];

    const asked: string[] = [];
    const store = new SummaryStore(
      (path, hunkPatch) =>
        new Promise(() => {
          asked.push(`${path}|${hunkPatch.split("\n").at(-1)}`);
        }),
    );
    const label = ((key: string) => key) as unknown as DiffViewerLabelResolver;

    root = createRoot(env.container);
    await act(async () => {
      root!.render(<PlainEnglishView files={files} store={store} label={label} />);
    });

    const observer = FakeIntersectionObserver.last!;
    expect(observer.observed.size).toBe(2);

    // Intersection notifications while hidden do not schedule rAF or ask the summary store.
    await act(async () => {
      observer.show(["item-0#0", "item-0#1"]);
    });
    env.flushRafs();
    expect(env.getRafCount()).toBe(0);
    expect(asked).toEqual([]);

    // Becoming visible schedules the deferred rAF, publishes the near hunks, and disarms the listener.
    await act(async () => {
      env.setHidden(false);
    });
    expect(env.getRafCount()).toBe(1);
    await act(async () => {
      env.flushRafs();
    });
    expect(asked).toEqual(["b/src/a.ts|+new 0", "b/src/a.ts|+new 1"]);
    expect(env.getVisibilityCounts().active).toBe(0);
  });

  test("sendMorph lands immediately and restores hidden elements if the page hides during flight", () => {
    const env = setupEnv(false);
    env.doc.documentElement.style.setProperty("--agent-motion-send", `${MOTION_SETTLE_MS}ms`);
    const shell = env.doc.createElement("div");
    shell.className = "acpmux-shell";
    const scroller = env.doc.createElement("div");
    const composer = env.doc.createElement("div");
    composer.className = "acpmux-composer-box";
    const promptWrap = env.doc.createElement("div");
    promptWrap.className = "acpmux-composer-prompt";
    const editor = env.doc.createElement("div");
    editor.setAttribute("contenteditable", "true");
    editor.textContent = "hello world";
    promptWrap.appendChild(editor);
    composer.appendChild(promptWrap);
    shell.append(scroller, composer);
    env.doc.body.appendChild(shell);

    const makeRect = (top: number, left = 20, width = 200, height = 36) =>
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
    shell.getBoundingClientRect = () => makeRect(0, 0, 800, 600);
    scroller.getBoundingClientRect = () => makeRect(0, 0, 800, 500);
    composer.getBoundingClientRect = () => makeRect(520, 20, 400, 48);
    editor.getBoundingClientRect = () => makeRect(528, 32, 360, 24);
    const stubAnimate = () => {
      const target = new env.win.EventTarget();
      return Object.assign(target, {
        playState: "running",
        effect: { getComputedTiming: () => ({ progress: 0.2 }) },
        cancel: () => {},
      }) as unknown as Animation;
    };
    env.win.HTMLElement.prototype.animate = stubAnimate;

    noteSendOrigins([], composer);
    noteSendFromLatest(true, scroller);

    const row = env.doc.createElement("div");
    const bubble = env.doc.createElement("div");
    bubble.className = "cv-user__bubble";
    bubble.textContent = "hello world";
    row.appendChild(bubble);
    scroller.appendChild(row);
    bubble.getBoundingClientRect = () => makeRect(420, 300, 180, 36);

    // Claiming while visible starts the morph and hides the real bubble under the ghost layer.
    const started = playSendMorph(row);
    expect(started).toBe(true);
    expect(bubble.style.visibility).toBe("hidden");
    expect(env.getPendingRafCount()).toBeGreaterThan(0);

    // Hiding the page mid-flight lands immediately on the next frame, restoring bubble visibility and stopping rAF.
    env.setHidden(true);
    env.flushRafs();
    expect(bubble.style.visibility).toBe("");
    expect(env.getPendingRafCount()).toBe(0);
    expect(shell.querySelector("[data-send-morph-ghost]")).toBeNull();

    shell.remove();
  });
});
