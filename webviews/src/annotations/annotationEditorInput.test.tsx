// Regression tests for the inline annotation comment input box (AnnotationOverlay.tsx,
// annotations.css, theme/annotationEditor.css, scrollers.ts):
// 1. No scrollbar overflow or flashing thumb during single-line & multi-line growth up to the
//    4-line cap, nor on mount, focus, hover, click or typing when overflowing — only while
//    actively scrolling inside the textarea, clearing cleanly after idle / shrink / unmount.
// 2. Surface material & token parity with the composer and Session Info across light, dark,
//    tinted/wallpaper, glass-off and non-chat viewer surfaces.
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../test/support/domTeardown";
import {
  SCROLLING_ATTRIBUTE,
  SCROLLING_HIDE_MS,
  SCROLL_ONLY_THUMB_ATTRIBUTE,
  SCROLL_ONLY_THUMB_CSS,
  installScrollingMarks,
  isUserScroll,
  type ScrollTimers,
} from "../scrollers";
import {
  AnnotationOverlay,
  type AnnotationLabels,
  type AnnotationOverlayStore,
  type AnnotationSurface,
  type OverlayAnnotation,
  type OverlayCandidate,
} from "./AnnotationOverlay";

const LABELS: AnnotationLabels = {
  addToChat: "Add to chat",
  marker: (n) => `Annotation ${n}`,
  note: "Comment",
  placeholder: "Add a comment",
  send: "Send now",
  comment: "Add comment",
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
    "KeyboardEvent",
    "WheelEvent",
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
    KeyboardEvent: dom.window.KeyboardEvent,
    WheelEvent: dom.window.Event,
    Event: dom.window.Event,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  let nextId = 1;
  dom.window.requestAnimationFrame = () => nextId++;
  dom.window.cancelAnimationFrame = () => {};
  const RangeProto = dom.window.Range.prototype as unknown as {
    getClientRects?: () => DOMRectList;
    getBoundingClientRect?: () => DOMRect;
  };
  if (!RangeProto.getClientRects) {
    RangeProto.getClientRects = () => [new Rect(40, 200, 100, 20)] as unknown as DOMRectList;
  }
  if (!RangeProto.getBoundingClientRect) {
    RangeProto.getBoundingClientRect = () => new Rect(40, 200, 100, 20);
  }
  return dom.window.document;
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

function mountEditor(
  doc: Document,
  initialComment = "",
  scrollHeightForValue?: (value: string) => number,
  options?: { selectionY?: number; clip?: { top: number; bottom: number }; mode?: "create" | "edit" },
) {
  const scroller = doc.createElement("div");
  scroller.className = "acpmux-scroll";
  scroller.style.position = "relative";
  const textNode = doc.createTextNode("Annotated reply words here");
  const paragraph = doc.createElement("p");
  paragraph.appendChild(textNode);
  scroller.appendChild(paragraph);
  doc.body.appendChild(scroller);
  scroller.getBoundingClientRect = () => new DOMRect(0, 0, 800, 600);
  Object.defineProperty(scroller, "clientWidth", { value: 800, configurable: true });
  Object.defineProperty(scroller, "clientHeight", { value: 600, configurable: true });

  const range = doc.createRange();
  range.setStart(textNode, 0);
  range.setEnd(textNode, 9);
  const rect = new DOMRect(40, options?.selectionY ?? 200, 100, 20);
  const RangeProto = doc.defaultView!.Range.prototype as unknown as {
    getClientRects?: () => DOMRectList;
    getBoundingClientRect?: () => DOMRect;
  };
  RangeProto.getClientRects = () => [rect] as unknown as DOMRectList;
  RangeProto.getBoundingClientRect = () => rect;
  range.getClientRects = () => [rect] as unknown as DOMRectList;
  range.getBoundingClientRect = () => rect;

  if (scrollHeightForValue) {
    Object.defineProperty(doc.defaultView!.HTMLTextAreaElement.prototype, "scrollHeight", {
      configurable: true,
      get(this: HTMLTextAreaElement) {
        return scrollHeightForValue(this.value);
      },
    });
  }

  const annotation: OverlayAnnotation = { id: "a1", annotation: initialComment, number: 1 };
  const surface: AnnotationSurface<OverlayAnnotation, OverlayCandidate> = {
    candidate: () => undefined,
    range: () => range,
    clip: () => options?.clip ?? { top: 0, bottom: 600 },
    bounds: () => ({ left: 0, right: 800 }),
    watched: () => ({ root: scroller }),
    keeps: () => true,
    scroller: () => scroller,
  };
  const store: AnnotationOverlayStore<OverlayAnnotation, OverlayCandidate> = {
    draft: { annotations: [annotation], editing: { id: "a1", mode: options?.mode ?? "create" } },
    add: () => {},
    setComment: () => {},
    remove: () => {},
    open: () => {},
    focus: () => {},
  };

  root = createRoot(doc.getElementById("host")!);
  return {
    render: async () => {
      await act(async () => {
        root!.render(<AnnotationOverlay doc={doc} enabled surface={surface} store={store} labels={LABELS} />);
      });
    },
  };
}

test("lines 1..4 never enable overflow-y: auto; only 5+ lines mark data-overflowing", async () => {
  const doc = installDom();
  const linesHeight = (value: string) => Math.max(1, value.split("\n").length) * 24;
  const { render } = mountEditor(doc, "one line", linesHeight);
  await render();

  const field = doc.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;
  expect(field).not.toBeNull();
  expect(field.hasAttribute("data-multiline")).toBe(false);
  expect(field.hasAttribute("data-overflowing")).toBe(false);
  expect(field.hasAttribute(SCROLL_ONLY_THUMB_ATTRIBUTE)).toBe(true);

  const setInput = async (next: string) => {
    const setter = Object.getOwnPropertyDescriptor(doc.defaultView!.HTMLTextAreaElement.prototype, "value")!.set!;
    await act(async () => {
      setter.call(field, next);
      field.dispatchEvent(new doc.defaultView!.Event("input", { bubbles: true }));
    });
  };

  // 2, 3, and 4 lines wrap (data-multiline) but stay non-scrollable (no data-overflowing).
  for (const count of [2, 3, 4]) {
    await setInput(Array.from({ length: count }, (_, i) => `line ${i + 1}`).join("\n"));
    expect(field.hasAttribute("data-multiline")).toBe(true);
    expect(field.hasAttribute("data-overflowing")).toBe(false);
  }

  // 5+ lines cross the 4-line cap and activate vertical scrolling.
  await setInput("1\n2\n3\n4\n5");
  expect(field.hasAttribute("data-multiline")).toBe(true);
  expect(field.hasAttribute("data-overflowing")).toBe(true);

  // Shrinking back to 3 lines drops data-overflowing and clears any scrolling mark.
  field.setAttribute(SCROLLING_ATTRIBUTE, "");
  await setInput("1\n2\n3");
  expect(field.hasAttribute("data-overflowing")).toBe(false);
  expect(field.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);
});

test("scroll-only thumb stays hidden on mount, focus, click, and typing, and appears only on active scroll", () => {
  const doc = installDom();
  const textarea = doc.createElement("textarea");
  textarea.className = "cv-annotation-editor__field";
  textarea.setAttribute(SCROLL_ONLY_THUMB_ATTRIBUTE, "");
  textarea.style.overflowY = "auto";
  Object.defineProperty(textarea, "scrollHeight", { value: 240, configurable: true });
  Object.defineProperty(textarea, "clientHeight", { value: 96, configurable: true });
  doc.body.appendChild(textarea);

  let nextTimer = 1;
  const scheduled = new Map<number, () => void>();
  const timers: ScrollTimers = {
    set: (fn, _ms) => {
      const id = nextTimer++;
      scheduled.set(id, fn);
      return id;
    },
    clear: (id) => {
      scheduled.delete(id as number);
    },
  };
  installScrollingMarks(doc, timers);

  const fireScroll = () => {
    textarea.dispatchEvent(new doc.defaultView!.Event("scroll"));
    return textarea.hasAttribute(SCROLLING_ATTRIBUTE);
  };

  // Mount / programmatic scroll: thumb stays hidden.
  expect(fireScroll()).toBe(false);

  // Click / pointerdown to focus: thumb stays hidden.
  textarea.dispatchEvent(new doc.defaultView!.Event("pointerdown", { bubbles: true, composed: true }));
  expect(fireScroll()).toBe(false);

  // Typing characters or pressing Enter (caret auto-scroll): thumb stays hidden.
  for (const key of ["a", "Enter", "Backspace", "ArrowDown"]) {
    textarea.dispatchEvent(new doc.defaultView!.KeyboardEvent("keydown", { key, bubbles: true }));
    expect(fireScroll()).toBe(false);
  }

  // Explicit scroll inside the textarea via PageDown: thumb appears, then clears after idle timer.
  textarea.dispatchEvent(new doc.defaultView!.KeyboardEvent("keydown", { key: "PageDown", bubbles: true }));
  expect(fireScroll()).toBe(true);
  expect(scheduled.size).toBe(1);
  for (const fn of Array.from(scheduled.values())) fn();
  scheduled.clear();
  expect(textarea.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);

  // Active wheel scroll inside the overflowing textarea: thumb appears and clears after idle.
  const wheel = new doc.defaultView!.Event("wheel", { bubbles: true, composed: true }) as WheelEvent;
  Object.defineProperty(wheel, "deltaX", { value: 0 });
  Object.defineProperty(wheel, "deltaY", { value: 24 });
  Object.defineProperty(wheel, "composedPath", { value: () => [textarea, doc.body, doc.documentElement] });
  textarea.dispatchEvent(wheel);
  expect(textarea.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
  for (const fn of Array.from(scheduled.values())) fn();
  scheduled.clear();
  expect(textarea.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);

  // Direct unit check on isUserScroll timing boundary.
  expect(
    isUserScroll(textarea, { at: 100, target: textarea, path: [textarea], type: "wheel" }, 100 + SCROLLING_HIDE_MS),
  ).toBe(true);
  expect(
    isUserScroll(textarea, { at: 100, target: textarea, path: [textarea], type: "wheel" }, 100 + SCROLLING_HIDE_MS + 1),
  ).toBe(false);
});

test("scroll-only thumb CSS hides the thumb at rest and reveals it only while scrolling or active", () => {
  expect(SCROLL_ONLY_THUMB_CSS).toContain("--cmux-scroll-only-thumb: transparent;");
  expect(SCROLL_ONLY_THUMB_CSS).toContain(`[${SCROLL_ONLY_THUMB_ATTRIBUTE}][${SCROLLING_ATTRIBUTE}]`);
  expect(SCROLL_ONLY_THUMB_CSS).toContain("background: var(--cmux-scroll-only-thumb) padding-box;");
  expect(SCROLL_ONLY_THUMB_CSS).toContain(`[${SCROLL_ONLY_THUMB_ATTRIBUTE}]::-webkit-scrollbar-thumb:active`);

  const annotationsCss = readFileSync(join(import.meta.dir, "annotations.css"), "utf8");
  const multilineBlock = annotationsCss.match(/\.cv-annotation-editor__field\[data-multiline\]\s*\{([^}]*)\}/);
  expect(multilineBlock).not.toBeNull();
  expect(multilineBlock![1]).not.toContain("overflow-y: auto");
  const overflowingBlock = annotationsCss.match(/\.cv-annotation-editor__field\[data-overflowing\]\s*\{([^}]*)\}/);
  expect(overflowingBlock).not.toBeNull();
  expect(overflowingBlock![1]).toContain("overflow-y: auto");
});

test("annotation editor shares the composer & Session Info floating surface tokens across all themes", async () => {
  const doc = installDom();
  const { render } = mountEditor(doc, "");
  await render();

  const editor = doc.querySelector<HTMLElement>(".cv-annotation-editor")!;
  expect(editor).not.toBeNull();
  // Floating popover material (never .ui-glass-content, which strips backdrop blur and glass rim).
  expect(editor.dataset.surfaceRole).toBe("popover");
  expect(editor.dataset.surfaceMaterial).toBe("floating");
  expect(editor.classList.contains("ui-glass")).toBe(true);
  expect(editor.classList.contains("ui-glass-transient")).toBe(true);
  expect(editor.classList.contains("ui-glass-floats")).toBe(true);
  expect(editor.classList.contains("ui-glass-content")).toBe(false);
  expect(editor.hasAttribute("data-composer-material")).toBe(true);

  // Verify token parity directly against composerStates.css and sessionInfo.css.
  const editorThemeCss = readFileSync(join(import.meta.dir, "../theme/annotationEditor.css"), "utf8");
  const composerStatesCss = readFileSync(join(import.meta.dir, "../agent-session/acpmux/composerStates.css"), "utf8");
  const sessionInfoCss = readFileSync(
    join(import.meta.dir, "../agent-session/acpmux/session-info/sessionInfo.css"),
    "utf8",
  );

  // Live glass tint + backdrop match the composer stack, with composerMaterial fallback off-chat.
  expect(editorThemeCss).toContain(
    "--ui-surface-fill: var(--acpmux-stack-tint, var(--composer-material-tint, var(--surface-popover-fill)));",
  );
  expect(editorThemeCss).toContain("--glass-backdrop: var(\n    --acpmux-stack-backdrop,");
  expect(composerStatesCss).toContain("--glass-tint: var(--acpmux-stack-tint);");
  expect(composerStatesCss).toContain("--glass-backdrop: var(--acpmux-stack-backdrop);");

  // Solid / glass-off / Reduce Transparency fill uses the exact same --acpmux-composer-solid token
  // as both the composer and Session Info (with --composer-material-solid fallback for viewers).
  expect(editorThemeCss).toContain(
    "--glass-opaque: var(--acpmux-composer-solid, var(--composer-material-solid, var(--glass-surface)));",
  );
  expect(composerStatesCss).toContain("--glass-opaque: var(--acpmux-composer-solid);");
  expect(sessionInfoCss).toContain("--glass-opaque: var(--acpmux-composer-solid, var(--glass-surface));");

  // Stroke matches composer edge with composerMaterial fallback.
  expect(editorThemeCss).toContain(
    "--ui-surface-stroke: var(--acpmux-composer-edge, var(--composer-material-edge, var(--surface-popover-stroke)));",
  );
});

test("above-placed editor stays bottom-anchored across newline add/delete without snapping top or leaking scrollTop", async () => {
  const doc = installDom();
  const linesHeight = (value: string) => Math.max(1, value.split("\n").length) * 24;
  const { render } = mountEditor(doc, "first line", linesHeight, { selectionY: 240 });
  await render();

  const editor = doc.querySelector<HTMLElement>(".cv-annotation-editor")!;
  const field = doc.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;
  expect(editor.dataset.anchor).toBe("bottom");
  // spanTop (above the marker at 215) - GAP (8) = 207: bottom edge stays pinned here for every line count.
  expect(editor.style.top).toBe("207px");
  expect(editor.style.height).toBe("44px");
  expect(field.style.height).toBe("24px");

  const setInput = async (next: string, simulatedPreResizeScrollTop = 0) => {
    const setter = Object.getOwnPropertyDescriptor(doc.defaultView!.HTMLTextAreaElement.prototype, "value")!.set!;
    await act(async () => {
      field.scrollTop = simulatedPreResizeScrollTop;
      setter.call(field, next);
      field.dispatchEvent(new doc.defaultView!.Event("input", { bubbles: true }));
    });
  };

  // Typing Shift+Enter across lines 2..4 grows height smoothly from the pinned bottom edge,
  // sizes the textarea immediately, and clears any pre-resize browser scrollTop jump.
  for (const [count, editorHeight, fieldHeight] of [
    [2, "68px", "48px"],
    [3, "92px", "72px"],
    [4, "116px", "96px"],
  ] as const) {
    await setInput(Array.from({ length: count }, (_, i) => `line ${i + 1}`).join("\n"), 24);
    expect(editor.dataset.anchor).toBe("bottom");
    expect(editor.style.top).toBe("207px");
    expect(editor.style.height).toBe(editorHeight);
    expect(field.style.height).toBe(fieldHeight);
    expect(field.scrollTop).toBe(0);
  }

  // Past the 4-line cap, height stays capped and user/caret scrollTop is preserved.
  await setInput("1\n2\n3\n4\n5", 24);
  expect(editor.dataset.anchor).toBe("bottom");
  expect(editor.style.top).toBe("207px");
  expect(editor.style.height).toBe("116px");
  expect(field.style.height).toBe("96px");
  expect(field.scrollTop).toBe(24);

  // Backspacing newlines shrinks back down while keeping the bottom anchor edge stationary.
  for (const [count, editorHeight, fieldHeight] of [
    [4, "116px", "96px"],
    [3, "92px", "72px"],
    [2, "68px", "48px"],
    [1, "44px", "24px"],
  ] as const) {
    await setInput(Array.from({ length: count }, (_, i) => `line ${i + 1}`).join("\n"), 12);
    expect(editor.dataset.anchor).toBe("bottom");
    expect(editor.style.top).toBe("207px");
    expect(editor.style.height).toBe(editorHeight);
    expect(field.style.height).toBe(fieldHeight);
    expect(field.scrollTop).toBe(0);
  }
});

test("below-placed editor stays top-anchored when unclamped and bottom-anchored when clamped at band bottom", async () => {
  const doc = installDom();
  const linesHeight = (value: string) => Math.max(1, value.split("\n").length) * 24;
  // Selection near top of clip (y = 20, bottom = 40) places the editor below at top = 48px.
  const { render } = mountEditor(doc, "one", linesHeight, {
    selectionY: 20,
    clip: { top: 0, bottom: 132 },
  });
  await render();

  const editor = doc.querySelector<HTMLElement>(".cv-annotation-editor")!;
  const field = doc.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;
  expect(editor.dataset.anchor).toBe("top");
  expect(editor.style.top).toBe("48px");
  expect(editor.style.height).toBe("44px");

  const setInput = async (next: string) => {
    const setter = Object.getOwnPropertyDescriptor(doc.defaultView!.HTMLTextAreaElement.prototype, "value")!.set!;
    await act(async () => {
      setter.call(field, next);
      field.dispatchEvent(new doc.defaultView!.Event("input", { bubbles: true }));
    });
  };

  // Line 2 (48 + 68 = 116 <= 124) stays top-anchored at 48px.
  await setInput("one\ntwo");
  expect(editor.dataset.anchor).toBe("top");
  expect(editor.style.top).toBe("48px");
  expect(editor.style.height).toBe("68px");

  // Line 3 (48 + 92 = 140 > 124) clamps at clip.bottom - GAP (124px) and anchors to the bottom edge;
  // growing to line 4 (height 116 <= clip band 116) keeps that bottom edge stationary at 124px instead of snapping top upward.
  await setInput("one\ntwo\nthree");
  expect(editor.dataset.anchor).toBe("bottom");
  expect(editor.style.top).toBe("124px");
  expect(editor.style.height).toBe("92px");

  await setInput("one\ntwo\nthree\nfour");
  expect(editor.dataset.anchor).toBe("bottom");
  expect(editor.style.top).toBe("124px");
  expect(editor.style.height).toBe("116px");
});

test("editor CSS anchors bottom-pinned growth via translate, clips non-scrolling containers, and keeps field pre-wrap", () => {
  const annotationsCss = readFileSync(join(import.meta.dir, "annotations.css"), "utf8");

  const editorBlock = annotationsCss.match(/\.cv-annotation-layer \.cv-annotation-editor\s*\{([^}]*)\}/);
  expect(editorBlock).not.toBeNull();
  expect(editorBlock![1]).toContain("overflow: clip;");

  const bottomAnchorBlock = annotationsCss.match(
    /\.cv-annotation-layer \.cv-annotation-editor\[data-anchor="bottom"\]\s*\{([^}]*)\}/,
  );
  expect(bottomAnchorBlock).not.toBeNull();
  expect(bottomAnchorBlock![1]).toContain("translate: 0 -100%;");
  expect(bottomAnchorBlock![1]).toContain("transform-origin: 0 100%;");

  const bodyBlock = annotationsCss.match(/\.cv-annotation-editor__body\s*\{([^}]*)\}/);
  expect(bodyBlock).not.toBeNull();
  expect(bodyBlock![1]).toContain("overflow: clip;");

  const fieldBlock = annotationsCss.match(/\.cv-annotation-editor__field\s*\{([^}]*)\}/);
  expect(fieldBlock).not.toBeNull();
  expect(fieldBlock![1]).toContain("white-space: pre-wrap;");
  expect(fieldBlock![1]).not.toContain("white-space: nowrap;");
  expect(fieldBlock![1]).not.toMatch(/\b(inset|bottom)\s*:/);
});
