// Component tests for attaching images and videos inside the annotation comment editor:
// picker (choose), paste (files + items + HTML data URI), drag-and-drop (drop + dragend cleanup),
// video poster thumbnail, wrapped refusal note outside the chip row, and keeping create-mode
// annotations that have attachments on outside clicks.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../test/support/domTeardown";
import { ownsPaste } from "../agent-session/acpmux/composer/pasteAnywhere";
import {
  AnnotationOverlay,
  type AnnotationAttachKind,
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
  attach: "Attach files",
  removeAttachment: (name) => `Remove ${name}`,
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
    "Event",
    "File",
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
    Event: dom.window.Event,
    File: dom.window.File,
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
  annotation: OverlayAnnotation,
  overrides: Partial<AnnotationOverlayStore<OverlayAnnotation, OverlayCandidate>> = {},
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
  const rect = new DOMRect(40, 200, 100, 20);
  range.getClientRects = () => [rect] as unknown as DOMRectList;
  range.getBoundingClientRect = () => rect;

  const surface: AnnotationSurface<OverlayAnnotation, OverlayCandidate> = {
    candidate: () => undefined,
    range: () => range,
    clip: () => ({ top: 0, bottom: 600 }),
    bounds: () => ({ left: 0, right: 800 }),
    watched: () => ({ root: scroller }),
    keeps: () => false,
    scroller: () => scroller,
  };
  const store: AnnotationOverlayStore<OverlayAnnotation, OverlayCandidate> = {
    draft: { annotations: [annotation], editing: { id: annotation.id, mode: "create" } },
    add: () => {},
    setComment: () => {},
    remove: () => {},
    open: () => {},
    focus: () => {},
    ...overrides,
  };
  root = createRoot(doc.getElementById("host")!);
  return {
    render: async (nextStore = store) => {
      await act(async () => {
        root!.render(<AnnotationOverlay doc={doc} enabled surface={surface} store={nextStore} labels={LABELS} />);
      });
    },
  };
}

test("picker, paste (files + HTML img), and drop forward exact gesture kinds and clear composer drag", async () => {
  const doc = installDom();
  const calls: Array<{ id: string; names: string[]; kind?: AnnotationAttachKind }> = [];
  const { render } = mountEditor(
    doc,
    { id: "a1", number: 1 },
    {
      attach: async (id, files, kind) => {
        calls.push({ id, names: files.map((f) => f.name), kind });
        return undefined;
      },
    },
  );
  await render();

  const editor = doc.querySelector<HTMLElement>(".cv-annotation-editor")!;
  const attachBtn = doc.querySelector<HTMLButtonElement>(".cv-annotation-editor__attach")!;
  const input = doc.querySelector<HTMLInputElement>('input[type="file"]')!;
  expect(editor).not.toBeNull();
  expect(attachBtn).not.toBeNull();
  expect(ownsPaste(attachBtn)).toBe(true);

  // 1. Paperclip file picker -> kind: "choose"
  const picked = new File([new Uint8Array([1, 2, 3])], "Screen Recording.mov", { type: "video/quicktime" });
  Object.defineProperty(input, "files", { value: [picked], configurable: true });
  await act(async () => {
    input.dispatchEvent(new doc.defaultView!.Event("change", { bubbles: true }));
  });
  expect(calls[0]).toEqual({ id: "a1", names: ["Screen Recording.mov"], kind: "choose" });

  // 2. Paste via clipboardData.items (when files is empty) on the editor surface -> kind: "paste"
  const pastedPng = new File([new Uint8Array([0x89, 0x50, 0x4e, 0x47])], "pasted.png", { type: "image/png" });
  await act(async () => {
    const pasteEvent = new doc.defaultView!.Event("paste", { bubbles: true, cancelable: true });
    Object.defineProperty(pasteEvent, "clipboardData", {
      value: {
        files: [],
        items: [{ kind: "file", getAsFile: () => pastedPng }],
        getData: () => "",
      },
    });
    attachBtn.dispatchEvent(pasteEvent);
  });
  expect(calls[1]).toEqual({ id: "a1", names: ["pasted.png"], kind: "paste" });

  // 3. Paste HTML data-URI image -> kind: "paste"
  const bigPngBase64 = btoa("A".repeat(300));
  await act(async () => {
    const pasteEvent = new doc.defaultView!.Event("paste", { bubbles: true, cancelable: true });
    Object.defineProperty(pasteEvent, "clipboardData", {
      value: {
        files: [],
        items: [],
        getData: (type: string) => (type === "text/html" ? `<img src="data:image/png;base64,${bigPngBase64}">` : ""),
      },
    });
    editor.dispatchEvent(pasteEvent);
  });
  expect(calls[2]).toEqual({ id: "a1", names: ["image.png"], kind: "paste" });

  // 4. Drag and drop -> kind: "drop" and dispatches dragend on document to reset composer drop overlay
  let dragendFired = false;
  doc.addEventListener("dragend", () => {
    dragendFired = true;
  });
  const droppedVid = new File([new Uint8Array([0, 0, 0, 20])], "demo.mp4", { type: "video/mp4" });
  await act(async () => {
    const dropEvent = new doc.defaultView!.Event("drop", { bubbles: true, cancelable: true });
    Object.defineProperty(dropEvent, "dataTransfer", {
      value: { types: ["Files"], files: [droppedVid], items: [] },
    });
    editor.dispatchEvent(dropEvent);
  });
  expect(dragendFired).toBe(true);
  expect(calls[3]).toEqual({ id: "a1", names: ["demo.mp4"], kind: "drop" });
});

test("video poster renders as thumbnail and refusal note renders outside the chip row and expands editor height", async () => {
  const doc = installDom();
  const poster = "data:image/jpeg;base64,/9j/4AAQ";
  const refusal = "Screen Recording 2026-12-17 at 6.31.21 PM.mov is not an image, PDF, or text file";
  const { render } = mountEditor(
    doc,
    {
      id: "a1",
      number: 1,
      attachments: [
        { id: "v1", name: "demo.mov", kind: "link", mimeType: "video/quicktime", poster },
        { id: "p1", name: "shot.png", kind: "image", mimeType: "image/png", data: "AAAA" },
      ],
    },
    {
      attach: async () => refusal,
    },
  );
  await render();

  const editor = doc.querySelector<HTMLElement>(".cv-annotation-editor")!;
  const thumbs = Array.from(doc.querySelectorAll<HTMLImageElement>(".cv-annotation-editor__file-thumb"));
  expect(thumbs.map((img) => img.src)).toEqual([poster, "data:image/png;base64,AAAA"]);

  const heightBefore = parseInt(editor.style.height, 10);
  const input = doc.querySelector<HTMLInputElement>('input[type="file"]')!;
  const bad = new File([new Uint8Array([1, 2])], "archive.bin", { type: "application/octet-stream" });
  Object.defineProperty(input, "files", { value: [bad], configurable: true });
  await act(async () => {
    input.dispatchEvent(new doc.defaultView!.Event("change", { bubbles: true }));
  });

  const note = doc.querySelector<HTMLElement>(".cv-annotation-editor__file-note")!;
  expect(note).not.toBeNull();
  expect(note.textContent).toBe(refusal);
  // Note is rendered as its own wrapping block outside the horizontal scrolling chip strip.
  expect(note.closest(".cv-annotation-editor__files")).toBeNull();
  const heightAfter = parseInt(editor.style.height, 10);
  expect(heightAfter).toBeGreaterThan(heightBefore);
});

test("clicking outside in create mode keeps an annotation that has an attached image/video even with empty text", async () => {
  const doc = installDom();
  let removed = false;
  const opened: Array<{ id: string; mode: "create" | "edit" } | undefined> = [];
  const { render } = mountEditor(
    doc,
    {
      id: "a1",
      number: 1,
      attachments: [{ id: "p1", name: "shot.png", kind: "image", mimeType: "image/png", data: "AAAA" }],
    },
    {
      attach: async () => undefined,
      remove: () => {
        removed = true;
      },
      open: (next) => {
        opened.push(next);
      },
    },
  );
  await render();

  const outside = doc.createElement("div");
  doc.body.appendChild(outside);
  await act(async () => {
    outside.dispatchEvent(new doc.defaultView!.Event("pointerdown", { bubbles: true, cancelable: true }));
  });

  expect(removed).toBe(false);
  expect(opened).toEqual([undefined]);
  const editor = doc.querySelector<HTMLElement>(".cv-annotation-editor")!;
  expect(editor.hasAttribute("data-shake")).toBe(false);
});
