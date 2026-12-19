import { afterAll, beforeAll, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { runInNewContext } from "node:vm";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

type ResizeCallback = (entries: Array<{ contentRect: { width: number } }>) => void;
const resizeCallbacks = new Set<ResizeCallback>();
let simulatedWellWidth = 620;

let dom!: JSDOM;
let host!: HTMLElement;
let root: Root | undefined;
let saved: ReadonlyArray<readonly [string, boolean, unknown]> = [];
const scope = globalThis as Record<string, unknown>;

function setWellWidth(next: number) {
  simulatedWellWidth = next;
  act(() => {
    for (const cb of resizeCallbacks) cb([{ contentRect: { width: next } }]);
  });
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    url: "cmux-page://cmux.agent/index.html",
    pretendToBeVisual: true,
    virtualConsole: new VirtualConsole(),
  });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    location: dom.window.location,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      #cb: ResizeCallback;
      constructor(cb: ResizeCallback) {
        this.#cb = cb;
      }
      observe() {
        resizeCallbacks.add(this.#cb);
        this.#cb([{ contentRect: { width: simulatedWellWidth } }]);
      }
      unobserve() {
        resizeCallbacks.delete(this.#cb);
      }
      disconnect() {
        resizeCallbacks.delete(this.#cb);
      }
    },
    IntersectionObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    addEventListener: dom.window.addEventListener.bind(dom.window),
    removeEventListener: dom.window.removeEventListener.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.getOwnPropertyNames(dom.window))
    if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent)/.test(key) && !(key in scope))
      replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, replacements);
  host = dom.window.document.getElementById("root")!;
});

afterAll(async () => {
  act(() => root?.unmount());
  resizeCallbacks.clear();
  await teardownDom(saved, { scope });
});

test("RenderCard widens horizontally overflowing frames inside a scrollable well with right fade and prominent Open button, and clears when pane widens", async () => {
  const { RenderCard } = await import("../src/agent-session/acpmux/conversation/RenderCard");
  const { ArtifactContext } = await import("../src/agent-session/acpmux/conversation/artifactPreview");
  const { RenderActionContext, ranRenders } = await import("../src/agent-session/acpmux/conversation/renderFrame");

  ranRenders.clear();
  simulatedWellWidth = 620;
  const opened: unknown[] = [];

  root = createRoot(host);
  act(() => {
    root!.render(
      <ArtifactContext.Provider value={(artifact) => opened.push(artifact)}>
        <RenderActionContext.Provider value={{ sessionId: "s-wide" }}>
          <RenderCard call={{ title: "Wide comparison", html: '<div style="min-width:1120px">Wide</div>' }} />
        </RenderActionContext.Provider>
      </ArtifactContext.Provider>,
    );
  });

  const runBtn = [...host.querySelectorAll("button")].find((b) => b.textContent?.includes("Run"))!;
  act(() => runBtn.click());

  const card = host.querySelector(".acpmux-render-card")!;
  const stage = host.querySelector(".acpmux-render-card-stage")!;
  const iframe = host.querySelector("iframe")!;
  const target = iframe.contentWindow!;

  // Responsive report (width === viewportWidth) must not trigger wide mode.
  act(() => {
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", {
        data: { type: "cmux-render-size", height: 420, width: 620, viewportWidth: 620 },
        source: target,
        origin: "null",
      }),
    );
  });
  expect(card.getAttribute("data-wide")).toBeNull();
  expect(stage.getAttribute("data-overflow-x")).toBeNull();
  expect(host.querySelector(".acpmux-render-card-fade-x")).toBeNull();

  // Shrinking the pane on a responsive page must not falsely lock wide mode.
  setWellWidth(500);
  expect(card.getAttribute("data-wide")).toBeNull();

  // Wide page reports natural scrollWidth > viewportWidth -> latches horizontal scroll canvas.
  setWellWidth(620);
  act(() => {
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", {
        data: { type: "cmux-render-size", height: 480, width: 1120, viewportWidth: 620 },
        source: target,
        origin: "null",
      }),
    );
  });
  expect(card.getAttribute("data-wide")).toBe("true");
  expect(stage.getAttribute("data-overflow-x")).toBe("true");
  expect(iframe.style.width).toBe("1120px");
  expect(iframe.style.minWidth).toBe("1120px");
  expect(host.querySelector(".acpmux-render-card-fade-x")).not.toBeNull();

  const openBtn = host.querySelector(".acpmux-render-card-open") as HTMLButtonElement;
  expect(openBtn).not.toBeNull();
  expect(openBtn.getAttribute("data-prominent")).toBe("true");
  act(() => openBtn.click());
  expect(opened.length).toBe(1);

  // Once the pane widens past naturalWidth, wide mode clears cleanly back to 100%.
  setWellWidth(1200);
  expect(card.getAttribute("data-wide")).toBeNull();
  expect(stage.getAttribute("data-overflow-x")).toBeNull();
  expect(iframe.style.width).toBe("");
});

test("RenderCard shows a bottom fade cue with Expand and Open actions when height exceeds 560px collapsed cap", async () => {
  const { RenderCard } = await import("../src/agent-session/acpmux/conversation/RenderCard");
  const { ArtifactContext } = await import("../src/agent-session/acpmux/conversation/artifactPreview");
  const { RenderActionContext, ranRenders } = await import("../src/agent-session/acpmux/conversation/renderFrame");

  ranRenders.clear();
  simulatedWellWidth = 640;
  const opened: unknown[] = [];

  act(() => {
    root!.render(
      <ArtifactContext.Provider value={(artifact) => opened.push(artifact)}>
        <RenderActionContext.Provider value={{ sessionId: "s-tall" }}>
          <RenderCard call={{ title: "Tall report", html: '<div style="height:920px">Tall</div>' }} />
        </RenderActionContext.Provider>
      </ArtifactContext.Provider>,
    );
  });

  const runBtn = [...host.querySelectorAll("button")].find((b) => b.textContent?.includes("Run"))!;
  act(() => runBtn.click());

  const card = host.querySelector(".acpmux-render-card")!;
  const stage = host.querySelector(".acpmux-render-card-stage")!;
  const iframe = host.querySelector("iframe")!;
  const target = iframe.contentWindow!;

  act(() => {
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", {
        data: { type: "cmux-render-size", height: 920, width: 640, viewportWidth: 640 },
        source: target,
        origin: "null",
      }),
    );
  });

  expect(iframe.style.height).toBe("560px");
  expect(card.getAttribute("data-clipped")).toBe("true");
  expect(stage.getAttribute("data-clipped-y")).toBe("true");
  const fadeY = host.querySelector(".acpmux-render-card-fade-y")!;
  expect(fadeY).not.toBeNull();

  // Clicking Expand inside the bottom fade lifts the cap and removes the fade cue.
  const expandBtn = [...fadeY.querySelectorAll("button")].find((b) => b.textContent?.includes("Expand"))!;
  expect(expandBtn).not.toBeNull();
  act(() => expandBtn.click());

  expect(iframe.style.height).toBe("920px");
  expect(card.getAttribute("data-clipped")).toBeNull();
  expect(host.querySelector(".acpmux-render-card-fade-y")).toBeNull();
});

test("Native artifact bootstrap scripts include scrollWidth and viewportWidth in cmux-render-size when wider than zero", () => {
  const swift = readFileSync(
    resolve(import.meta.dir, "../../Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageArtifactFrame.swift"),
    "utf8",
  );
  const start = swift.indexOf("<script>");
  const end = swift.indexOf("</script>", start);
  expect(start).toBeGreaterThan(-1);
  expect(end).toBeGreaterThan(start);
  const script = swift.slice(start + "<script>".length, end);

  const messages: Array<Record<string, unknown>> = [];
  const listeners = new Map<string, Set<(ev: unknown) => void>>();
  const parentHost = {
    postMessage(msg: Record<string, unknown>) {
      messages.push(msg);
    },
  };
  const fakeWindow = {
    parent: parentHost,
    scrollY: 0,
    scrollX: 0,
    addEventListener(type: string, fn: (ev: unknown) => void) {
      let set = listeners.get(type);
      if (!set) {
        set = new Set();
        listeners.set(type, set);
      }
      set.add(fn);
    },
    removeEventListener(type: string, fn: (ev: unknown) => void) {
      listeners.get(type)?.delete(fn);
    },
  };
  const fakeDoc = {
    documentElement: {
      scrollHeight: 640,
      clientHeight: 560,
      scrollWidth: 1120,
      clientWidth: 620,
      firstChild: null,
      insertBefore() {},
    },
    body: {
      scrollHeight: 640,
      scrollWidth: 1120,
      children: [{ getBoundingClientRect: () => ({ height: 640, bottom: 640, width: 1120, right: 1120 }) }],
    },
    head: { firstChild: null, insertBefore() {} },
    open() {},
    write() {},
    close() {},
    createElement: () => ({ textContent: "" }),
  };

  runInNewContext(script, {
    window: fakeWindow,
    parent: parentHost,
    document: fakeDoc,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    EventTarget: dom.window.EventTarget,
    Navigator: dom.window.Navigator,
    ResizeObserver: class {
      observe() {}
    },
    getComputedStyle: () => ({ marginBottom: "0", paddingBottom: "0" }),
    requestAnimationFrame: (cb: () => void) => {
      cb();
      return 1;
    },
    addEventListener: fakeWindow.addEventListener,
    removeEventListener: fakeWindow.removeEventListener,
  });

  for (const fn of Array.from(listeners.get("message") ?? [])) {
    fn({ source: parentHost, data: { type: "cmux-render", html: "<div>wide</div>", css: "" } });
  }

  const sizeMsg = messages.find((m) => m.type === "cmux-render-size");
  expect(sizeMsg).toEqual({ type: "cmux-render-size", height: 640, width: 1120, viewportWidth: 620 });
});
