import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { scrollActiveMenuRow } from "../src/agent-session/acpmux/scrollActiveMenuRow";
import { visibleRects } from "../src/annotations/annotationAnchor";
import { useViewerSend } from "../src/annotations/useViewerSend";
import { ViewerSendDock } from "../src/annotations/ViewerSendDock";
import { SceneReorderable } from "../src/apps/scene/SceneReorderable";
import type { SceneNode, SceneStore } from "../src/apps/scene/store";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
let dom: JSDOM | undefined;
let root: Root | undefined;

function installDom() {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const keys = [
    "window",
    "document",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "Event",
    "MouseEvent",
    "DOMRect",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ];
  for (const key of keys) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    DOMRect: class MockDOMRect {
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
        return {};
      }
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document;
}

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

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
    root = undefined;
  }
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

describe("Wave 71 hidden-tab guards", () => {
  test("scrollActiveMenuRow skips scrollIntoView while hidden", () => {
    const doc = installDom();
    const menu = doc.createElement("div");
    const row = doc.createElement("div");
    row.id = "menu-row-1";
    let scrolls = 0;
    row.scrollIntoView = () => {
      scrolls += 1;
    };
    menu.appendChild(row);
    doc.body.appendChild(menu);

    setHidden(doc, true);
    scrollActiveMenuRow(menu, "menu-row-1");
    expect(scrolls).toBe(0);

    setHidden(doc, false);
    scrollActiveMenuRow(menu, "menu-row-1");
    expect(scrolls).toBe(1);
  });

  test("visibleRects returns empty without reading range rects while hidden", () => {
    const doc = installDom();
    const p = doc.createElement("p");
    p.textContent = "annotated text";
    doc.body.appendChild(p);
    const range = doc.createRange();
    range.selectNodeContents(p);
    let clientReads = 0;
    let boundingReads = 0;
    range.getClientRects = () => {
      clientReads += 1;
      return [
        { top: 10, bottom: 26, left: 4, right: 84, width: 80, height: 16, x: 4, y: 10, toJSON: () => ({}) },
      ] as unknown as DOMRectList;
    };
    range.getBoundingClientRect = () => {
      boundingReads += 1;
      return {
        top: 10,
        bottom: 26,
        left: 4,
        right: 84,
        width: 80,
        height: 16,
        x: 4,
        y: 10,
        toJSON: () => ({}),
      } as DOMRect;
    };

    setHidden(doc, true);
    expect(visibleRects(range)).toEqual([]);
    expect(clientReads).toBe(0);
    expect(boundingReads).toBe(0);

    setHidden(doc, false);
    expect(visibleRects(range).length).toBe(1);
    expect(clientReads).toBe(1);
  });

  test("SceneReorderable rejects hidden drags and clears drop indicator on hide", async () => {
    const doc = installDom();
    const host = doc.createElement("div");
    doc.body.appendChild(host);
    root = createRoot(host);

    const nodes = new Map<string, SceneNode>([
      ["r1", { id: "r1", kind: "row", props: { reorderKey: "k1" }, children: [] } as unknown as SceneNode],
      ["r2", { id: "r2", kind: "row", props: { reorderKey: "k2" }, children: [] } as unknown as SceneNode],
    ]);
    const listNode = { id: "list", kind: "list", props: {}, children: ["r1", "r2"] } as unknown as SceneNode;
    const store = { getNode: (id: string) => nodes.get(id) } as unknown as SceneStore;
    const dispatches: unknown[] = [];

    await act(async () => {
      root!.render(
        <SceneReorderable
          node={listNode}
          store={store}
          dispatch={(...args) => dispatches.push(args)}
          rows={[
            { id: "r1", content: <span>One</span> },
            { id: "r2", content: <span>Two</span> },
          ]}
        />,
      );
    });

    const rowEls = [...host.querySelectorAll<HTMLDivElement>(".cmux-app-scene-move-row")];
    let rectReads = 0;
    for (const el of rowEls) {
      el.getBoundingClientRect = () => {
        rectReads += 1;
        return {
          top: 0,
          bottom: 40,
          left: 0,
          right: 200,
          width: 200,
          height: 40,
          x: 0,
          y: 0,
          toJSON: () => ({}),
        } as DOMRect;
      };
    }

    const makeDrag = (type: string, clientY = 30) => {
      const ev = new doc.defaultView!.Event(type, { bubbles: true, cancelable: true }) as Event & {
        clientY: number;
        dataTransfer: { effectAllowed: string; dropEffect: string; setData(): void };
      };
      ev.clientY = clientY;
      ev.dataTransfer = { effectAllowed: "", dropEffect: "", setData() {} };
      return ev;
    };

    // Visible drag sets dropEdge, then hiding clears it cleanly.
    await act(async () => {
      rowEls[0]!.dispatchEvent(makeDrag("dragstart"));
      rowEls[1]!.dispatchEvent(makeDrag("dragover", 35));
    });
    expect(rowEls[1]!.dataset.dropEdge).toBe("after");
    expect(rectReads).toBe(1);

    await act(async () => {
      dispatchVisibility(doc, true);
    });
    expect(rowEls[1]!.dataset.dropEdge).toBeUndefined();

    // Drag events while hidden do not read layout or dispatch move.
    await act(async () => {
      rowEls[0]!.dispatchEvent(makeDrag("dragstart"));
      rowEls[1]!.dispatchEvent(makeDrag("dragover", 35));
      rowEls[1]!.dispatchEvent(makeDrag("drop", 35));
    });
    expect(rectReads).toBe(1);
    expect(dispatches.length).toBe(0);
  });

  test("useViewerSend and ViewerSendDock skip hidden layout reads and retry dock spawn on visible return", async () => {
    const doc = installDom();
    const scroller = doc.createElement("div");
    let scrollerRectReads = 0;
    scroller.getBoundingClientRect = () => {
      scrollerRectReads += 1;
      return {
        top: 0,
        bottom: 600,
        left: 0,
        right: 800,
        width: 800,
        height: 600,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    const p = doc.createElement("p");
    p.textContent = "Hello annotation";
    scroller.appendChild(p);
    doc.body.appendChild(scroller);

    const range = doc.createRange();
    range.selectNodeContents(p);
    range.getClientRects = () =>
      [
        { top: 100, bottom: 120, left: 40, right: 160, width: 120, height: 20, x: 40, y: 100, toJSON: () => ({}) },
      ] as unknown as DOMRectList;

    let capturedSpawn: ((size: { width: number; height: number }) => { left: number; top: number } | null) | undefined;
    function Harness() {
      const { dock } = useViewerSend({
        store: {
          draft: {
            annotations: [{ id: "a1", quote: "Hello", annotation: "Note", number: 1 }],
            editing: undefined,
          },
        } as unknown as Parameters<typeof useViewerSend>[0]["store"],
        surface: {
          range: () => range,
        } as unknown as Parameters<typeof useViewerSend>[0]["surface"],
        scroller: () => scroller,
        sendAll: async () => true,
      });
      capturedSpawn = dock.spawn;
      return (
        <ViewerSendDock
          count={dock.count}
          labels={
            {
              send: "Send",
              sendTo: "Send to",
              sending: "Sending",
              failed: "Failed",
              chooseTarget: "Target",
              noTargets: "No targets",
              currentChat: "Current",
              count: (n: number) => `${n}`,
            } as unknown as Parameters<typeof ViewerSendDock>[0]["labels"]
          }
          loadTargets={async () => null}
          send={dock.send}
          spawn={dock.spawn}
        />
      );
    }

    const host = doc.createElement("div");
    doc.body.appendChild(host);
    root = createRoot(host);

    Object.defineProperty(window, "innerWidth", { configurable: true, value: 800 });
    Object.defineProperty(window, "innerHeight", { configurable: true, value: 600 });
    setHidden(doc, true);
    await act(async () => {
      root!.render(<Harness />);
    });

    // Hidden spawn skips scroller rect reads, and dock does not claim spawned yet.
    expect(capturedSpawn!({ width: 140, height: 36 })).toBeNull();
    expect(scrollerRectReads).toBe(0);
    const dockEl = doc.querySelector<HTMLElement>(".cv-send-dock")!;
    expect(dockEl).not.toBeNull();
    expect(dockEl.hasAttribute("data-spawned")).toBe(false);

    // Mock dock box and become visible: deferred spawn runs cleanly.
    dockEl.getBoundingClientRect = () =>
      ({ top: 0, bottom: 36, left: 0, right: 140, width: 140, height: 36, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect;
    await act(async () => {
      dispatchVisibility(doc, false);
    });
    expect(scrollerRectReads).toBe(1);
    expect(dockEl.hasAttribute("data-spawned")).toBe(true);
  });
});
