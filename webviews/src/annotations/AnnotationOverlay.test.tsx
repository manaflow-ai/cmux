// Regression tests for the "Add to chat" selection toolbar (AnnotationOverlay.tsx + annotations.css):
// stacking over hovered transcript rows, layer placement in containing-block scrollers, pointer/blur
// recovery when dragging outside the document, Text-node pointer targets, top-edge flip, and
// zero-size getClientRects() fallback.
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../test/support/domTeardown";
import { visibleRects } from "./annotationAnchor";
import {
  AnnotationOverlay,
  type AnnotationLabels,
  type AnnotationOverlayStore,
  type AnnotationSurface,
  type OverlayAnnotation,
  type OverlayCandidate,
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

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): Document {
  dom = new JSDOM("<!doctype html><html><body><div id=host></div></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "NodeFilter",
    "HTMLElement",
    "Element",
    "DOMRect",
    "PointerEvent",
    "MouseEvent",
    "Event",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  const Rect =
    dom.window.DOMRect ??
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
        return { x: this.x, y: this.y, width: this.width, height: this.height };
      }
    };
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    NodeFilter: dom.window.NodeFilter,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    DOMRect: Rect,
    PointerEvent: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    Event: dom.window.Event,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  let nextId = 1;
  const callbacks = new Map<number, FrameRequestCallback>();
  (dom.window as unknown as { __flushRaf?: () => void }).__flushRaf = () => {
    const entries = Array.from(callbacks.entries());
    callbacks.clear();
    for (const [, cb] of entries) cb(0);
  };
  dom.window.requestAnimationFrame = (cb: FrameRequestCallback) => {
    const id = nextId++;
    callbacks.set(id, cb);
    return id;
  };
  dom.window.cancelAnimationFrame = (id: number) => {
    callbacks.delete(id);
  };
  return dom.window.document;
}

function flushRaf(doc: Document) {
  (doc.defaultView as unknown as { __flushRaf: () => void }).__flushRaf();
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

test("anchored annotation layer z-index outranks hovered transcript rows (z-index: 1)", () => {
  const css = readFileSync(join(import.meta.dir, "annotations.css"), "utf8");
  const match = css.match(/\.cv-annotation-markers\.cv-annotation-markers--anchored\s*\{([^}]*)\}/);
  expect(match).not.toBeNull();
  expect(match![1]).toContain("z-index: var(--layer-sticky)");
  expect(match![1]).not.toContain("z-index: var(--layer-raised)");
});

test("containing-block scroller (contain: strict) appends annotation layer last without data-flow", async () => {
  const doc = installDom();
  const scroller = doc.createElement("div");
  scroller.className = "acpmux-scroll";
  scroller.style.contain = "strict";
  const spacer = doc.createElement("div");
  spacer.className = "acpmux-spacer";
  const textNode = doc.createTextNode("Hello world");
  spacer.appendChild(textNode);
  scroller.appendChild(spacer);
  doc.body.appendChild(scroller);
  scroller.getBoundingClientRect = () => new DOMRect(0, 0, 800, 600);
  Object.defineProperty(scroller, "clientWidth", { value: 800 });

  const selection = doc.getSelection()!;
  const range = doc.createRange();
  range.setStart(textNode, 0);
  range.setEnd(textNode, 5);
  selection.removeAllRanges();
  selection.addRange(range);

  const added: Candidate[] = [];
  const surface: AnnotationSurface<OverlayAnnotation, Candidate> = {
    candidate: () => ({ text: "Hello", rect: new DOMRect(100, 200, 60, 20) }),
    range: () => undefined,
    clip: () => ({ top: 0, bottom: 600 }),
    bounds: () => ({ left: 0, right: 800 }),
    watched: () => ({ root: scroller }),
    keeps: () => false,
    scroller: () => scroller,
  };
  const store: AnnotationOverlayStore<OverlayAnnotation, Candidate> = {
    draft: { annotations: [] },
    add: (c) => added.push(c),
    setComment: () => {},
    remove: () => {},
    open: () => {},
    focus: () => {},
  };

  root = createRoot(doc.getElementById("host")!);
  await act(async () => {
    root!.render(<AnnotationOverlay doc={doc} enabled surface={surface} store={store} labels={LABELS} />);
  });
  await act(async () => {
    doc.dispatchEvent(new doc.defaultView!.Event("selectionchange"));
    flushRaf(doc);
  });

  const layer = scroller.querySelector<HTMLElement>(".cv-annotation-markers--anchored");
  expect(layer).not.toBeNull();
  expect(layer === scroller.lastElementChild).toBe(true);
  expect(layer?.hasAttribute("data-flow")).toBe(false);

  // Clicking when pointerdown target is a Text node inside the button keeps the toolbar mounted and adds the quote.
  const button = layer!.querySelector<HTMLButtonElement>(".cv-annotation-toolbar__button")!;
  expect(button).not.toBeNull();
  const labelText = button.firstChild!;
  expect(labelText.nodeType).toBe(doc.defaultView!.Node.TEXT_NODE);
  await act(async () => {
    labelText.dispatchEvent(new doc.defaultView!.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    labelText.dispatchEvent(new doc.defaultView!.MouseEvent("pointerup", { bubbles: true, button: 0 }));
    button.click();
  });
  expect(added).toHaveLength(1);
  expect(added[0]!.text).toBe("Hello");
});

test("static uncontained block scroller keeps data-flow layer at start without mutating scroller position", async () => {
  const doc = installDom();
  const scroller = doc.createElement("div");
  const content = doc.createElement("p");
  const textNode = doc.createTextNode("Markdown text");
  content.appendChild(textNode);
  scroller.appendChild(content);
  doc.body.appendChild(scroller);
  scroller.getBoundingClientRect = () => new DOMRect(0, 0, 800, 600);
  Object.defineProperty(scroller, "clientWidth", { value: 800 });

  const selection = doc.getSelection()!;
  const range = doc.createRange();
  range.setStart(textNode, 0);
  range.setEnd(textNode, 8);
  selection.removeAllRanges();
  selection.addRange(range);

  const surface: AnnotationSurface<OverlayAnnotation, Candidate> = {
    candidate: () => ({ text: "Markdown", rect: new DOMRect(100, 200, 80, 20) }),
    range: () => undefined,
    clip: () => ({ top: 0, bottom: 600 }),
    bounds: () => ({ left: 0, right: 800 }),
    watched: () => ({ root: scroller }),
    keeps: () => false,
    scroller: () => scroller,
  };
  const store: AnnotationOverlayStore<OverlayAnnotation, Candidate> = {
    draft: { annotations: [] },
    add: () => {},
    setComment: () => {},
    remove: () => {},
    open: () => {},
    focus: () => {},
  };

  root = createRoot(doc.getElementById("host")!);
  await act(async () => {
    root!.render(<AnnotationOverlay doc={doc} enabled surface={surface} store={store} labels={LABELS} />);
  });
  await act(async () => {
    doc.dispatchEvent(new doc.defaultView!.Event("selectionchange"));
    flushRaf(doc);
  });

  const layer = scroller.querySelector<HTMLElement>(".cv-annotation-markers--anchored");
  expect(layer).not.toBeNull();
  expect(layer?.hasAttribute("data-flow")).toBe(true);
  expect(scroller.hasAttribute("data-cv-annotation-anchor")).toBe(false);
});

test("pointercancel and window blur clear pointer-down state so Add to chat still loads", async () => {
  const doc = installDom();
  const scroller = doc.createElement("div");
  scroller.style.contain = "strict";
  const textNode = doc.createTextNode("Selectable text");
  scroller.appendChild(textNode);
  doc.body.appendChild(scroller);
  scroller.getBoundingClientRect = () => new DOMRect(0, 0, 800, 600);
  Object.defineProperty(scroller, "clientWidth", { value: 800 });

  const selection = doc.getSelection()!;
  const range = doc.createRange();
  range.setStart(textNode, 0);
  range.setEnd(textNode, 10);
  selection.removeAllRanges();
  selection.addRange(range);

  const surface: AnnotationSurface<OverlayAnnotation, Candidate> = {
    candidate: () => ({ text: "Selectable", rect: new DOMRect(100, 200, 90, 20) }),
    range: () => undefined,
    clip: () => ({ top: 0, bottom: 600 }),
    bounds: () => ({ left: 0, right: 800 }),
    watched: () => ({ root: scroller }),
    keeps: () => false,
    scroller: () => scroller,
  };
  const store: AnnotationOverlayStore<OverlayAnnotation, Candidate> = {
    draft: { annotations: [] },
    add: () => {},
    setComment: () => {},
    remove: () => {},
    open: () => {},
    focus: () => {},
  };

  root = createRoot(doc.getElementById("host")!);
  await act(async () => {
    root!.render(<AnnotationOverlay doc={doc} enabled surface={surface} store={store} labels={LABELS} />);
  });

  await act(async () => {
    doc.dispatchEvent(new doc.defaultView!.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    flushRaf(doc);
  });
  expect(doc.querySelector(".cv-annotation-toolbar__button")).toBeNull();
  await act(async () => {
    doc.dispatchEvent(new doc.defaultView!.Event("pointercancel", { bubbles: true }));
    flushRaf(doc);
  });
  expect(doc.querySelector(".cv-annotation-toolbar__button")).not.toBeNull();

  await act(async () => {
    doc.dispatchEvent(new doc.defaultView!.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    flushRaf(doc);
  });
  expect(doc.querySelector(".cv-annotation-toolbar__button")).toBeNull();
  await act(async () => {
    doc.defaultView!.dispatchEvent(new doc.defaultView!.Event("blur"));
    flushRaf(doc);
  });
  expect(doc.querySelector(".cv-annotation-toolbar__button")).not.toBeNull();
});

test("toolbar flips cleanly below selection when near top clip edge", async () => {
  const doc = installDom();
  const scroller = doc.createElement("div");
  scroller.style.contain = "strict";
  const textNode = doc.createTextNode("Near top line");
  scroller.appendChild(textNode);
  doc.body.appendChild(scroller);
  scroller.getBoundingClientRect = () => new DOMRect(0, 0, 800, 600);
  Object.defineProperty(scroller, "clientWidth", { value: 800 });

  const selection = doc.getSelection()!;
  const range = doc.createRange();
  range.setStart(textNode, 0);
  range.setEnd(textNode, 8);
  selection.removeAllRanges();
  selection.addRange(range);

  const surface: AnnotationSurface<OverlayAnnotation, Candidate> = {
    candidate: () => ({ text: "Near top", rect: new DOMRect(100, 48, 80, 20) }),
    range: () => undefined,
    clip: () => ({ top: 40, bottom: 600 }),
    bounds: () => ({ left: 0, right: 800 }),
    watched: () => ({ root: scroller }),
    keeps: () => false,
    scroller: () => scroller,
  };
  const store: AnnotationOverlayStore<OverlayAnnotation, Candidate> = {
    draft: { annotations: [] },
    add: () => {},
    setComment: () => {},
    remove: () => {},
    open: () => {},
    focus: () => {},
  };

  root = createRoot(doc.getElementById("host")!);
  await act(async () => {
    root!.render(<AnnotationOverlay doc={doc} enabled surface={surface} store={store} labels={LABELS} />);
  });
  await act(async () => {
    doc.dispatchEvent(new doc.defaultView!.Event("selectionchange"));
    flushRaf(doc);
  });

  const anchor = doc.querySelector<HTMLElement>(".cv-annotation-toolbar-anchor")!;
  expect(anchor).not.toBeNull();
  expect(anchor.style.top).toBe("76px");
  expect(anchor.style.transform).not.toContain("translateY(-100%)");
});

test("visibleRects falls back to getBoundingClientRect when getClientRects has only zero-size rects", () => {
  const zero = { left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 } as DOMRect;
  const fallback = { left: 10, top: 20, right: 110, bottom: 40, width: 100, height: 20 } as DOMRect;
  const fakeRange = {
    getClientRects: () => [zero],
    getBoundingClientRect: () => fallback,
  } as unknown as Range;
  expect(visibleRects(fakeRange)).toEqual([fallback]);
});
