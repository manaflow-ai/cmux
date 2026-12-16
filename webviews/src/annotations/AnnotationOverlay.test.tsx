// AnnotationOverlay regressions:
// 1. Anchored comment editor rides its scroller layer (position: absolute, no per-frame scroll listener).
// 2. Multiline growth keeps the anchored edge fixed (no upward jump/detachment), keeps white-space: pre-wrap,
//    and enables overflow scrolling only past 4 lines.
// 3. The marker badge is themed from accent/on-accent/surface tokens with a 2 px ring, not hardcoded blue/white.
import { afterEach, describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import {
  AnnotationOverlay,
  type AnnotationLabels,
  type AnnotationOverlayStore,
  type AnnotationSurface,
  type OverlayCandidate,
  type OverlayEditing,
} from "./AnnotationOverlay";

type Item = { id: string; annotation?: string; number?: number };

const LABELS: AnnotationLabels = {
  addToChat: "Add to chat",
  marker: (number) => `Annotation ${number}`,
  note: "Comment",
  placeholder: "Add a comment",
  send: "Send now",
  comment: "Add comment",
  add: "Add",
  delete: "Delete",
  cancel: "Cancel",
  save: "Save",
};

const HERE = dirname(fileURLToPath(import.meta.url));
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "HTMLTextAreaElement",
  "Element",
  "MouseEvent",
  "PointerEvent",
  "KeyboardEvent",
  "FocusEvent",
  "Event",
  "DOMRect",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

let dom: JSDOM | undefined;
let root: Root | undefined;

class FakeDOMRect {
  left: number;
  top: number;
  right: number;
  bottom: number;
  width: number;
  height: number;
  x: number;
  y: number;
  constructor(x = 0, y = 0, width = 0, height = 0) {
    this.x = x;
    this.y = y;
    this.left = x;
    this.top = y;
    this.width = width;
    this.height = height;
    this.right = x + width;
    this.bottom = y + height;
  }
  toJSON() {
    return {};
  }
}

function rect(left: number, top: number, width: number, height: number): DOMRect {
  return new FakeDOMRect(left, top, width, height) as unknown as DOMRect;
}

function setupDom() {
  dom = new JSDOM(
    "<!doctype html><html><body><div id='scroller'><p id='msg'>Retry uploads three times</p></div><main id='root'></main></body></html>",
    {
      url: "http://localhost/",
      pretendToBeVisual: true,
    },
  );
  for (const key of KEYS) saved.set(key, scope[key]);
  const win = dom.window;
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    HTMLTextAreaElement: win.HTMLTextAreaElement,
    Element: win.Element,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    FocusEvent: win.FocusEvent,
    Event: win.Event,
    DOMRect: FakeDOMRect,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => win.setTimeout(() => cb(0), 0),
    cancelAnimationFrame: (id: number) => win.clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  // JSDOM does not implement layout range APIs used by marker-clearance probing. Individual
  // annotation ranges override this with their measured rectangles below.
  const rangePrototype = win.Range.prototype as Range & {
    getClientRects?: () => DOMRectList;
  };
  if (!rangePrototype.getClientRects) rangePrototype.getClientRects = () => [] as unknown as DOMRectList;
  const elementPrototype = win.HTMLElement.prototype as HTMLElement & {
    attachEvent?: (type: string, listener: EventListener) => void;
    detachEvent?: (type: string, listener: EventListener) => void;
  };
  elementPrototype.attachEvent ??= () => undefined;
  elementPrototype.detachEvent ??= () => undefined;
  if (!("oninput" in win.document.createElement("textarea")))
    Object.defineProperty(win.HTMLElement.prototype, "oninput", { configurable: true, value: null });
  Object.defineProperty(win, "innerWidth", { value: 900, configurable: true });
  Object.defineProperty(win, "innerHeight", { value: 700, configurable: true });
  return win;
}

afterEach(() => {
  if (root) {
    act(() => root!.unmount());
    root = undefined;
  }
  dom?.window.close();
  dom = undefined;
  for (const key of KEYS) {
    if (saved.get(key) === undefined) delete scope[key];
    else scope[key] = saved.get(key);
  }
  saved.clear();
});

function makeRange(doc: Document, textNode: Text, box: () => DOMRect): Range {
  const range = doc.createRange();
  range.setStart(textNode, 0);
  range.setEnd(textNode, 5);
  range.getClientRects = () => [box()] as unknown as DOMRectList;
  range.getBoundingClientRect = () => box();
  return range;
}

describe("AnnotationOverlay", () => {
  test("anchors the open comment editor inside the scroller layer with no scroll listener", () => {
    const win = setupDom();
    const doc = win.document;
    const scroller = doc.getElementById("scroller")!;
    scroller.style.position = "relative";
    scroller.getBoundingClientRect = () => rect(0, 0, 900, 700);
    Object.defineProperty(scroller, "clientWidth", { value: 900, configurable: true });
    Object.defineProperty(scroller, "scrollTop", { value: 120, writable: true, configurable: true });

    let scrollListeners = 0;
    const origAdd = win.addEventListener.bind(win);
    const origRemove = win.removeEventListener.bind(win);
    win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
      if (type === "scroll") scrollListeners += 1;
      return origAdd(type, listener, options as AddEventListenerOptions);
    }) as typeof win.addEventListener;
    win.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
      if (type === "scroll") scrollListeners -= 1;
      return origRemove(type, listener, options as EventListenerOptions);
    }) as typeof win.removeEventListener;

    const textNode = doc.getElementById("msg")!.firstChild as Text;
    let present = true;
    const rangeBox = () => rect(120, 320, 80, 20);
    const surface: AnnotationSurface<Item, OverlayCandidate> = {
      candidate: () => undefined,
      range: () => (present ? makeRange(doc, textNode, rangeBox) : undefined),
      clip: () => ({ top: 0, bottom: 700 }),
      bounds: () => ({ left: 0, right: 900 }),
      watched: () => ({ root: scroller }),
      keeps: () => true,
      scroller: () => scroller,
    };
    const editing: OverlayEditing = { id: "a1", mode: "create" };
    const annotations: Item[] = [{ id: "a1", number: 1 }];
    const store: AnnotationOverlayStore<Item, OverlayCandidate> = {
      draft: { annotations, editing },
      add: () => undefined,
      setComment: () => undefined,
      remove: () => undefined,
      open: () => undefined,
      focus: () => undefined,
    };

    root = createRoot(doc.getElementById("root")!);
    act(() => {
      root!.render(<AnnotationOverlay doc={doc} enabled surface={surface} store={store} labels={LABELS} />);
    });

    const anchor = scroller.querySelector<HTMLElement>(".cv-annotation-editor-anchor");
    expect(anchor).not.toBeNull();
    expect(anchor!.classList.contains("cv-annotation-editor-anchor--anchored")).toBe(true);
    expect(anchor!.dataset.side).toBe("above");
    // Placed in scroller content coordinates (viewport y - origin.y, where origin.y = 0 - 120 = -120).
    // Covers marker at y = 307.5, HALF = 12.5 => spanTop = 295, anchorY = 295 - 8 = 287, content top = 287 - (-120) = 407.
    expect(anchor!.style.top).toBe("407px");
    expect(anchor!.style.visibility).toBe("");
    // Anchored markers and editors ride their scroller, so no scroll listener is registered.
    expect(scrollListeners).toBe(0);

    // Virtualizing the row out hides the editor while keeping its scroller layer and draft state alive.
    present = false;
    act(() => {
      root!.render(
        <AnnotationOverlay
          doc={doc}
          enabled
          surface={{ ...surface }}
          store={{ ...store, draft: { annotations: [...annotations], editing } }}
          labels={LABELS}
        />,
      );
    });
    const hiddenAnchor = scroller.querySelector<HTMLElement>(".cv-annotation-editor-anchor");
    expect(hiddenAnchor).toBe(anchor);
    expect(hiddenAnchor!.style.visibility).toBe("hidden");
  });

  test("keeps bottom anchor fixed and avoids textarea scroll jumps while growing 1 -> 2 -> 5 -> 1 lines", async () => {
    const win = setupDom();
    const doc = win.document;
    const scroller = doc.getElementById("scroller")!;
    scroller.style.position = "relative";
    scroller.getBoundingClientRect = () => rect(0, 0, 900, 700);
    Object.defineProperty(scroller, "clientWidth", { value: 900, configurable: true });

    const textNode = doc.getElementById("msg")!.firstChild as Text;
    const surface: AnnotationSurface<Item, OverlayCandidate> = {
      candidate: () => undefined,
      range: () => makeRange(doc, textNode, () => rect(120, 320, 80, 20)),
      clip: () => ({ top: 0, bottom: 700 }),
      bounds: () => ({ left: 0, right: 900 }),
      watched: () => ({ root: scroller }),
      keeps: () => true,
      scroller: () => scroller,
    };
    const store: AnnotationOverlayStore<Item, OverlayCandidate> = {
      draft: { annotations: [{ id: "a1", number: 1 }], editing: { id: "a1", mode: "create" } },
      add: () => undefined,
      setComment: () => undefined,
      remove: () => undefined,
      open: () => undefined,
      focus: () => undefined,
    };

    root = createRoot(doc.getElementById("root")!);
    act(() => {
      root!.render(<AnnotationOverlay doc={doc} enabled surface={surface} store={store} labels={LABELS} />);
    });

    const anchor = scroller.querySelector<HTMLElement>(".cv-annotation-editor-anchor")!;
    const editor = scroller.querySelector<HTMLElement>(".cv-annotation-editor")!;
    const field = scroller.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;
    const initialTop = anchor.style.top;
    expect(anchor.dataset.side).toBe("above");
    expect(editor.style.getPropertyValue("--cv-annotation-rows")).toBe("1");
    expect(field.hasAttribute("data-overflowing")).toBe(false);

    let mockScrollHeight = 24;
    Object.defineProperty(field, "scrollHeight", { get: () => mockScrollHeight, configurable: true });
    const valueSetter = Object.getOwnPropertyDescriptor(win.HTMLTextAreaElement.prototype, "value")!.set!;
    const typeText = async (text: string, heightPx: number, strayScrollTop = 0) => {
      mockScrollHeight = heightPx;
      field.scrollTop = strayScrollTop;
      await act(async () => {
        valueSetter.call(field, text);
        field.dispatchEvent(new win.Event("input", { bubbles: true }));
        field.dispatchEvent(new win.Event("change", { bubbles: true }));
        await new Promise<void>((resolve) => win.setTimeout(resolve, 0));
      });
    };

    // 1 -> 2 lines: bottom anchor top does not shift, rows becomes 2, stray scrollTop cleared, not scrollable.
    await typeText("first line\nsecond line", 48, 24);
    expect(anchor.style.top).toBe(initialTop);
    expect(anchor.dataset.side).toBe("above");
    expect(editor.style.getPropertyValue("--cv-annotation-rows")).toBe("2");
    expect(field.hasAttribute("data-scrollable")).toBe(false);
    expect(field.scrollTop).toBe(0);

    // 2 -> 5 lines: caps at 4 visible rows, enables scroll, preserves scrollTop, bottom anchor still fixed.
    await typeText("1\n2\n3\n4\n5", 120, 24);
    expect(anchor.style.top).toBe(initialTop);
    expect(editor.style.getPropertyValue("--cv-annotation-rows")).toBe("4");
    expect(field.hasAttribute("data-overflowing")).toBe(true);
    expect(field.scrollTop).toBe(24);

    // 5 -> 1 line: shrinks cleanly back to 1 row, clears scrollTop and scrollable, bottom anchor still fixed.
    await typeText("one", 24, 24);
    expect(anchor.style.top).toBe(initialTop);
    expect(editor.style.getPropertyValue("--cv-annotation-rows")).toBe("1");
    expect(field.hasAttribute("data-overflowing")).toBe(false);
    expect(field.scrollTop).toBe(0);
  });

  test("remeasures unchanged text when the document style changes", async () => {
    const win = setupDom();
    const doc = win.document;
    const scroller = doc.getElementById("scroller")!;
    scroller.style.position = "relative";
    scroller.getBoundingClientRect = () => rect(0, 0, 900, 700);
    Object.defineProperty(scroller, "clientWidth", { value: 900, configurable: true });

    const textNode = doc.getElementById("msg")!.firstChild as Text;
    const surface: AnnotationSurface<Item, OverlayCandidate> = {
      candidate: () => undefined,
      range: () => makeRange(doc, textNode, () => rect(120, 320, 80, 20)),
      clip: () => ({ top: 0, bottom: 700 }),
      bounds: () => ({ left: 0, right: 900 }),
      watched: () => ({ root: scroller }),
      keeps: () => true,
      scroller: () => scroller,
    };
    const store: AnnotationOverlayStore<Item, OverlayCandidate> = {
      draft: {
        annotations: [{ id: "a1", number: 1, annotation: "unchanged text" }],
        editing: { id: "a1", mode: "edit" },
      },
      add: () => undefined,
      setComment: () => undefined,
      remove: () => undefined,
      open: () => undefined,
      focus: () => undefined,
    };

    root = createRoot(doc.getElementById("root")!);
    act(() => {
      root!.render(<AnnotationOverlay doc={doc} enabled surface={surface} store={store} labels={LABELS} />);
    });

    const editor = scroller.querySelector<HTMLElement>(".cv-annotation-editor")!;
    const field = scroller.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;
    expect(editor.style.getPropertyValue("--cv-annotation-rows")).toBe("1");

    let mockScrollHeight = 24;
    Object.defineProperty(field, "scrollHeight", { get: () => mockScrollHeight, configurable: true });
    mockScrollHeight = 48;
    await act(async () => {
      doc.documentElement.style.setProperty("--cmux-interface-scale", "1.2");
      await new Promise<void>((resolve) => win.setTimeout(resolve, 0));
    });

    expect(editor.style.getPropertyValue("--cv-annotation-rows")).toBe("2");
  });

  test("themes the marker badge with accent/surface ring tokens and keeps editor field pre-wrap", () => {
    const css = readFileSync(join(HERE, "annotations.css"), "utf8");
    expect(css).not.toContain("#0285ff");
    expect(css).not.toContain("outline: 1px solid white");
    expect(css).toContain("background: var(--cv-annotation-accent);");
    expect(css).toContain("color: var(--cv-annotation-on-accent);");
    expect(css).toContain("outline: 2px solid var(--cv-annotation-marker-ring);");

    const fieldBlock = css.match(/\.cv-annotation-editor__field\s*\{[^}]*\}/)?.[0] ?? "";
    expect(fieldBlock).toContain("white-space: pre-wrap;");
    expect(fieldBlock).not.toContain("white-space: nowrap");
  });
});
