import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import {
  AnnotationOverlay,
  type AnnotationLabels,
  type AnnotationOverlayStore,
  type AnnotationSurface,
  type OverlayAnnotation,
  type OverlayCandidate,
  type OverlayEditing,
} from "./AnnotationOverlay";

type Candidate = OverlayCandidate & { text: string };

const LABELS: AnnotationLabels = {
  addToChat: "Add to chat",
  marker: (n) => `Annotation ${n}`,
  note: "Note",
  placeholder: "Add a comment...",
  send: "Send",
  comment: "Comment",
  add: "Add",
  delete: "Delete",
  cancel: "Cancel",
  save: "Save",
};

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;
const pendingRafs = new Map<number, FrameRequestCallback>();
function flushRafs() {
  const entries = [...pendingRafs.entries()];
  pendingRafs.clear();
  for (const [, cb] of entries) cb(0);
}

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  let rafId = 0;
  win.requestAnimationFrame = (cb: FrameRequestCallback) => {
    const id = ++rafId;
    pendingRafs.set(id, cb);
    return id;
  };
  win.cancelAnimationFrame = (id: number) => {
    pendingRafs.delete(id);
  };
  const Rect =
    win.DOMRect ??
    class DOMRect {
      x: number;
      y: number;
      width: number;
      height: number;
      top: number;
      left: number;
      right: number;
      bottom: number;
      constructor(x = 0, y = 0, width = 0, height = 0) {
        this.x = x;
        this.y = y;
        this.width = width;
        this.height = height;
        this.left = x;
        this.top = y;
        this.right = x + width;
        this.bottom = y + height;
      }
      toJSON() {
        return this;
      }
    };
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    NodeFilter: win.NodeFilter,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLTextAreaElement: win.HTMLTextAreaElement,
    DOMRect: Rect,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  pendingRafs.clear();
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("AnnotationOverlay Escape IME and modifier guards", () => {
  test("ignores IME (isComposing / keyCode 229), defaultPrevented, and modified Escape; closes on plain Escape", async () => {
    container = document.createElement("div");
    const scroller = document.createElement("div");
    const text = document.createTextNode("Annotated prose");
    scroller.appendChild(text);
    document.body.append(scroller, container);

    const range = document.createRange();
    range.setStart(text, 0);
    range.setEnd(text, 9);
    range.getClientRects = () => [new DOMRect(100, 100, 80, 20)] as unknown as DOMRectList;
    range.getBoundingClientRect = () => new DOMRect(100, 100, 80, 20);
    scroller.getBoundingClientRect = () => new DOMRect(0, 0, 800, 600);

    const annotation: OverlayAnnotation = {
      id: "ann-1",
      annotation: "existing note",
    };
    const opened: Array<OverlayEditing | undefined> = [];
    const removed: string[] = [];

    const surface: AnnotationSurface<OverlayAnnotation, Candidate> = {
      candidate: () => undefined,
      range: () => range,
      clip: () => ({ top: 0, bottom: 600 }),
      bounds: () => ({ left: 0, right: 800 }),
      watched: () => ({ root: scroller }),
      keeps: () => false,
      scroller: () => scroller,
    };
    const store: AnnotationOverlayStore<OverlayAnnotation, Candidate> = {
      draft: { annotations: [annotation], editing: { id: annotation.id, mode: "edit" } },
      add: () => {},
      setComment: () => {},
      remove: (id) => removed.push(id),
      open: (id) => opened.push(id),
      focus: () => {},
    };

    root = createRoot(container);
    await act(async () => {
      root?.render(<AnnotationOverlay doc={document} enabled surface={surface} store={store} labels={LABELS} />);
    });

    await act(async () => {
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      document.dispatchEvent(prevented);
      document.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      document.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      document.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      document.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      document.dispatchEvent(keyEvent("Escape", { altKey: true }));
      document.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(opened).toEqual([]);
    expect(removed).toEqual([]);

    await act(async () => {
      document.dispatchEvent(keyEvent("Escape"));
    });
    expect(opened).toEqual([undefined]);

    scroller.remove();
  });

  test("note textarea ignores IME/defaultPrevented/Alt/wrong-OS Enter and Cmd+Enter when !canSend; saves on plain Enter", async () => {
    container = document.createElement("div");
    const scroller = document.createElement("div");
    const text = document.createTextNode("Annotated prose");
    scroller.appendChild(text);
    document.body.append(scroller, container);

    const range = document.createRange();
    range.setStart(text, 0);
    range.setEnd(text, 9);
    range.getClientRects = () => [new DOMRect(100, 100, 80, 20)] as unknown as DOMRectList;
    range.getBoundingClientRect = () => new DOMRect(100, 100, 80, 20);
    scroller.getBoundingClientRect = () => new DOMRect(0, 0, 800, 600);

    const annotation: OverlayAnnotation = {
      id: "ann-1",
      annotation: "updated note",
    };
    const savedComments: Array<[string, string]> = [];
    const opened: Array<OverlayEditing | undefined> = [];

    const surface: AnnotationSurface<OverlayAnnotation, Candidate> = {
      candidate: () => undefined,
      range: () => range,
      clip: () => ({ top: 0, bottom: 600 }),
      bounds: () => ({ left: 0, right: 800 }),
      watched: () => ({ root: scroller }),
      keeps: () => false,
      scroller: () => scroller,
    };
    const store: AnnotationOverlayStore<OverlayAnnotation, Candidate> = {
      draft: { annotations: [annotation], editing: { id: annotation.id, mode: "edit" } },
      add: () => {},
      setComment: (id, note) => savedComments.push([id, note]),
      remove: () => {},
      open: (id) => opened.push(id),
      focus: () => {},
    };

    root = createRoot(container);
    await act(async () => {
      root?.render(<AnnotationOverlay doc={document} enabled surface={surface} store={store} labels={LABELS} />);
      flushRafs();
    });

    const textarea = document.body.querySelector<HTMLTextAreaElement>("textarea")!;
    expect(textarea).not.toBeNull();

    await act(async () => {
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      textarea.dispatchEvent(prevented);
      textarea.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      textarea.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      textarea.dispatchEvent(keyEvent("Enter", { altKey: true }));
      textarea.dispatchEvent(keyEvent("Enter", { metaKey: true }));
      textarea.dispatchEvent(keyEvent("Enter", { ctrlKey: true }));
      textarea.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
    });
    expect(savedComments).toEqual([]);
    expect(opened).toEqual([]);

    await act(async () => {
      textarea.dispatchEvent(keyEvent("Enter"));
    });
    expect(savedComments).toEqual([["ann-1", "updated note"]]);
    expect(opened).toEqual([undefined]);

    scroller.remove();
  });
});
