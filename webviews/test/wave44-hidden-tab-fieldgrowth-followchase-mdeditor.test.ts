// l10n-allow-file: regression test fixtures for Wave 44 hidden-tab guards.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { Schema } from "@milkdown/kit/prose/model";
import { EditorState } from "@milkdown/kit/prose/state";
import { createFollowChase } from "../src/agent-session/acpmux/conversation/followChase";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { fieldGrowth } = await importWithDom(() => import("../src/agent-session/acpmux/composer/fieldGrowth"));
const { MarkdownEditor } = await importWithDom(() => import("../src/pages/markdown/editor"));

describe("Wave 44: hidden-tab guards in fieldGrowth, followChase, and MarkdownEditor", () => {
  test("followChase skips hidden-tab rAF loops and stops any active chase when the document hides", () => {
    let visibilityState: DocumentVisibilityState = "hidden";
    const callbacks = new Map<number, FrameRequestCallback>();
    let nextId = 0;
    let rafCount = 0;
    const style: Record<string, string> = {};
    const view = {
      matchMedia: () => ({ matches: false }),
      getComputedStyle: () => ({ getPropertyValue: () => "" }),
      requestAnimationFrame: (cb: FrameRequestCallback) => {
        rafCount += 1;
        callbacks.set(++nextId, cb);
        return nextId;
      },
      cancelAnimationFrame: (handle: number) => callbacks.delete(handle),
    };
    const doc = {
      documentElement: { dataset: {} as Record<string, string> },
      defaultView: view,
      get visibilityState() {
        return visibilityState;
      },
      timeline: { currentTime: 1000 },
    };
    const node = {
      ownerDocument: doc,
      parentElement: { parentElement: { clientHeight: 600 } },
      style: {
        setProperty(name: string, value: string) {
          style[name] = value;
        },
        removeProperty(name: string) {
          delete style[name];
        },
      },
      closest: () => null,
    } as unknown as HTMLElement;

    const chase = createFollowChase("blocks");

    // While hidden, shift and carry schedule zero rAFs and leave outstanding === 0.
    expect(chase.shift(node, 48)).toBe(false);
    expect(chase.outstanding()).toBe(0);
    expect(rafCount).toBe(0);

    chase.carry(node, 24);
    expect(chase.outstanding()).toBe(0);
    expect(rafCount).toBe(0);

    // While visible, shift starts a chase and schedules a frame; hiding before the frame runs stops it cleanly.
    visibilityState = "visible";
    expect(chase.shift(node, 48)).toBe(true);
    expect(chase.outstanding()).not.toBe(0);
    expect(rafCount).toBe(1);

    visibilityState = "hidden";
    const due = Array.from(callbacks.values());
    callbacks.clear();
    for (const cb of due) cb(1016);
    expect(chase.outstanding()).toBe(0);
    expect(callbacks.size).toBe(0);
  });

  test("fieldGrowth skips hidden-tab ResizeObserver 0x0 reads and preserves resting height without phantom animations", async () => {
    const dom = new JSDOM("<!doctype html><body></body>", { pretendToBeVisual: true });
    const { window } = dom;
    const scope = globalThis as Record<string, unknown>;
    let hidden = false;
    Object.defineProperty(window.document, "hidden", { configurable: true, get: () => hidden });
    Object.defineProperty(window.document, "visibilityState", {
      configurable: true,
      get: () => (hidden ? "hidden" : "visible"),
    });

    type ResizeCallback = (entries: ResizeObserverEntry[]) => void;
    const resizeObservers = new Set<{ callback: ResizeCallback }>();
    class LocalResizeObserver {
      constructor(readonly callback: ResizeCallback) {
        resizeObservers.add(this);
      }
      observe() {}
      unobserve() {}
      disconnect() {
        resizeObservers.delete(this);
      }
    }

    let rafCount = 0;
    let rafId = 0;
    const rafQueue = new Map<number, FrameRequestCallback>();
    const globals = {
      window,
      document: window.document,
      navigator: window.navigator,
      HTMLElement: window.HTMLElement,
      Element: window.Element,
      Node: window.Node,
      MutationObserver: window.MutationObserver,
      getComputedStyle: window.getComputedStyle.bind(window),
      ResizeObserver: LocalResizeObserver,
      requestAnimationFrame: (callback: FrameRequestCallback) => {
        rafCount += 1;
        rafId += 1;
        rafQueue.set(rafId, callback);
        return rafId;
      },
      cancelAnimationFrame: (id: number) => {
        rafQueue.delete(id);
      },
    };
    const saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]] as const);
    Object.assign(scope, globals);
    const winRecord = window as unknown as Record<string, unknown>;
    winRecord.ResizeObserver = LocalResizeObserver;
    winRecord.requestAnimationFrame = globals.requestAnimationFrame;
    winRecord.cancelAnimationFrame = globals.cancelAnimationFrame;

    try {
      const { EditorView } = await import("@milkdown/kit/prose/view");
      const schema = new Schema({
        nodes: {
          doc: { content: "paragraph+" },
          paragraph: { content: "text*", toDOM: () => ["p", 0] },
          text: {},
        },
      });
      const field = window.document.createElement("div");
      field.className = "acpmux-md-field";
      field.style.cssText = "height:48px;line-height:20px;box-sizing:border-box";
      window.document.body.append(field);

      let measuredHeight = 48;
      let rectReads = 0;
      field.getBoundingClientRect = () => {
        rectReads += 1;
        return new window.DOMRect(0, 0, 600, measuredHeight);
      };
      let animateCount = 0;
      field.animate = () => {
        animateCount += 1;
        const events = new window.EventTarget();
        return Object.assign(events, {
          startTime: 0,
          cancel: () => {},
        }) as unknown as Animation;
      };

      const view = new EditorView(field, {
        state: EditorState.create({ schema, plugins: [fieldGrowth(() => false)] }),
      });
      try {
        // Hide the tab and simulate a 0x0 collapse resize + hidden edit.
        hidden = true;
        window.document.dispatchEvent(new window.Event("visibilitychange"));
        measuredHeight = 0;
        const readsBeforeHidden = rectReads;
        const rafsBeforeHidden = rafCount;

        const entry = { target: field } as unknown as ResizeObserverEntry;
        for (const observer of Array.from(resizeObservers)) observer.callback([entry]);
        view.dispatch(view.state.tr.insertText("abc"));

        expect(rectReads).toBe(readsBeforeHidden);
        expect(rafCount).toBe(rafsBeforeHidden);
        expect(animateCount).toBe(0);

        // Returning to visible refreshes resting height silently with zero phantom bounce animation.
        measuredHeight = 48;
        hidden = false;
        window.document.dispatchEvent(new window.Event("visibilitychange"));
        expect(animateCount).toBe(0);
        expect(rectReads).toBeGreaterThan(readsBeforeHidden);
      } finally {
        view.destroy();
        field.remove();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("MarkdownEditor defers outline rAF publication while hidden and flushes once visible", async () => {
    const dom = new JSDOM("<!doctype html><body><div id=md></div></body>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    const { window } = dom;
    const scope = globalThis as Record<string, unknown>;
    let hidden = true;
    Object.defineProperty(window.document, "hidden", { configurable: true, get: () => hidden });
    Object.defineProperty(window.document, "visibilityState", {
      configurable: true,
      get: () => (hidden ? "hidden" : "visible"),
    });

    let rafCount = 0;
    let rafId = 0;
    const rafQueue = new Map<number, FrameRequestCallback>();
    const flushRaf = () => {
      const pending = Array.from(rafQueue.values());
      rafQueue.clear();
      for (const cb of pending) cb(16);
    };

    const globals = {
      window,
      document: window.document,
      navigator: window.navigator,
      HTMLElement: window.HTMLElement,
      Element: window.Element,
      Node: window.Node,
      MutationObserver: window.MutationObserver,
      getComputedStyle: window.getComputedStyle.bind(window),
      requestAnimationFrame: (callback: FrameRequestCallback) => {
        rafCount += 1;
        rafId += 1;
        rafQueue.set(rafId, callback);
        return rafId;
      },
      cancelAnimationFrame: (id: number) => {
        rafQueue.delete(id);
      },
    };
    const saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]] as const);
    Object.assign(scope, globals);

    try {
      const root = window.document.getElementById("md")!;
      const outlines: Array<readonly { text: string }[]> = [];
      const editor = new MarkdownEditor({
        root,
        host: {
          openLink: () => {},
          imageURL: (src) => src,
          label: (key) => key,
        },
        onOutline: (headings) => {
          outlines.push(headings);
        },
      });
      await editor.create();
      try {
        await editor.load("# Alpha\n\n## Beta\n");
        flushRaf();
        expect(rafCount).toBe(0);
        expect(outlines).toHaveLength(0);

        // Becoming visible schedules the deferred outline flush and publishes the latest headings.
        hidden = false;
        window.document.dispatchEvent(new window.Event("visibilitychange"));
        expect(rafCount).toBe(1);
        flushRaf();
        expect(outlines).toHaveLength(1);
        expect(outlines[0]?.map((h) => h.text)).toEqual(["Alpha", "Beta"]);
      } finally {
        await editor.destroy();
      }
    } finally {
      await teardownDom(saved, { window: dom.window });
    }
  });
});
