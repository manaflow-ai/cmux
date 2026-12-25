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
  options?: {
    selectionY?: number;
    clip?: { top: number; bottom: number };
    mode?: "create" | "edit";
    keeps?: (target: Element) => boolean;
    extraAnnotations?: OverlayAnnotation[];
  },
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
  const annotations = [annotation, ...(options?.extraAnnotations ?? [])];
  const calls = {
    setComment: [] as Array<{ id: string; comment: string }>,
    remove: [] as string[],
    open: [] as Array<{ id: string; mode: "create" | "edit" } | undefined>,
    closed: 0,
    focus: 0,
  };
  const surface: AnnotationSurface<OverlayAnnotation, OverlayCandidate> = {
    candidate: () => undefined,
    range: () => range,
    clip: () => options?.clip ?? { top: 0, bottom: 600 },
    bounds: () => ({ left: 0, right: 800 }),
    watched: () => ({ root: scroller }),
    keeps: options?.keeps ?? (() => true),
    scroller: () => scroller,
  };
  const store: AnnotationOverlayStore<OverlayAnnotation, OverlayCandidate> = {
    draft: { annotations, editing: { id: "a1", mode: options?.mode ?? "create" } },
    add: () => {},
    setComment: (id, comment) => {
      calls.setComment.push({ id, comment });
    },
    remove: (id) => {
      calls.remove.push(id);
    },
    open: (next) => {
      calls.open.push(next);
    },
    focus: () => {
      calls.focus++;
    },
    closed: () => {
      calls.closed++;
    },
  };

  root = createRoot(doc.getElementById("host")!);
  return {
    scroller,
    calls,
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
  const fieldBlock = annotationsCss.match(/\.cv-annotation-editor__field\s*\{([^}]*)\}/);
  expect(fieldBlock).not.toBeNull();
  expect(fieldBlock![1]).toContain("white-space: pre-wrap");
  expect(fieldBlock![1]).toContain("overflow-wrap: break-word");
  expect(fieldBlock![1]).toContain("overflow: hidden");
  expect(fieldBlock![1]).not.toContain("overflow-y: auto");
  expect(fieldBlock![1]).not.toContain("inset:");
  const overflowingBlock = annotationsCss.match(/\.cv-annotation-editor__field\[data-overflowing\]\s*\{([^}]*)\}/);
  expect(overflowingBlock).not.toBeNull();
  expect(overflowingBlock![1]).toContain("overflow-y: auto");
  expect(annotationsCss).toContain("overflow: clip;");
  expect(annotationsCss).toContain("translate: 0 -100%;");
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

test("above-placed editor stays bottom-anchored with constant top and clears transient scrollTop/scrollLeft on Shift+Enter, soft-wrap, and deletion", async () => {
  const doc = installDom();
  const linesHeight = (value: string) => {
    const hard = value.split("\n");
    const wrapped = hard.reduce((sum, line) => sum + Math.max(1, Math.ceil(line.length / 22)), 0);
    return Math.max(1, wrapped) * 24;
  };
  const { render } = mountEditor(doc, "", linesHeight, { selectionY: 200 });
  await render();

  const editor = doc.querySelector<HTMLElement>(".cv-annotation-editor")!;
  const field = doc.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;
  expect(editor.dataset.anchor).toBe("bottom");
  const initialTop = editor.style.top;
  expect(editor.style.height).toBe("44px");
  expect(field.style.height).toBe("24px");

  const setInput = async (next: string, preScrollTop = 0, preScrollLeft = 0) => {
    const setter = Object.getOwnPropertyDescriptor(doc.defaultView!.HTMLTextAreaElement.prototype, "value")!.set!;
    await act(async () => {
      field.scrollTop = preScrollTop;
      field.scrollLeft = preScrollLeft;
      setter.call(field, next);
      field.dispatchEvent(new doc.defaultView!.Event("input", { bubbles: true }));
    });
  };

  // Shift+Enter multiline growth keeps bottom edge stationary and clears pre-resize scrollTop.
  await setInput("hello\nworld", 24, 0);
  expect(editor.hasAttribute("data-resize-ready")).toBe(true);
  expect(editor.dataset.anchor).toBe("bottom");
  expect(editor.style.top).toBe(initialTop);
  expect(editor.style.height).toBe("68px");
  expect(field.style.height).toBe("48px");
  expect(field.scrollTop).toBe(0);
  expect(field.scrollLeft).toBe(0);

  // Soft-wrapped continuous text clears horizontal scrollLeft and grows cleanly without jolting top.
  await setInput("abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklm", 24, 18);
  expect(editor.dataset.anchor).toBe("bottom");
  expect(editor.style.top).toBe(initialTop);
  expect(editor.style.height).toBe("92px");
  expect(field.style.height).toBe("72px");
  expect(field.scrollTop).toBe(0);
  expect(field.scrollLeft).toBe(0);

  // Past the 4-line cap, user scrollTop is preserved; shrinking back within 4 lines resets scrollTop to 0.
  await setInput("1\n2\n3\n4\n5", 24, 0);
  expect(editor.style.height).toBe("116px");
  expect(field.style.height).toBe("96px");
  expect(field.scrollTop).toBe(24);

  await setInput("back to one line", 24, 10);
  expect(editor.style.top).toBe(initialTop);
  expect(editor.style.height).toBe("44px");
  expect(field.style.height).toBe("24px");
  expect(field.scrollTop).toBe(0);
  expect(field.scrollLeft).toBe(0);
});

test("below-placed editor stays top-anchored when unclamped and glides without flipping anchor when hitting bottom clip", async () => {
  const doc = installDom();
  const linesHeight = (value: string) => Math.max(1, value.split("\n").length) * 24;
  // Near top of clip so editor is placed below selection, with tight bottom clip to test clamping on growth.
  const { render } = mountEditor(doc, "", linesHeight, { selectionY: 20, clip: { top: 0, bottom: 112 } });
  await render();

  const editor = doc.querySelector<HTMLElement>(".cv-annotation-editor")!;
  const field = doc.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;
  expect(editor.dataset.anchor).toBe("top");
  expect(editor.style.top).toBe("48px");
  expect(editor.style.height).toBe("44px");

  const setter = Object.getOwnPropertyDescriptor(doc.defaultView!.HTMLTextAreaElement.prototype, "value")!.set!;
  await act(async () => {
    setter.call(field, "line 1\nline 2");
    field.dispatchEvent(new doc.defaultView!.Event("input", { bubbles: true }));
  });

  // Anchor stays "top" (never teleports translate: 0 -100%), while data-nudge-transition glides top + height together.
  expect(editor.dataset.anchor).toBe("top");
  expect(editor.hasAttribute("data-nudge-transition")).toBe(true);
  expect(editor.style.height).toBe("68px");
  expect(editor.style.top).toBe("36px");
});

test("clicking outside dismisses empty create popover and removes empty annotation", async () => {
  const doc = installDom();
  const { calls, render } = mountEditor(doc, "", undefined, { keeps: () => false });
  await render();
  const bg = doc.createElement("div");
  doc.body.appendChild(bg);
  await act(async () => {
    bg.dispatchEvent(new doc.defaultView!.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
  });
  expect(calls.remove).toEqual(["a1"]);
  expect(doc.querySelector(".cv-annotation-editor")?.hasAttribute("data-shake")).toBe(false);
});

test("clicking outside dismisses drafted create popover without shaking or swallowing the click", async () => {
  const doc = installDom();
  const { calls, render } = mountEditor(doc, "", undefined, { keeps: () => false });
  await render();
  const field = doc.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;
  const setter = Object.getOwnPropertyDescriptor(doc.defaultView!.HTMLTextAreaElement.prototype, "value")!.set!;
  await act(async () => {
    setter.call(field, "fff\n");
    field.dispatchEvent(new doc.defaultView!.Event("input", { bubbles: true }));
  });

  const bg = doc.createElement("button");
  let bgClicked = false;
  bg.addEventListener("click", () => {
    bgClicked = true;
  });
  doc.body.appendChild(bg);

  await act(async () => {
    bg.dispatchEvent(new doc.defaultView!.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    bg.click();
  });
  expect(calls.setComment).toEqual([{ id: "a1", comment: "fff\n" }]);
  expect(calls.open).toEqual([undefined]);
  expect(bgClicked).toBe(true);
  expect(doc.querySelector(".cv-annotation-editor")?.hasAttribute("data-shake")).toBe(false);
});

test("clicking Annotation chip × works immediately while drafted popover is open", async () => {
  const doc = installDom();
  const { calls, render } = mountEditor(doc, "", undefined, { keeps: () => true });
  await render();
  const field = doc.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;
  const setter = Object.getOwnPropertyDescriptor(doc.defaultView!.HTMLTextAreaElement.prototype, "value")!.set!;
  await act(async () => {
    setter.call(field, "fff\n");
    field.dispatchEvent(new doc.defaultView!.Event("input", { bubbles: true }));
  });

  const chip = doc.createElement("div");
  chip.className = "cv-annotation-chip";
  const removeBtn = doc.createElement("button");
  removeBtn.className = "cv-annotation-chip__remove";
  let removedAll = false;
  removeBtn.addEventListener("click", () => {
    removedAll = true;
  });
  chip.appendChild(removeBtn);
  doc.body.appendChild(chip);

  await act(async () => {
    removeBtn.dispatchEvent(new doc.defaultView!.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    removeBtn.click();
  });
  expect(removedAll).toBe(true);
  expect(calls.open).toEqual([undefined]);
  expect(calls.setComment).toEqual([]);
});

test("clicking preview card 🗑️ works immediately while drafted popover is open", async () => {
  const doc = installDom();
  const { calls, render } = mountEditor(doc, "", undefined, { keeps: () => false });
  await render();
  const field = doc.querySelector<HTMLTextAreaElement>(".cv-annotation-editor__field")!;
  const setter = Object.getOwnPropertyDescriptor(doc.defaultView!.HTMLTextAreaElement.prototype, "value")!.set!;
  await act(async () => {
    setter.call(field, "fff\n");
    field.dispatchEvent(new doc.defaultView!.Event("input", { bubbles: true }));
  });

  const list = doc.createElement("div");
  list.className = "cv-annotation-list";
  const trashBtn = doc.createElement("button");
  trashBtn.className = "cv-annotation-list__action";
  trashBtn.dataset.action = "delete";
  trashBtn.dataset.annotationId = "a1";
  let deletedOne = false;
  trashBtn.addEventListener("click", () => {
    deletedOne = true;
  });
  list.appendChild(trashBtn);
  doc.body.appendChild(list);

  await act(async () => {
    trashBtn.dispatchEvent(new doc.defaultView!.MouseEvent("pointerdown", { bubbles: true, button: 0 }));
    trashBtn.click();
  });
  expect(deletedOne).toBe(true);
  expect(calls.open).toEqual([undefined]);
  expect(calls.setComment).toEqual([]);
});

test("Escape cancels and removes annotation in create mode", async () => {
  const doc = installDom();
  const { calls, render } = mountEditor(doc, "draft", undefined, { mode: "create" });
  await render();
  await act(async () => {
    doc.dispatchEvent(new doc.defaultView!.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  expect(calls.remove).toEqual(["a1"]);
  expect(calls.closed).toBe(1);
});

test("Escape closes cleanly without deleting in edit mode", async () => {
  const doc = installDom();
  const { calls, render } = mountEditor(doc, "saved", undefined, { mode: "edit" });
  await render();
  await act(async () => {
    doc.dispatchEvent(new doc.defaultView!.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  expect(calls.remove).toEqual([]);
  expect(calls.open).toEqual([undefined]);
  expect(calls.closed).toBe(1);
});
