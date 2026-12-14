import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../test/support/domTeardown";
import {
  MINIMAL_SCROLLER_ATTRIBUTE,
  SCROLLING_ATTRIBUTE,
  SETTLING_SCROLLER_ATTRIBUTE,
  SHOWN_SCROLLER_ATTRIBUTE,
  markScrolling,
  thumbShown,
} from "../scrollers";
import {
  AnnotationOverlay,
  type AnnotationLabels,
  type AnnotationOverlayStore,
  type AnnotationSurface,
  type OverlayCandidate,
} from "./AnnotationOverlay";

type Sample = { id: string; annotation?: string; number?: number };

const LABELS: AnnotationLabels = {
  addToChat: "Add to chat",
  marker: (n) => `Annotation ${n}`,
  note: "Comment",
  placeholder: "Add a comment",
  send: "Send",
  comment: "Comment",
  add: "Add",
  delete: "Delete",
  cancel: "Cancel",
  save: "Save",
};

const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "HTMLTextAreaElement",
  "Range",
  "DOMRect",
  "Event",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><body><p id='host'>hello world</p><div id='mount'></div></body>", {
    url: "http://localhost/",
  });
  Object.defineProperty(dom.window, "innerHeight", { value: 600, configurable: true });
  Object.defineProperty(dom.window, "innerWidth", { value: 800, configurable: true });
  Object.defineProperty(dom.window.Range.prototype, "getClientRects", {
    value: () => [{ left: 100, right: 220, top: 300, bottom: 320, width: 120, height: 20 } as DOMRect],
    configurable: true,
  });
  const raf = (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number;
  const caf = (id: number) => clearTimeout(id);
  Object.defineProperty(dom.window, "requestAnimationFrame", { value: raf, configurable: true });
  Object.defineProperty(dom.window, "cancelAnimationFrame", { value: caf, configurable: true });
  for (const key of KEYS) saved.set(key, scope[key]);
  scope.window = dom.window;
  scope.document = dom.window.document;
  scope.navigator = dom.window.navigator;
  scope.Node = dom.window.Node;
  scope.Element = dom.window.Element;
  scope.HTMLElement = dom.window.HTMLElement;
  scope.HTMLTextAreaElement = dom.window.HTMLTextAreaElement;
  scope.Range = dom.window.Range;
  scope.DOMRect = dom.window.DOMRect;
  scope.Event = dom.window.Event;
  scope.MutationObserver = dom.window.MutationObserver;
  scope.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
  scope.requestAnimationFrame = (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number;
  scope.cancelAnimationFrame = (id: number) => clearTimeout(id);
  scope.IS_REACT_ACT_ENVIRONMENT = true;
});

afterEach(async () => {
  act(() => root?.unmount());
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

function makeSurface(doc: Document, win: JSDOM["window"]): AnnotationSurface<Sample, OverlayCandidate> {
  const host = doc.getElementById("host")!;
  const range = doc.createRange();
  range.selectNodeContents(host);
  const rect = {
    x: 100,
    y: 300,
    top: 300,
    left: 100,
    right: 220,
    bottom: 320,
    width: 120,
    height: 20,
    toJSON: () => ({}),
  } as DOMRect;
  range.getClientRects = () => [rect] as unknown as DOMRectList;
  range.getBoundingClientRect = () => rect;
  return {
    candidate: () => undefined,
    range: () => range,
    clip: () => ({ top: 0, bottom: win.innerHeight }),
    bounds: () => ({ left: 0, right: win.innerWidth }),
    watched: () => ({ root: doc.body }),
    keeps: () => true,
  };
}

function setTextareaValue(win: JSDOM["window"], textarea: HTMLTextAreaElement, value: string): void {
  const setter = Object.getOwnPropertyDescriptor(win.HTMLTextAreaElement.prototype, "value")?.set;
  setter?.call(textarea, value);
  textarea.dispatchEvent(new win.Event("input", { bubbles: true }));
}

test("annotation editor pins bottom edge when growing upward and keeps scroll thumb hidden unless scrolled", () => {
  const win = dom!.window;
  const doc = win.document;
  const surface = makeSurface(doc, win);
  const store: AnnotationOverlayStore<Sample, OverlayCandidate> = {
    draft: { annotations: [{ id: "a1", number: 1 }], editing: { id: "a1", mode: "create" } },
    add: () => undefined,
    setComment: () => undefined,
    remove: () => undefined,
    open: () => undefined,
    focus: () => undefined,
  };

  const mount = doc.getElementById("mount")!;
  root = createRoot(mount);
  act(() => {
    root!.render(<AnnotationOverlay enabled doc={doc} surface={surface} store={store} labels={LABELS} />);
  });

  const editor = doc.querySelector<HTMLElement>(".cv-annotation-editor")!;
  const textarea = doc.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;

  expect(textarea.hasAttribute(SHOWN_SCROLLER_ATTRIBUTE)).toBe(true);
  expect(textarea.hasAttribute(MINIMAL_SCROLLER_ATTRIBUTE)).toBe(true);
  expect(thumbShown(textarea)).toBe(false);
  expect(textarea.hasAttribute("data-overflowing")).toBe(false);

  // Above selection: anchored via bottom so growing upward keeps the bottom edge motionless.
  const initialBottom = editor.style.bottom;
  expect(initialBottom).toBeTruthy();
  expect(editor.style.top).toBe("");

  // Grow to 3 lines (fits within 4-line cap -> still not overflowing, settles without thumb).
  Object.defineProperty(textarea, "scrollHeight", { get: () => 72, configurable: true });
  act(() => {
    setTextareaValue(win, textarea, "line 1\nline 2\nline 3");
  });
  expect(editor.style.bottom).toBe(initialBottom);
  expect(editor.style.height).toBe("92px");
  expect(textarea.hasAttribute("data-overflowing")).toBe(false);
  expect(textarea.hasAttribute(SETTLING_SCROLLER_ATTRIBUTE)).toBe(true);
  expect(textarea.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);

  // Grow past 4 lines (overflowing): preserves scrollTop and still hides thumb on typing.
  textarea.scrollTop = 24;
  Object.defineProperty(textarea, "scrollHeight", { get: () => 144, configurable: true });
  act(() => {
    setTextareaValue(win, textarea, "1\n2\n3\n4\n5\n6");
  });
  expect(textarea.hasAttribute("data-overflowing")).toBe(true);
  expect(textarea.scrollTop).toBe(24);
  expect(textarea.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
  expect(thumbShown(textarea)).toBe(false);

  // Interactive scroll marks it scrolling and shows the thumb.
  markScrolling(textarea);
  expect(thumbShown(textarea)).toBe(true);
});

test("annotation editor sets data-pinned=bottom and preserves edit-mode 80px 1-line height", () => {
  const win = dom!.window;
  const doc = win.document;
  const surface = makeSurface(doc, win);
  const store: AnnotationOverlayStore<Sample, OverlayCandidate> = {
    draft: { annotations: [{ id: "a1", annotation: "existing", number: 1 }], editing: { id: "a1", mode: "edit" } },
    add: () => undefined,
    setComment: () => undefined,
    remove: () => undefined,
    open: () => undefined,
    focus: () => undefined,
  };

  const mount = doc.getElementById("mount")!;
  root = createRoot(mount);
  act(() => {
    root!.render(<AnnotationOverlay enabled doc={doc} surface={surface} store={store} labels={LABELS} />);
  });

  const editor = doc.querySelector<HTMLElement>(".cv-annotation-editor")!;
  expect(editor.getAttribute("data-pinned")).toBe("bottom");
  expect(editor.style.height).toBe("80px");
  expect(editor.style.bottom).toBeTruthy();
  expect(editor.style.top).toBe("");
});
