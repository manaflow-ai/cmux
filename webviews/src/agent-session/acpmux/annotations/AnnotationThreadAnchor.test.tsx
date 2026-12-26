// l10n-allow-file: test fixture transcript rows, not shipped UI.
// Transcript annotations anchor inside .acpmux-thread so markers ride VirtualTranscript's WAAPI
// `translate` animations (composer field growth, composer hat resizes, send glides) as well as
// .acpmux-scroll native scroll without detaching from their words.
import { afterAll, afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { AnnotationLayer } from "./AnnotationLayer";
import { addAnnotation, resetAnnotationStore } from "./annotationModel";

const frames = {
  requestAnimationFrame: globalThis.requestAnimationFrame,
  cancelAnimationFrame: globalThis.cancelAnimationFrame,
};
const scope = globalThis as Record<string, unknown>;
let nextFrameId = 1;
const queuedFrames = new Map<number, FrameRequestCallback>();
const scheduleFrame = (callback: FrameRequestCallback): number => {
  const id = nextFrameId++;
  queuedFrames.set(id, callback);
  return id;
};
const cancelFrame = (id: number) => {
  queuedFrames.delete(id);
};
const flushFrames = () => {
  while (queuedFrames.size > 0) {
    const batch = [...queuedFrames.values()];
    queuedFrames.clear();
    for (const callback of batch) callback(0);
  }
};
scope.requestAnimationFrame = scheduleFrame;
scope.cancelAnimationFrame = cancelFrame;

afterAll(async () => {
  await settleReact();
  for (const [key, value] of Object.entries(frames)) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
});

let dom: JSDOM | undefined;
let root: Root | undefined;
const saved = new Map<string, unknown>();
const GLOBALS = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Element",
  "Node",
  "NodeFilter",
  "Range",
  "DOMRect",
  "getComputedStyle",
  "IS_REACT_ACT_ENVIRONMENT",
];
const rect = (x: number, y: number, width: number, height: number): DOMRect =>
  ({ x, y, left: x, top: y, right: x + width, bottom: y + height, width, height, toJSON: () => ({}) }) as DOMRect;

const SESSION = "annotation-thread-anchor-test";

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><div id=mount></div></body></html>", { url: "http://localhost/" });
  queuedFrames.clear();
  dom.window.requestAnimationFrame = scheduleFrame;
  dom.window.cancelAnimationFrame = cancelFrame;
  for (const key of GLOBALS) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    NodeFilter: dom.window.NodeFilter,
    Range: dom.window.Range,
    DOMRect: class {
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
      toJSON() {
        return {};
      }
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("mount")!);
});

afterEach(async () => {
  resetAnnotationStore();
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

test("AnnotationLayer anchors markers inside .acpmux-thread so they ride thread translate", async () => {
  const doc = dom!.window.document;
  const scroller = doc.createElement("div");
  scroller.className = "acpmux-scroll";
  scroller.style.contain = "strict";
  const spacer = doc.createElement("div");
  spacer.className = "acpmux-spacer";
  const thread = doc.createElement("div");
  thread.className = "acpmux-thread";
  thread.style.position = "absolute";
  const row = doc.createElement("div");
  row.className = "acpmux-row acpmux-assistant";
  row.setAttribute("data-row-id", "r1");
  row.setAttribute("data-message-id", "r1");
  const md = doc.createElement("div");
  md.className = "cv-md";
  const p = doc.createElement("p");
  p.textContent = "Auto-boot a fresh host from our pre-baked snapshot.";
  md.appendChild(p);
  row.appendChild(md);
  thread.appendChild(row);
  spacer.appendChild(thread);
  scroller.appendChild(spacer);
  doc.body.appendChild(scroller);

  scroller.getBoundingClientRect = () => rect(0, 0, 800, 600);
  Object.defineProperty(scroller, "clientWidth", { value: 800 });
  thread.getBoundingClientRect = () => rect(0, 0, 800, 120);
  Object.defineProperty(thread, "clientWidth", { value: 800 });
  dom!.window.Range.prototype.getClientRects = () => [rect(100, 40, 80, 18)] as unknown as DOMRectList;
  dom!.window.Range.prototype.getBoundingClientRect = () => rect(100, 40, 80, 18);

  addAnnotation(SESSION, "snapshot", { messageId: "r1", startOffset: 42, endOffset: 50 });

  await act(async () => {
    root!.render(<AnnotationLayer sessionId={SESSION} doc={doc} />);
  });
  await act(async () => {
    flushFrames();
  });

  const layer = thread.querySelector<HTMLElement>(".cv-annotation-markers--anchored");
  expect(layer).not.toBeNull();
  expect(layer!.parentElement).toBe(thread);
  expect(scroller.querySelector(":scope > .cv-annotation-markers--anchored")).toBeNull();
});
