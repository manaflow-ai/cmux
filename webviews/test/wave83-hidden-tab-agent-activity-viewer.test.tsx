import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { ActivityEvent, ActivityFrame } from "../src/agent-activity/model";
import { settleReact, teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "Event",
  "IntersectionObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;

let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | undefined;
let host: HTMLElement;

const observedTargets = new Map<Element, { callback: IntersectionObserverCallback; observer: IntersectionObserver }>();

class ControllableIntersectionObserver {
  private readonly callback: IntersectionObserverCallback;
  constructor(callback: IntersectionObserverCallback) {
    this.callback = callback;
  }
  observe(target: Element) {
    observedTargets.set(target, { callback: this.callback, observer: this as unknown as IntersectionObserver });
  }
  unobserve(target: Element) {
    observedTargets.delete(target);
  }
  disconnect() {
    observedTargets.clear();
  }
}

function triggerAllIntersecting(isIntersecting: boolean) {
  for (const [target, { callback, observer }] of observedTargets) {
    callback([{ target, isIntersecting } as IntersectionObserverEntry], observer);
  }
}

function dispatchVisibility(doc: Document, hidden: boolean): void {
  Object.defineProperty(doc, "hidden", { value: hidden, configurable: true });
  Object.defineProperty(doc, "visibilityState", { value: hidden ? "hidden" : "visible", configurable: true });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  const win = dom.window;
  const w = win as unknown as Record<string, unknown>;
  saved = keys.map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, Object.fromEntries(keys.map((key) => [key, w[key]])), {
    window: win,
    IS_REACT_ACT_ENVIRONMENT: true,
    IntersectionObserver: ControllableIntersectionObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: win.requestAnimationFrame.bind(win),
    cancelAnimationFrame: win.cancelAnimationFrame.bind(win),
  });
  (win as unknown as { IntersectionObserver: unknown }).IntersectionObserver = ControllableIntersectionObserver;
  host = win.document.getElementById("root")!;
});

afterEach(async () => {
  dispatchVisibility(dom.window.document, false);
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = undefined;
  }
  observedTargets.clear();
  await settleReact();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const { FrameLoaderProvider, FrameThumb } = await importWithDom(() => import("../src/agent-activity/viewer"));

describe("Wave 83: agent-activity FrameThumb hidden-tab guard", () => {
  test("defers lazy thumbnail loads while hidden, loads on visible return, and keeps painted thumbs on re-hide", async () => {
    const event: ActivityEvent = {
      seq: 1,
      time: Date.UTC(2026, 9, 27, 9, 0, 1),
      kind: "act",
      tool: "click",
      ok: true,
      afterFrame: { blob: "b1.jpg", width: 180, height: 319 },
    };
    const thumbLoads: string[] = [];
    const loader = async (frame: ActivityFrame, size: "thumb" | "full") => {
      if (size === "thumb") thumbLoads.push(frame.blob);
      return `data:image/jpeg;base64,${frame.blob}`;
    };

    dispatchVisibility(dom.window.document, true);
    root = createRoot(host);
    await act(async () => {
      root!.render(
        <FrameLoaderProvider value={loader}>
          <FrameThumb event={event} session="sess-1" />
        </FrameLoaderProvider>,
      );
    });
    await settleReact();

    expect(observedTargets.size).toBe(1);
    await act(async () => {
      triggerAllIntersecting(true);
      await settleReact();
    });
    // Hidden tab does not trigger lazy thumbnail IPC fetch
    expect(thumbLoads).toEqual([]);
    expect(host.querySelector("img")).toBeNull();

    // Visible return immediately loads the intersecting thumbnail
    await act(async () => {
      dispatchVisibility(dom.window.document, false);
      await settleReact();
    });
    expect(thumbLoads).toEqual(["b1.jpg"]);
    expect(host.querySelector("img")).not.toBeNull();

    // Re-hiding preserves the already-painted thumbnail (no blank flash on return)
    await act(async () => {
      dispatchVisibility(dom.window.document, true);
      await settleReact();
    });
    expect(host.querySelector("img")).not.toBeNull();
  });
});
