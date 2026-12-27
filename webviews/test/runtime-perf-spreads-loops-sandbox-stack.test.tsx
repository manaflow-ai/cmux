import { describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import { messagePreview, plainLine } from "../src/agent-session/acpmux/conversation/agentMessageRowModel";
import {
  ARTIFACT_FRAME_URL,
  artifactCanRender,
  artifactFrameURL,
  artifactNeedsRun,
  SHARED_ARTIFACT_FRAME_URL,
} from "../src/agent-session/acpmux/conversation/artifactSandbox";
import { chiefEnvelope } from "../src/agent-session/acpmux/conversation/chiefEnvelope";
import { cssTimeMs } from "../src/agent-session/acpmux/conversation/fold";
import { useCopyDock } from "../src/agent-session/acpmux/list/useListStack";
import { SNAPSHOT_HOST_TAG, SNAPSHOT_SHOWN_GLOBAL } from "../src/agent-session/acpmux/chatSnapshot/shared";
import { groupElapsed } from "../src/agent-session/acpmux/subagents/subagentGroupModel";
import { unionOf } from "../src/annotations/annotationAnchor";
import { markerSpot } from "../src/annotations/markerClearance";
import { normalizeDirectory } from "../src/pages/cloud/environmentDirectories";
import { backAt, headroom } from "../src/pages/shared/accountUsage";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const settle = () => new Promise<void>((resolve) => setImmediate(resolve));

function withDom<T>(run: (dom: JSDOM) => Promise<T>): Promise<T> {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "https://cmux.local/" });
  const prevAct = Object.getOwnPropertyDescriptor(globalThis, "IS_REACT_ACT_ENVIRONMENT");
  const prevWindow = Object.getOwnPropertyDescriptor(globalThis, "window");
  const prevDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
  const prevNode = Object.getOwnPropertyDescriptor(globalThis, "Node");
  const prevHTMLElement = Object.getOwnPropertyDescriptor(globalThis, "HTMLElement");
  const prevMutationObserver = Object.getOwnPropertyDescriptor(globalThis, "MutationObserver");
  const prevRaf = Object.getOwnPropertyDescriptor(globalThis, "requestAnimationFrame");
  const prevCaf = Object.getOwnPropertyDescriptor(globalThis, "cancelAnimationFrame");

  Object.defineProperty(globalThis, "IS_REACT_ACT_ENVIRONMENT", { configurable: true, value: true });
  Object.defineProperty(globalThis, "window", { configurable: true, value: dom.window });
  Object.defineProperty(globalThis, "document", { configurable: true, value: dom.window.document });
  Object.defineProperty(globalThis, "Node", { configurable: true, value: dom.window.Node });
  Object.defineProperty(globalThis, "HTMLElement", { configurable: true, value: dom.window.HTMLElement });
  Object.defineProperty(globalThis, "MutationObserver", { configurable: true, value: dom.window.MutationObserver });

  const restore = (name: string, prev: PropertyDescriptor | undefined) => {
    if (prev) Object.defineProperty(globalThis, name, prev);
    else delete (globalThis as Record<string, unknown>)[name];
  };
  return run(dom).finally(() => {
    restore("IS_REACT_ACT_ENVIRONMENT", prevAct);
    restore("window", prevWindow);
    restore("document", prevDocument);
    restore("Node", prevNode);
    restore("HTMLElement", prevHTMLElement);
    restore("MutationObserver", prevMutationObserver);
    restore("requestAnimationFrame", prevRaf);
    restore("cancelAnimationFrame", prevCaf);
    dom.window.close();
  });
}

describe("Spread-free geometry, elapsed, usage, and CSS time helpers", () => {
  test("unionOf and markerSpot compute exact bounds without intermediate spread arrays", () => {
    const prevDOMRect = Object.getOwnPropertyDescriptor(globalThis, "DOMRect");
    if (typeof globalThis.DOMRect === "undefined") {
      Object.defineProperty(globalThis, "DOMRect", {
        configurable: true,
        value: class MockDOMRect {
          constructor(
            public x = 0,
            public y = 0,
            public width = 0,
            public height = 0,
          ) {}
          get left() {
            return this.x;
          }
          get top() {
            return this.y;
          }
          get right() {
            return this.x + this.width;
          }
          get bottom() {
            return this.y + this.height;
          }
        },
      });
    }
    try {
      const box = unionOf([
        { left: 10, top: 20, right: 50, bottom: 40 } as DOMRect,
        { left: 5, top: 35, right: 80, bottom: 60 } as DOMRect,
      ]);
      expect([box.left, box.top, box.width, box.height]).toEqual([5, 20, 75, 40]);

      const spot = markerSpot(
        [{ top: 10, bottom: 28, left: 0, right: 120 }],
        [{ top: 30, bottom: 48, left: 10, right: 90 }],
        90,
        200,
      );
      expect(spot.x).toBeGreaterThanOrEqual(90);
    } finally {
      if (prevDOMRect) Object.defineProperty(globalThis, "DOMRect", prevDOMRect);
      else delete (globalThis as Record<string, unknown>).DOMRect;
    }
  });

  test("groupElapsed computes single-pass elapsed time across known/unknown/running subagents", () => {
    const mk = (overrides: Record<string, unknown>) =>
      ({
        id: "a",
        name: "a",
        state: "completed",
        startedAt: 1_000,
        endedAt: 5_000,
        ...overrides,
      }) as never;

    expect(groupElapsed([mk({ startUnknown: true })], 10_000)).toBeUndefined();
    expect(groupElapsed([mk({ startedAt: 1_000, endedAt: 1_500 })], 10_000)).toBeUndefined();
    expect(
      groupElapsed([mk({ startedAt: 1_000, endedAt: 4_000 }), mk({ startedAt: 2_000, endedAt: 7_000 })], 10_000),
    ).toBe(6_000);
    expect(groupElapsed([mk({ startedAt: 2_000, state: "running", endedAt: undefined })], 5_500)).toBe(3_500);
  });

  test("cssTimeMs parses direct values and min() expressions without spread", () => {
    expect(cssTimeMs("120" + "ms")).toBe(120);
    expect(cssTimeMs("0.25s")).toBe(250);
    expect(cssTimeMs("min(300ms, 0.2s, 150ms)")).toBe(150);
    expect(cssTimeMs("min(100ms, bad)")).toBeUndefined();
  });

  test("headroom and backAt compute min room and latest reset in one pass", () => {
    const windows = [
      { id: "a", usedPercent: 100, resetsAt: 2000 },
      { id: "b", usedPercent: 100, resetsAt: 5000 },
      { id: "c", usedPercent: 40, resetsAt: 9000 },
    ];
    expect(headroom(windows, 1000)).toBe(0);
    expect(backAt(windows, 1000)).toBe(5000);
    expect(backAt([{ id: "a", usedPercent: 100 }], 1000)).toBeUndefined();
    expect(headroom([], 1000)).toBeUndefined();
  });
});

describe("Zero-split line scanning, hoisted RegExps, and artifactSandbox cache", () => {
  test("messagePreview, plainLine, and chiefEnvelope preserve exact behavior", () => {
    expect(plainLine("  ### **Heading** `code`")).toBe("Heading code");
    expect(messagePreview("\n  \n> **Quoted** line\nsecond line")).toBe("Quoted line");
    const env = chiefEnvelope("<chat>\nline 1\n\nline 2\n</chat>\n\nYour task: Ship it");
    expect(env).toEqual({
      context: "<chat>\nline 1\n\nline 2\n</chat>",
      lines: 2,
      task: "Ship it",
    });
  });

  test("artifactFrameURL caches per location.href and artifactNeedsRun detects unsafe markup", () => {
    const prev = Object.getOwnPropertyDescriptor(globalThis, "location");
    const setHref = (href: string) => {
      Object.defineProperty(globalThis, "location", { configurable: true, value: { href } });
    };
    try {
      setHref("cmux-agent://pane/chat/1");
      expect(artifactFrameURL()).toBe(ARTIFACT_FRAME_URL);
      expect(artifactCanRender()).toBe(true);
      setHref("cmux-page://cmux.artifacts/view");
      expect(artifactFrameURL()).toBe(SHARED_ARTIFACT_FRAME_URL);
      setHref("https://example.com/");
      expect(artifactFrameURL()).toBeUndefined();
    } finally {
      if (prev) Object.defineProperty(globalThis, "location", prev);
      else delete (globalThis as Record<string, unknown>).location;
    }

    expect(artifactNeedsRun("<div>hello</div>")).toBe(false);
    expect(artifactNeedsRun("<script>alert(1)</script>")).toBe(true);
    expect(artifactNeedsRun('<a href="javascript&#x3a;alert(1)">x</a>')).toBe(true);
    expect(artifactNeedsRun('<img src="x" onerror="boom()">')).toBe(true);
  });

  test("normalizeDirectory handles traversal, slashes, and .env paths", () => {
    expect(normalizeDirectory("./apps//web/.env")).toBe("apps/web");
    expect(normalizeDirectory("/.env")).toBe("");
    expect(normalizeDirectory("apps/../secret")).toBeNull();
  });
});

describe("useCopyDock parked-tab rAF suppression", () => {
  test("stops polling showsChatSnapshot while parked and releases when visible", async () => {
    await withDom(async (dom) => {
      const doc = dom.window.document;
      // Inject a synthetic chat snapshot host with a dock so useCopyDock initializes > 0.
      const snapHost = doc.createElement(SNAPSHOT_HOST_TAG);
      const shadow = snapHost.attachShadow({ mode: "open" });
      const dock = doc.createElement("div");
      dock.className = "acpmux-dock";
      dock.getBoundingClientRect = () =>
        ({ top: 400, bottom: 500, left: 0, right: 300, width: 300, height: 100 }) as DOMRect;
      const scroller = doc.createElement("div");
      scroller.className = "acpmux-scroll";
      scroller.getBoundingClientRect = () =>
        ({ top: 0, bottom: 500, left: 0, right: 300, width: 300, height: 500 }) as DOMRect;
      shadow.appendChild(scroller);
      shadow.appendChild(dock);
      doc.body.appendChild(snapHost);
      (dom.window as unknown as Record<string, unknown>)[SNAPSHOT_SHOWN_GLOBAL] = { at: 1 };

      let rafCalls = 0;
      let nextId = 1;
      const queued = new Map<number, FrameRequestCallback>();
      Object.defineProperty(globalThis, "requestAnimationFrame", {
        configurable: true,
        value: (cb: FrameRequestCallback) => {
          rafCalls += 1;
          const id = nextId++;
          queued.set(id, cb);
          return id;
        },
      });
      Object.defineProperty(globalThis, "cancelAnimationFrame", {
        configurable: true,
        value: (id: number) => queued.delete(id),
      });

      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");

      let latestDock = -1;
      function Harness() {
        latestDock = useCopyDock(false, 0);
        return null;
      }

      const host = doc.createElement("div");
      doc.body.appendChild(host);
      const root = createRoot(host);
      try {
        await act(async () => {
          root.render(<Harness />);
        });
        expect(latestDock).toBe(100);
        // Parked tab: must NOT spin requestAnimationFrame while hidden.
        expect(rafCalls).toBe(0);

        // Snapshot disappears and tab becomes visible: releases copyDock immediately.
        (dom.window as unknown as Record<string, unknown>)[SNAPSHOT_SHOWN_GLOBAL] = undefined;
        snapHost.remove();
        await act(async () => {
          doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
          await settle();
        });
        expect(latestDock).toBe(0);
      } finally {
        await act(async () => {
          root.unmount();
        });
        host.remove();
        snapHost.remove();
        delete (dom.window as unknown as Record<string, unknown>)[SNAPSHOT_SHOWN_GLOBAL];
      }
    });
  });
});
