import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { SceneContextMenu } from "../src/apps/scene/sceneMenus";
import { MachineList } from "../src/pages/cloud/MachineList";
import { createStrings } from "../src/pages/shared/i18n";
import cloudStrings from "../src/pages/cloud/generated/strings.json";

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
    "KeyboardEvent",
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
    KeyboardEvent: dom.window.KeyboardEvent,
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

describe("Wave 74 hidden-tab guards", () => {
  test("SceneContextMenu skips hidden keyboard/contextmenu open and closes open menu on hide", async () => {
    const doc = installDom();
    const host = doc.createElement("div");
    doc.body.appendChild(host);
    root = createRoot(host);

    await act(async () => {
      root!.render(
        <SceneContextMenu value={[{ title: "Open" }]} node="n1" dispatch={() => {}}>
          <button type="button" className="scene-item">
            Item
          </button>
        </SceneContextMenu>,
      );
    });

    const wrap = host.querySelector<HTMLDivElement>(".cmux-app-scene-context")!;
    const btn = host.querySelector<HTMLButtonElement>(".scene-item")!;
    let rectReads = 0;
    btn.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: 20,
        bottom: 44,
        left: 10,
        right: 90,
        width: 80,
        height: 24,
        x: 10,
        y: 20,
        toJSON: () => ({}),
      } as DOMRect;
    };

    // Hidden ContextMenu key and contextmenu click do nothing and never read layout.
    setHidden(doc, true);
    await act(async () => {
      btn.dispatchEvent(
        new doc.defaultView!.KeyboardEvent("keydown", { key: "ContextMenu", bubbles: true, cancelable: true }),
      );
      btn.dispatchEvent(
        new doc.defaultView!.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 15, clientY: 25 }),
      );
    });
    expect(rectReads).toBe(0);
    expect(wrap.hasAttribute("data-popup-open")).toBe(false);

    // Visible ContextMenu key opens menu, and hiding closes it cleanly.
    setHidden(doc, false);
    await act(async () => {
      btn.dispatchEvent(
        new doc.defaultView!.KeyboardEvent("keydown", { key: "ContextMenu", bubbles: true, cancelable: true }),
      );
    });
    expect(rectReads).toBe(1);
    expect(wrap.hasAttribute("data-popup-open")).toBe(true);

    await act(async () => {
      dispatchVisibility(doc, true);
    });
    expect(wrap.hasAttribute("data-popup-open")).toBe(false);
  });

  test("MachineList skips scrollIntoView on selection while hidden", async () => {
    const doc = installDom();
    const host = doc.createElement("div");
    doc.body.appendChild(host);
    root = createRoot(host);

    const strings = createStrings(cloudStrings, ["en"]);
    const rows = [
      { id: "m1", name: "Machine 1", state: "running", kind: "cloud" },
      { id: "m2", name: "Machine 2", state: "running", kind: "cloud" },
    ] as unknown as Parameters<typeof MachineList>[0]["rows"];

    let scrolls = 0;
    const origScroll = doc.defaultView!.HTMLElement.prototype.scrollIntoView;
    doc.defaultView!.HTMLElement.prototype.scrollIntoView = () => {
      scrolls += 1;
    };

    try {
      setHidden(doc, true);
      await act(async () => {
        root!.render(
          <MachineList
            rows={rows}
            layout="list"
            selection="m1"
            strings={strings}
            onSelect={() => {}}
            onOpen={() => {}}
            onPause={() => {}}
            onResume={() => {}}
          />,
        );
      });
      expect(scrolls).toBe(0);
    } finally {
      doc.defaultView!.HTMLElement.prototype.scrollIntoView = origScroll;
    }
  });
});
