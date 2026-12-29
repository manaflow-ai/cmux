import { afterEach, describe, expect, test } from "bun:test";
import { act, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { openOverlay, isRendered } from "../src/ui/openOverlay";
import {
  clippedBottom,
  playTurnFold,
  startTurnFold,
  watchTurnFold,
  type FoldPlacedRows,
} from "../src/agent-session/acpmux/conversation/turnFold";
import { createTailGlide } from "../src/agent-session/acpmux/conversation/tailGlide";
import { ReadingSettings } from "../src/pages/markdown/ReadingSettings";
import { UiProvider } from "../src/ui/UiProvider";
import { createStrings } from "../src/pages/shared/i18n";
import enStrings from "../src/pages/markdown/generated/strings.json";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;
let root: Root | undefined;

function installDom() {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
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
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ];
  for (const key of keys) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document;
}

function setHidden(doc: Document, hidden: boolean) {
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    value: hidden ? "hidden" : "visible",
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    value: hidden,
  });
}

function dispatchVisibility(doc: Document, hidden: boolean) {
  setHidden(doc, hidden);
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    root = undefined;
  }
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

describe("Wave 69 hidden-tab guards", () => {
  test("openOverlay and isRendered return false without layout/style reads while hidden", () => {
    const doc = installDom();
    const popup = doc.createElement("div");
    popup.className = "ui-popup";
    let rectReads = 0;
    popup.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: 10,
        bottom: 110,
        left: 10,
        right: 210,
        width: 200,
        height: 100,
        x: 10,
        y: 10,
        toJSON: () => ({}),
      } as DOMRect;
    };
    doc.body.appendChild(popup);

    setHidden(doc, true);
    expect(isRendered(popup)).toBe(false);
    expect(openOverlay(doc)).toBe(false);
    expect(rectReads).toBe(0);

    setHidden(doc, false);
    expect(isRendered(popup)).toBe(true);
    expect(openOverlay(doc)).toBe(true);
    expect(rectReads).toBe(2);
  });

  test("turnFold skips hidden startTurnFold/clippedBottom and settles active watchTurnFold on hide", () => {
    const doc = installDom();
    const thread = doc.createElement("div");
    thread.style.setProperty("--cv-fold-duration", `${180}ms`);
    (thread as unknown as { animate: unknown }).animate = () => ({
      cancel() {},
      finish() {},
      playState: "running",
      addEventListener() {},
    });
    const row0 = doc.createElement("article");
    row0.className = "acpmux-row";
    row0.dataset.rowId = "r0";
    row0.setAttribute("aria-posinset", "1");
    (row0 as unknown as { getAnimations: () => unknown[] }).getAnimations = () => [{}];
    thread.appendChild(row0);
    doc.body.appendChild(thread);

    const placed: FoldPlacedRows = {
      count: 1,
      idAt: (i) => (i === 0 ? "r0" : undefined),
      tops: [0],
    };

    // Hidden startTurnFold and clippedBottom do nothing.
    setHidden(doc, true);
    expect(clippedBottom(row0)).toBe(0);
    expect(startTurnFold(thread, "r0", true, placed, "s1")).toBeUndefined();

    // Visible fold settles immediately when the page hides.
    setHidden(doc, false);
    const fold = startTurnFold(thread, "r0", true, placed, "s1");
    expect(fold).toBeDefined();
    let doneCount = 0;
    const ghosts = new Set<HTMLElement>();
    watchTurnFold(
      fold!,
      thread,
      () => ({ placed, sessionId: "s1" }),
      ghosts,
      () => {
        doneCount += 1;
      },
    );

    dispatchVisibility(doc, true);
    expect(doneCount).toBe(1);
    expect(thread.hasAttribute("data-turn-fold")).toBe(false);
    expect(playTurnFold(fold!, thread, placed, "s1", ghosts)).toBe(false);
  });

  test("tailGlide skips hidden place() and stops active animations and pending rAF on hide", () => {
    const doc = installDom();
    const thread = doc.createElement("div");
    thread.style.setProperty("--cv-fold-duration", `${180}ms`);
    let animateCalls = 0;
    let cancelledCount = 0;
    const fakeAnimate = () => {
      animateCalls += 1;
      const listeners = new Map<string, (() => void)[]>();
      const anim = {
        playState: "running",
        cancel() {
          if (anim.playState === "idle") return;
          anim.playState = "idle";
          cancelledCount += 1;
          for (const fn of listeners.get("cancel") ?? []) fn();
        },
        pause() {
          anim.playState = "paused";
        },
        play() {
          anim.playState = "running";
        },
        addEventListener(type: string, fn: () => void) {
          const list = listeners.get(type) ?? [];
          list.push(fn);
          listeners.set(type, list);
        },
      };
      return anim as unknown as Animation;
    };
    (thread as unknown as { animate: unknown }).animate = fakeAnimate;

    const makeRow = (id: string, index: number, top: number) => {
      const el = doc.createElement("article");
      el.className = "acpmux-row";
      el.dataset.rowId = id;
      el.setAttribute("aria-posinset", String(index + 1));
      Object.defineProperty(el, "offsetTop", { configurable: true, get: () => top });
      Object.defineProperty(el, "offsetHeight", { configurable: true, value: 40 });
      el.getBoundingClientRect = () =>
        ({
          top,
          bottom: top + 40,
          left: 0,
          right: 300,
          width: 300,
          height: 40,
          x: 0,
          y: top,
          toJSON: () => ({}),
        }) as DOMRect;
      (el as unknown as { animate: unknown }).animate = fakeAnimate;
      return el;
    };

    const r0 = makeRow("r0", 0, 0);
    let r1Top = 40;
    const r1 = makeRow("r1", 1, 40);
    Object.defineProperty(r1, "offsetTop", { configurable: true, get: () => r1Top });
    thread.appendChild(r0);
    thread.appendChild(r1);
    doc.body.appendChild(thread);

    const view = doc.defaultView!;
    const queuedFrames = new Map<number, FrameRequestCallback>();
    let nextFrameId = 1;
    view.requestAnimationFrame = (cb: FrameRequestCallback) => {
      const id = nextFrameId++;
      queuedFrames.set(id, cb);
      return id;
    };
    view.cancelAnimationFrame = (id: number) => {
      queuedFrames.delete(id);
    };

    const glide = createTailGlide();
    let restedCount = 0;
    glide.onRest(() => {
      restedCount += 1;
    });

    const placedAt = (top1: number) => ({
      count: 2,
      mounted: [{ first: 0, last: 2 }],
      idAt: (i: number) => (i === 0 ? "r0" : "r1"),
      indexOf: (id: string) => (id === "r0" ? 0 : id === "r1" ? 1 : -1),
      topAt: (i: number) => (i === 0 ? 0 : top1),
      heightAt: () => 40,
      nodeAt: (i: number) => (i === 0 ? r0 : r1),
    });
    const readView = () =>
      ({
        top: 0,
        bottom: 400,
        left: 0,
        right: 300,
        width: 300,
        height: 400,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      }) as DOMRect;

    // Hidden place() does not animate or schedule rAF.
    setHidden(doc, true);
    glide.place(thread, true, "r0", true, undefined, undefined, placedAt(40), readView);
    r1Top = 100;
    glide.place(thread, true, "r0", true, undefined, undefined, placedAt(100), readView);
    expect(animateCalls).toBe(0);
    expect(queuedFrames.size).toBe(0);

    // Visible place() starts glide + rAF, then hiding cancels both and calls onRest.
    setHidden(doc, false);
    r1Top = 40;
    glide.place(thread, true, "r0", true, undefined, undefined, placedAt(40), readView);
    r1Top = 120;
    glide.place(thread, true, "r0", true, undefined, undefined, placedAt(120), readView);
    expect(animateCalls).toBe(1);
    expect(queuedFrames.size).toBe(1);

    dispatchVisibility(doc, true);
    expect(cancelledCount).toBe(1);
    expect(queuedFrames.size).toBe(0);
    expect(restedCount).toBe(1);
  });

  test("ReadingSettings prints after popover unmounts when visible and cancels pending print rAF when page hides", async () => {
    const doc = installDom();
    const view = doc.defaultView!;
    const queuedFrames = new Map<number, FrameRequestCallback>();
    let nextFrameId = 1;
    view.requestAnimationFrame = (cb: FrameRequestCallback) => {
      const id = nextFrameId++;
      queuedFrames.set(id, cb);
      return id;
    };
    view.cancelAnimationFrame = (id: number) => {
      queuedFrames.delete(id);
    };

    const anchor = doc.createElement("button");
    doc.body.appendChild(anchor);
    const host = doc.createElement("div");
    doc.body.appendChild(host);
    root = createRoot(host);

    let prints = 0;
    let reopen!: () => void;
    const strings = createStrings(enStrings, ["en"]);

    function StatefulHost() {
      const [open, setOpen] = useState(true);
      reopen = () => setOpen(true);
      return (
        <UiProvider container={doc.body}>
          {open ? (
            <ReadingSettings
              open
              onOpenChange={setOpen}
              anchor={anchor}
              settings={{}}
              strings={strings}
              actions={{ set() {}, reset() {} }}
              onPrint={() => {
                prints += 1;
              }}
            />
          ) : null}
        </UiProvider>
      );
    }

    await act(async () => {
      root!.render(<StatefulHost />);
    });

    // Clicking Print unmounts ReadingSettings via React state, yet the visible rAF still calls onPrint().
    const firstPrintBtn = doc.querySelector<HTMLButtonElement>(".md-print-button")!;
    expect(firstPrintBtn).not.toBeNull();
    await act(async () => {
      firstPrintBtn.click();
    });
    expect(doc.querySelector(".md-print-button")).toBeNull();
    expect(queuedFrames.size).toBe(1);
    const firstCb = [...queuedFrames.values()][0]!;
    queuedFrames.clear();
    firstCb(performance.now());
    expect(prints).toBe(1);

    // Reopen, click Print, then hide before the frame fires: pending print rAF is cancelled.
    await act(async () => {
      reopen();
    });
    const secondPrintBtn = doc.querySelector<HTMLButtonElement>(".md-print-button")!;
    expect(secondPrintBtn).not.toBeNull();
    await act(async () => {
      secondPrintBtn.click();
    });
    expect(queuedFrames.size).toBe(1);

    await act(async () => {
      dispatchVisibility(doc, true);
    });
    expect(queuedFrames.size).toBe(0);
    expect(prints).toBe(1);

    // Clicking Print while already hidden never schedules rAF or calls onPrint.
    await act(async () => {
      reopen();
    });
    const hiddenPrintBtn = doc.querySelector<HTMLButtonElement>(".md-print-button")!;
    await act(async () => {
      hiddenPrintBtn.click();
    });
    expect(queuedFrames.size).toBe(0);
    expect(prints).toBe(1);
  });
});
