import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ClampedText } from "../src/agent-session/acpmux/conversation/ClampedText";
import { wholeLineCut } from "../src/agent-session/acpmux/conversation/lineCut";
import { useButtonMenu } from "../src/pages/feed/menus";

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

describe("Wave 72 hidden-tab guards", () => {
  test("wholeLineCut returns limit without reading layout while page is hidden", () => {
    const doc = installDom();
    const box = doc.createElement("div");
    let rectReads = 0;
    box.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: 0,
        bottom: 400,
        left: 0,
        right: 300,
        width: 300,
        height: 400,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    doc.body.appendChild(box);

    setHidden(doc, true);
    expect(wholeLineCut(box, 160)).toBe(160);
    expect(rectReads).toBe(0);

    setHidden(doc, false);
    expect(wholeLineCut(box, 160)).toBe(160);
    expect(rectReads).toBe(1);
  });

  test("ClampedText skips initial layout read while hidden and measures once visible", async () => {
    const doc = installDom();
    const view = doc.defaultView!;
    let styleReads = 0;
    (view.Range.prototype as unknown as { getClientRects?: () => DOMRectList }).getClientRects = () =>
      [] as unknown as DOMRectList;
    const origStyle = view.getComputedStyle.bind(view);
    view.getComputedStyle = ((el: Element, pseudo?: string | null) => {
      if ((el as HTMLElement).classList?.contains("cv-clamped")) {
        styleReads += 1;
        return { lineHeight: "20px", width: "300px" } as CSSStyleDeclaration;
      }
      return origStyle(el, pseudo);
    }) as typeof view.getComputedStyle;

    const host = doc.createElement("div");
    doc.body.appendChild(host);
    root = createRoot(host);

    setHidden(doc, true);
    await act(async () => {
      root!.render(
        <ClampedText className="cv-clamped" expanded={false} onExpand={() => {}} watch="v1" lines={4}>
          <p>Long paragraph content</p>
        </ClampedText>,
      );
    });
    expect(styleReads).toBe(0);

    const clamped = host.querySelector<HTMLElement>(".cv-clamped")!;
    Object.defineProperty(clamped, "clientWidth", { configurable: true, value: 300 });
    Object.defineProperty(clamped, "clientHeight", { configurable: true, value: 80 });
    Object.defineProperty(clamped, "scrollHeight", { configurable: true, value: 240 });
    clamped.getBoundingClientRect = () =>
      ({
        top: 0,
        bottom: 240,
        left: 0,
        right: 300,
        width: 300,
        height: 240,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      }) as DOMRect;

    await act(async () => {
      dispatchVisibility(doc, false);
    });
    expect(styleReads).toBeGreaterThanOrEqual(1);
    expect(clamped.classList.contains("is-cut")).toBe(true);
  });

  test("useButtonMenu skips hidden getBoundingClientRect and does not mount PageMenu", async () => {
    const doc = installDom();
    const host = doc.createElement("div");
    doc.body.appendChild(host);
    root = createRoot(host);

    let rectReads = 0;
    function Harness() {
      const [menu, openMenu] = useButtonMenu();
      return (
        <div>
          <button
            type="button"
            className="feed-trigger"
            ref={(el) => {
              if (el) {
                el.getBoundingClientRect = () => {
                  rectReads += 1;
                  return {
                    top: 10,
                    bottom: 34,
                    left: 20,
                    right: 80,
                    width: 60,
                    height: 24,
                    x: 20,
                    y: 10,
                    toJSON: () => ({}),
                  } as DOMRect;
                };
              }
            }}
            onClick={(event) => openMenu(event, [{ id: "a", label: "Action", run: () => {} }])}
          >
            More
          </button>
          {menu}
        </div>
      );
    }

    await act(async () => {
      root!.render(<Harness />);
    });
    const btn = host.querySelector<HTMLButtonElement>(".feed-trigger")!;

    setHidden(doc, true);
    await act(async () => {
      btn.click();
    });
    expect(rectReads).toBe(0);
    expect(doc.querySelector(".page-menu")).toBeNull();

    setHidden(doc, false);
    await act(async () => {
      btn.click();
    });
    expect(rectReads).toBe(1);
  });
});
