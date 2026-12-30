// Regression tests proving pre-paint (zero 1-frame snap) resize & initial layout behavior across:
// 1. Diff Viewer (App.tsx): pre-paint viewerWidth measurement so narrow panes start unified
// 2. Files / Code Viewer (MonacoFilePane.tsx): synchronous shared-RO editor.layout without rAF delay
// 3. Files / Markdown Viewer (MarkdownFilePane.tsx): pre-paint useLayoutEffect + body RO outline rail
// 4. Session Info (underSessionInfo.ts): synchronous pre-paint under-card CSS var updates
// 5. Changes / Diff Tree Titles (treeTitles.ts): synchronous pre-paint clip mask on host width resize
import { afterAll, afterEach, describe, expect, mock, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { teardownDom } from "./support/domTeardown";

type MockROEntry = {
  target: Element;
  contentRect?: { width: number; height: number };
};

type MockRORecord = {
  callback: ResizeObserverCallback;
  targets: Set<Element>;
  disconnected: boolean;
};

let roRecords: MockRORecord[] = [];
let queuedRafs: FrameRequestCallback[] = [];

class FakeResizeObserver {
  readonly rec: MockRORecord;
  constructor(callback: ResizeObserverCallback) {
    this.rec = { callback, targets: new Set(), disconnected: false };
    roRecords.push(this.rec);
  }
  observe(target: Element) {
    this.rec.targets.add(target);
  }
  unobserve(target: Element) {
    this.rec.targets.delete(target);
  }
  disconnect() {
    this.rec.targets.clear();
    this.rec.disconnected = true;
  }
}

function fireResize(entries: MockROEntry[]) {
  const full = entries.map(
    (entry) =>
      ({
        target: entry.target,
        contentRect: {
          x: 0,
          y: 0,
          left: 0,
          top: 0,
          width: entry.contentRect?.width ?? (entry.target as HTMLElement).clientWidth,
          height: entry.contentRect?.height ?? (entry.target as HTMLElement).clientHeight,
          right: entry.contentRect?.width ?? (entry.target as HTMLElement).clientWidth,
          bottom: entry.contentRect?.height ?? (entry.target as HTMLElement).clientHeight,
          toJSON() {},
        },
      }) as unknown as ResizeObserverEntry,
  );
  for (const rec of roRecords) {
    const matched = full.filter((e) => rec.targets.has(e.target));
    if (matched.length > 0) rec.callback(matched, rec as unknown as ResizeObserver);
  }
}

const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const fakeRaf = (cb: FrameRequestCallback): number => {
  queuedRafs.push(cb);
  return queuedRafs.length;
};
const fakeCaf = () => {};

const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  customElements: dom.window.customElements,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  MutationObserver: dom.window.MutationObserver,
  ResizeObserver: FakeResizeObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: fakeRaf,
  cancelAnimationFrame: fakeCaf,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
Object.assign(dom.window, {
  ResizeObserver: FakeResizeObserver,
  requestAnimationFrame: fakeRaf,
  cancelAnimationFrame: fakeCaf,
});

// Mock monaco-editor so MonacoFilePane can be tested deterministically in JSDOM.
const monacoCreateCalls: Array<{ options: Record<string, unknown> }> = [];
const monacoLayoutCalls: Array<{ width: number; height: number } | undefined> = [];
void mock.module("monaco-editor/editor/editor.api.js", () => ({
  KeyMod: { CtrlCmd: 2048 },
  KeyCode: { KeyS: 49 },
  editor: {
    defineTheme() {},
    setTheme() {},
    createModel(text: string) {
      return {
        getValue: () => text,
        dispose() {},
      };
    },
    create(_host: HTMLElement, options: Record<string, unknown>) {
      monacoCreateCalls.push({ options });
      return {
        getContainerDomNode: () => _host,
        getModel: () => ({ dispose() {} }),
        setModel() {},
        getValue: () => "",
        updateOptions() {},
        onDidChangeModelContent: () => ({ dispose() {} }),
        addCommand() {},
        layout(dim?: { width: number; height: number }) {
          monacoLayoutCalls.push(dim);
        },
        dispose() {},
      };
    },
  },
}));
void mock.module("monaco-editor/features/register.all.js", () => ({}));
void mock.module("monaco-editor/basic-languages/monaco.contribution.js", () => ({}));

const { useUnderSessionInfo, useUnderSessionInfoRoom } =
  await import("../src/agent-session/acpmux/session-info/underSessionInfo");
const { attachTreeTitles } = await import("../src/agent-session/acpmux/changes/treeTitles");
const { MarkdownOutlineRail } = await import("../src/pages/files/MarkdownFilePane");
const { MonacoFilePane } = await import("../src/pages/files/MonacoFilePane");
const { initialAppState, renderedDiffOptions } = await import("../src/diff-viewer/state");
const { useDiffViewerWidth } = await import("../src/diff-viewer/useDiffViewerWidth");

let activeRoot: Root | null = null;

afterEach(() => {
  if (activeRoot) {
    act(() => activeRoot!.unmount());
    activeRoot = null;
  }
  dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
  const rootEl = dom.window.document.getElementById("root")!;
  rootEl.innerHTML = "";
  queuedRafs = [];
  monacoCreateCalls.length = 0;
  monacoLayoutCalls.length = 0;
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("pre-paint zero-shift resize across Files, Session Info, and Tree Titles", () => {
  test("MonacoFilePane disables automaticLayout and lays out synchronously pre-paint via shared ResizeObserver", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let hostWidth = 640;
    let hostHeight = 480;
    await act(async () => {
      activeRoot!.render(
        <MonacoFilePane
          file={{
            path: "src/index.ts",
            name: "index.ts",
            text: "export const x = 1;\n",
            savedText: "export const x = 1;\n",
            hash: "h1",
            navSeq: 1,
            loadSeq: 1,
            size: 20,
            binary: false,
            readOnly: false,
            loading: false,
            saving: false,
            dirty: false,
          }}
          onChange={() => {}}
          onSave={() => {}}
        />,
      );
      await Promise.resolve();
      await Promise.resolve();
    });

    const host = mount.querySelector<HTMLElement>(".fv-monaco-host")!;
    expect(host).toBeTruthy();
    Object.defineProperty(host, "clientWidth", { configurable: true, get: () => hostWidth });
    Object.defineProperty(host, "clientHeight", { configurable: true, get: () => hostHeight });

    expect(monacoCreateCalls).toHaveLength(1);
    expect(monacoCreateCalls[0]!.options.automaticLayout).toBe(false);

    monacoLayoutCalls.length = 0;
    queuedRafs = [];

    // Resize via pane split / sidebar drag -> must call editor.layout synchronously BEFORE any rAF!
    hostWidth = 420;
    hostHeight = 480;
    fireResize([{ target: host, contentRect: { width: 420, height: 480 } }]);

    expect(monacoLayoutCalls).toEqual([{ width: 420, height: 480 }]);
    expect(queuedRafs).toHaveLength(0);

    // Parked tab suppresses layout until visibility returns.
    monacoLayoutCalls.length = 0;
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    await act(async () => {
      await Promise.resolve();
    });
    hostWidth = 780;
    fireResize([{ target: host, contentRect: { width: 780, height: 480 } }]);
    expect(monacoLayoutCalls).toEqual([]);

    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await act(async () => {
      await Promise.resolve();
    });
    expect(monacoLayoutCalls).toEqual([{ width: 780, height: 480 }]);
  });

  test("MarkdownOutlineRail measures initial heading before first paint and updates synchronously on body resize", async () => {
    const mount = dom.window.document.getElementById("root")!;
    const body = dom.window.document.createElement("div");
    const scroller = dom.window.document.createElement("div");
    const host = dom.window.document.createElement("div");
    const h1 = dom.window.document.createElement("h1");
    h1.textContent = "Intro";
    host.append(h1);
    scroller.append(host);
    body.append(scroller);
    mount.append(body);

    let bodyH = 600;
    let h1Top = 100;
    body.getBoundingClientRect = () =>
      ({ top: 0, left: 0, width: 700, height: bodyH, right: 700, bottom: bodyH, x: 0, y: 0, toJSON() {} }) as DOMRect;
    h1.getBoundingClientRect = () =>
      ({
        top: h1Top,
        left: 0,
        width: 300,
        height: 28,
        right: 300,
        bottom: h1Top + 28,
        x: 0,
        y: h1Top,
        toJSON() {},
      }) as DOMRect;

    function Harness() {
      const bodyRef = useRef<HTMLDivElement | null>(body);
      const scrollRef = useRef<HTMLDivElement | null>(scroller);
      const hostRef = useRef<HTMLDivElement | null>(host);
      return (
        <MarkdownOutlineRail
          headings={[{ level: 1, text: "Intro", slug: "intro", pos: 0 }]}
          activeHeading={0}
          bodyRef={bodyRef}
          scrollRef={scrollRef}
          hostRef={hostRef}
          measureKey="k1"
          onJump={() => {}}
        />
      );
    }

    const railMount = dom.window.document.createElement("div");
    mount.append(railMount);
    activeRoot = createRoot(railMount);
    queuedRafs = [];

    act(() => {
      activeRoot!.render(<Harness />);
    });

    // Must already reflect h1 optical Y (100 + 14 - 8 = 106px) WITHOUT waiting for any rAF!
    const rail = railMount.querySelector<HTMLElement>(".fv-outline-rail")!;
    expect(rail.style.top).toBe("106px");
    expect(queuedRafs).toHaveLength(0);

    // Sidebar drag / pane split changes body size & heading top without firing window.resize.
    // Call fireResize directly (no act() wrapper) to prove flushSync commits before paint!
    h1Top = 140;
    bodyH = 520;
    fireResize([{ target: body, contentRect: { width: 460, height: 520 } }]);

    // Must update synchronously to 140 + 14 - 8 = 146px BEFORE any rAF or act flush!
    expect(rail.style.top).toBe("146px");
    expect(queuedRafs).toHaveLength(0);
  });

  test("useUnderSessionInfo and useUnderSessionInfoRoom update CSS vars synchronously pre-paint on resize", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let panelHeight = 160;
    let panelWidth = 300;
    let cardHeight = 120;

    function Harness() {
      const shellRef = useRef<HTMLDivElement | null>(null);
      const cardRef = useRef<HTMLDivElement | null>(null);
      const [ready, setReady] = useState(false);
      useUnderSessionInfo(ready ? shellRef.current : null, true, false, 12);
      useUnderSessionInfoRoom(ready ? cardRef.current : null);
      return (
        <div
          className="acpmux-shell"
          ref={(el) => {
            shellRef.current = el;
            if (el && !ready) setReady(true);
          }}
        >
          <aside className="acpmux-session-info" />
          <div className="acpmux-main">
            <div className="acpmux-stage" />
          </div>
          <div className="acpmux-cu-card" ref={cardRef} />
        </div>
      );
    }

    const { useState } = await import("react");
    act(() => {
      activeRoot!.render(<Harness />);
    });

    const shell = mount.querySelector<HTMLElement>(".acpmux-shell")!;
    const panel = mount.querySelector<HTMLElement>("aside.acpmux-session-info")!;
    const card = mount.querySelector<HTMLElement>(".acpmux-cu-card")!;
    const ops: string[] = [];
    Object.defineProperty(panel, "offsetTop", { configurable: true, get: () => 40 });
    Object.defineProperty(panel, "offsetHeight", {
      configurable: true,
      get: () => {
        ops.push("read:panel");
        return panelHeight;
      },
    });
    Object.defineProperty(panel, "offsetWidth", { configurable: true, get: () => panelWidth });
    Object.defineProperty(card, "offsetHeight", {
      configurable: true,
      get: () => {
        ops.push("read:card");
        return cardHeight;
      },
    });
    const origSetProp = shell.style.setProperty.bind(shell.style);
    shell.style.setProperty = (prop: string, val: string | null, prio?: string) => {
      ops.push(`write:${prop}`);
      origSetProp(prop, val, prio);
    };

    queuedRafs = [];
    ops.length = 0;
    panelHeight = 220;
    cardHeight = 150;
    fireResize([
      { target: panel, contentRect: { width: panelWidth, height: panelHeight } },
      { target: card, contentRect: { width: 180, height: cardHeight } },
    ]);

    // Must update synchronously pre-paint without waiting for rAF, with ALL Phase-1 reads before ANY Phase-2 write!
    expect(shell.style.getPropertyValue("--acpmux-session-info-under-top")).toBe("268px");
    expect(shell.style.getPropertyValue("--acpmux-session-info-under-room")).toBe("158px");
    expect(queuedRafs).toHaveLength(0);
    const firstWrite = ops.findIndex((o) => o.startsWith("write:"));
    let lastRead = -1;
    for (let i = ops.length - 1; i >= 0; i -= 1) {
      if (ops[i]!.startsWith("read:")) {
        lastRead = i;
        break;
      }
    }
    expect(firstWrite).toBeGreaterThan(0);
    expect(lastRead).toBeLessThan(firstWrite);

    // Parked tab suppresses updates until visible again.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
    await act(async () => {
      await Promise.resolve();
    });
    panelHeight = 260;
    fireResize([{ target: panel, contentRect: { width: panelWidth, height: panelHeight } }]);
    expect(shell.style.getPropertyValue("--acpmux-session-info-under-top")).toBe("268px");

    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await act(async () => {
      await Promise.resolve();
    });
    expect(shell.style.getPropertyValue("--acpmux-session-info-under-top")).toBe("308px");
  });

  test("attachTreeTitles updates clip masks synchronously pre-paint when host width changes", async () => {
    const container = dom.window.document.createElement("div");
    const host = dom.window.document.createElement("div");
    const shadow = host.attachShadow({ mode: "open" });
    const row = dom.window.document.createElement("div");
    row.setAttribute("data-type", "item");
    const content = dom.window.document.createElement("div");
    content.setAttribute("data-item-section", "content");
    const text = dom.window.document.createElement("span");
    text.textContent = "very-long-file-name-that-clips.tsx";
    content.append(text);
    row.append(content);
    shadow.append(row);
    container.append(host);
    dom.window.document.body.append(container);

    let hostWidth = 320;
    let contentWidth = 280;
    Object.defineProperty(host, "clientWidth", { configurable: true, get: () => hostWidth });
    Object.defineProperty(content, "clientWidth", { configurable: true, get: () => contentWidth });
    Object.defineProperty(content, "scrollWidth", { configurable: true, get: () => 220 });
    text.getBoundingClientRect = () =>
      ({ width: 210, height: 18, top: 0, left: 0, right: 210, bottom: 18, x: 0, y: 0, toJSON() {} }) as DOMRect;

    const stop = attachTreeTitles(container, { fadeWidth: 16 });
    try {
      // Flush initial rAF measure at wide width (not clipped).
      for (const cb of queuedRafs.splice(0)) cb(0);
      expect("cmuxClipped" in content.dataset).toBe(false);

      // Pane narrows: host width changes -> must clip synchronously BEFORE any rAF!
      queuedRafs = [];
      hostWidth = 140;
      contentWidth = 110;
      fireResize([{ target: host, contentRect: { width: 140, height: 300 } }]);

      expect("cmuxClipped" in content.dataset).toBe(true);
      expect(queuedRafs).toHaveLength(0);
    } finally {
      stop();
      container.remove();
    }
  });

  test("useDiffViewerWidth measures narrow panes synchronously in useLayoutEffect and ignores 0-width hidden deliveries", async () => {
    const mount = dom.window.document.getElementById("root")!;
    activeRoot = createRoot(mount);

    let viewerWidth = 680;
    const observed: number[] = [];
    let currentLayout = "";

    const { useState } = await import("react");
    function Harness() {
      const ref = useRef<HTMLElement | null>(null);
      const [width, setWidth] = useState(0);
      useDiffViewerWidth(ref, (next) => {
        observed.push(next);
        setWidth(next);
      });
      const state = { ...initialAppState({ payload: {} }, "loading" as never), viewerWidth: width };
      currentLayout = renderedDiffOptions(state).layout;
      return (
        <main
          ref={(el) => {
            ref.current = el;
            if (el) Object.defineProperty(el, "clientWidth", { configurable: true, get: () => viewerWidth });
          }}
        />
      );
    }

    act(() => {
      activeRoot!.render(<Harness />);
    });

    // Narrow split pane (680px < SPLIT_MIN_WIDTH 1000px) resolves to unified BEFORE first paint / before RO!
    expect(observed).toEqual([680]);
    expect(currentLayout).toBe("unified");

    // Hiding/parking the tab (0-width ResizeObserver delivery) must NOT flip back to split.
    const main = mount.querySelector<HTMLElement>("main")!;
    viewerWidth = 0;
    act(() => {
      fireResize([{ target: main, contentRect: { width: 0, height: 0 } }]);
    });
    expect(observed).toEqual([680]);
    expect(currentLayout).toBe("unified");

    // Closing the adjacent split widens the diff pane past 1000px -> switches to split immediately.
    viewerWidth = 1120;
    act(() => {
      fireResize([{ target: main, contentRect: { width: 1120, height: 700 } }]);
    });
    expect(observed).toEqual([680, 1120]);
    expect(currentLayout).toBe("split");
  });
});
