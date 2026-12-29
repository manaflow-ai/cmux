// l10n-allow-file: test fixtures.
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { installDom } from "../src/pages/settings/testDom";

const restore = installDom();
afterAll(() => restore());

const { thoughtLayout } = await import("../src/agent-session/acpmux/conversation/thoughtRowModel");
const { hoverCardSide } = await import("../src/agent-session/acpmux/started/sessionHoverCardModel");
const { hunkAnchorRow } = await import("../src/diff-viewer/revert");
const { tickWatch } = await import("../src/agent-session/acpmux/tickWatch");

function setHidden(doc: Document, hidden: boolean) {
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    value: hidden ? "hidden" : "visible",
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    value: hidden,
  });
}

function dispatchVisibility(doc: Document, hidden: boolean) {
  setHidden(doc, hidden);
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

afterEach(() => {
  tickWatch({ stop: true });
  dispatchVisibility(document, false);
  document.body.innerHTML = "";
});

describe("Wave 79 hidden-tab layout-read and rAF loop guards", () => {
  test("thoughtLayout skips hidden getBoundingClientRect/scrollHeight/clientHeight reads and measures when visible", () => {
    const node = document.createElement("div");
    document.body.appendChild(node);
    let reads = 0;
    node.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 0,
        bottom: 48,
        left: 0,
        right: 200,
        width: 200,
        height: 48,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    Object.defineProperty(node, "scrollHeight", {
      configurable: true,
      get: () => {
        reads += 1;
        return 120;
      },
    });
    Object.defineProperty(node, "clientHeight", { configurable: true, get: () => 40 });
    Object.defineProperty(node, "scrollWidth", { configurable: true, get: () => 200 });
    Object.defineProperty(node, "clientWidth", { configurable: true, get: () => 200 });

    dispatchVisibility(document, true);
    expect(thoughtLayout.height(node)).toBe(0);
    expect(thoughtLayout.contentHeight(node)).toBe(0);
    expect(thoughtLayout.cut(node)).toBe(false);
    expect(reads).toBe(0);

    dispatchVisibility(document, false);
    expect(thoughtLayout.height(node)).toBe(48);
    expect(thoughtLayout.contentHeight(node)).toBe(120);
    expect(thoughtLayout.cut(node)).toBe(true);
    expect(reads).toBe(3);
  });

  test("hoverCardSide returns bottom without reading layout rects while hidden and computes side when visible", () => {
    const p = document.createElement("p");
    const anchor = document.createElement("span");
    p.appendChild(anchor);
    document.body.appendChild(p);

    let reads = 0;
    p.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 0,
        bottom: 100,
        left: 0,
        right: 200,
        width: 200,
        height: 100,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    anchor.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 10,
        bottom: 30,
        left: 0,
        right: 80,
        width: 80,
        height: 20,
        x: 0,
        y: 10,
        toJSON: () => ({}),
      } as DOMRect;
    };

    dispatchVisibility(document, true);
    expect(hoverCardSide(anchor)).toBe("bottom");
    expect(reads).toBe(0);

    dispatchVisibility(document, false);
    expect(hoverCardSide(anchor)).toBe("top");
    expect(reads).toBe(2);
  });

  test("hunkAnchorRow uses DOM order without reading getBoundingClientRect while hidden and uses rects when visible", () => {
    const file = document.createElement("pre");
    const delRow = document.createElement("div");
    delRow.setAttribute("data-line-type", "change-deletion");
    delRow.setAttribute("data-line", "10");
    const addRow = document.createElement("div");
    addRow.setAttribute("data-line-type", "change-addition");
    addRow.setAttribute("data-line", "10");
    file.append(delRow, addRow);
    document.body.appendChild(file);

    let reads = 0;
    delRow.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 50,
        bottom: 70,
        left: 0,
        right: 100,
        width: 100,
        height: 20,
        x: 0,
        y: 50,
        toJSON: () => ({}),
      } as DOMRect;
    };
    addRow.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 20,
        bottom: 40,
        left: 0,
        right: 100,
        width: 100,
        height: 20,
        x: 0,
        y: 20,
        toJSON: () => ({}),
      } as DOMRect;
    };

    const fileDiff = {
      hunks: [
        {
          deletionStart: 10,
          additionStart: 10,
          hunkContent: [{ type: "change", deletions: 1, additions: 1 }],
        },
      ],
    } as unknown as Parameters<typeof hunkAnchorRow>[1];

    dispatchVisibility(document, true);
    expect(hunkAnchorRow(delRow, fileDiff, 0)).toBe(delRow);
    expect(reads).toBe(0);

    dispatchVisibility(document, false);
    expect(hunkAnchorRow(delRow, fileDiff, 0)).toBe(addRow);
    expect(reads).toBe(2);
  });

  test("tickWatch refuses to start while hidden and stops its rAF loop automatically when the page hides", () => {
    const scroller = document.createElement("div");
    scroller.className = "acpmux-scroll";
    document.body.appendChild(scroller);

    const frames = new Map<number, FrameRequestCallback>();
    let nextId = 0;
    const origRaf = globalThis.requestAnimationFrame;
    const origCancel = globalThis.cancelAnimationFrame;
    globalThis.requestAnimationFrame = (cb) => {
      const id = ++nextId;
      frames.set(id, cb);
      return id;
    };
    globalThis.cancelAnimationFrame = (id) => {
      frames.delete(id);
    };

    try {
      dispatchVisibility(document, true);
      expect(tickWatch()).toEqual({ error: "page hidden" });
      expect(frames.size).toBe(0);

      dispatchVisibility(document, false);
      expect(tickWatch()).toEqual({ started: true });
      expect(frames.size).toBe(1);

      dispatchVisibility(document, true);
      expect(frames.size).toBe(0);
      expect(tickWatch({ stop: true })).toEqual({ error: "no watch" });
    } finally {
      globalThis.requestAnimationFrame = origRaf;
      globalThis.cancelAnimationFrame = origCancel;
    }
  });
});
