import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useEffect } from "react";
import { createRoot } from "react-dom/client";
import { chipFace, modelFace, providerMark } from "../src/agent-session/acpmux/chipFace";
import { followTextCenter } from "../src/agent-session/acpmux/composerTextCenter";
import { isMcpLifecycleOutput, usefulMcpResponse } from "../src/agent-session/acpmux/conversation/mcpPresentation";
import { ModelRowWindow } from "../src/agent-session/acpmux/ModelRowWindow";
import { commandWorkLabel } from "../src/agent-session/acpmux/session-info/commandWorkLabel";
import {
  isCommandTitle,
  lastSaidLine,
  latestLine,
  namedAction,
} from "../src/agent-session/acpmux/subagents/trayDetail";
import { GridViewport } from "../src/icon-picker/VirtualGrid";
import { CloudPricingSheetPage } from "../src/pages/cloud-pricing/CloudPricingSheetPage";
import { frontmatterRows } from "../src/pages/markdown/frontmatter";
import { Outline } from "../src/pages/markdown/outline";
import { useCardWindow } from "../src/pages/settings/cardWindow";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";

const flushObservers = () => new Promise<void>((resolve) => setImmediate(resolve));

describe("PR #2as parked-tab rAF, ResizeObserver, and scroll deferral", () => {
  let dom: JSDOM;
  let savedGlobals: Record<string, unknown>;
  let nextFrameId: number;
  let queuedFrames: Map<number, FrameRequestCallback>;
  let cancelledIds: number[];
  let resizeCallbacks: Array<{ cb: ResizeObserverCallback; targets: Set<Element> }>;

  beforeEach(() => {
    dom = new JSDOM("<!doctype html><html><body></body></html>");
    nextFrameId = 1;
    queuedFrames = new Map();
    cancelledIds = [];
    resizeCallbacks = [];
    savedGlobals = {
      window: globalThis.window,
      document: globalThis.document,
      Element: globalThis.Element,
      HTMLElement: globalThis.HTMLElement,
      HTMLButtonElement: globalThis.HTMLButtonElement,
      Node: globalThis.Node,
      Event: globalThis.Event,
      CustomEvent: globalThis.CustomEvent,
      MutationObserver: globalThis.MutationObserver,
      ResizeObserver: globalThis.ResizeObserver,
      getComputedStyle: globalThis.getComputedStyle,
      requestAnimationFrame: globalThis.requestAnimationFrame,
      cancelAnimationFrame: globalThis.cancelAnimationFrame,
      IS_REACT_ACT_ENVIRONMENT: (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT,
    };

    const raf = (cb: FrameRequestCallback): number => {
      const id = nextFrameId++;
      queuedFrames.set(id, cb);
      return id;
    };
    const caf = (id: number): void => {
      if (queuedFrames.delete(id)) cancelledIds.push(id);
    };

    class MockResizeObserver {
      private entry: { cb: ResizeObserverCallback; targets: Set<Element> };
      constructor(cb: ResizeObserverCallback) {
        this.entry = { cb, targets: new Set() };
        resizeCallbacks.push(this.entry);
      }
      observe(target: Element) {
        this.entry.targets.add(target);
      }
      unobserve(target: Element) {
        this.entry.targets.delete(target);
      }
      disconnect() {
        this.entry.targets.clear();
      }
    }

    Object.assign(dom.window, {
      requestAnimationFrame: raf,
      cancelAnimationFrame: caf,
      ResizeObserver: MockResizeObserver,
    });
    Object.assign(globalThis, {
      window: dom.window,
      document: dom.window.document,
      Element: dom.window.Element,
      HTMLElement: dom.window.HTMLElement,
      HTMLButtonElement: dom.window.HTMLButtonElement,
      Node: dom.window.Node,
      Event: dom.window.Event,
      CustomEvent: dom.window.CustomEvent,
      MutationObserver: dom.window.MutationObserver,
      ResizeObserver: MockResizeObserver,
      getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
      requestAnimationFrame: raf,
      cancelAnimationFrame: caf,
      IS_REACT_ACT_ENVIRONMENT: true,
    });
  });

  afterEach(() => {
    for (const [key, value] of Object.entries(savedGlobals)) {
      if (value === undefined) delete (globalThis as Record<string, unknown>)[key];
      else (globalThis as Record<string, unknown>)[key] = value;
    }
    dom.window.close();
  });

  const runQueuedFrames = () => {
    const entries = [...queuedFrames.entries()];
    queuedFrames.clear();
    for (const [, cb] of entries) cb(0);
  };

  const fireResize = (target: Element) => {
    for (const { cb, targets } of resizeCallbacks) {
      if (targets.has(target)) {
        cb([{ target } as ResizeObserverEntry], {} as ResizeObserver);
      }
    }
  };

  test("Outline cancels queued scroll rAF on hide, suppresses parked scrolls, and catches up on reveal", async () => {
    const scroller = dom.window.document.createElement("div");
    let scrollTop = 0;
    let heading1Top = 100;
    Object.defineProperties(scroller, {
      scrollHeight: { configurable: true, get: () => 800 },
      clientHeight: { configurable: true, get: () => 300 },
      scrollTop: {
        configurable: true,
        get: () => scrollTop,
        set: (v: number) => {
          scrollTop = v;
        },
      },
    });
    scroller.getBoundingClientRect = () => ({ top: 0 }) as DOMRect;
    dom.window.document.body.append(scroller);

    const h0 = dom.window.document.createElement("h1");
    h0.getBoundingClientRect = () => ({ top: -10 }) as DOMRect;
    const h1 = dom.window.document.createElement("h2");
    h1.getBoundingClientRect = () => ({ top: heading1Top }) as DOMRect;
    const els = [h0, h1];

    const outline = new Outline({
      element: (_pos, index) => els[index] ?? null,
      scroller: () => scroller,
      go: () => {},
    });
    outline.setHeadings([
      { slug: "intro", text: "Intro", level: 1, pos: 0 },
      { slug: "details", text: "Details", level: 2, pos: 50 },
    ]);
    runQueuedFrames();
    expect(outline.getState().active).toBe(0);

    const detach = outline.attach();
    runQueuedFrames();

    // Queue a scroll rAF while visible, then hide before it runs.
    heading1Top = 10;
    scrollTop = 120;
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    expect(queuedFrames.size).toBe(1);

    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    expect(queuedFrames.size).toBe(0);
    expect(cancelledIds.length).toBe(1);
    expect(outline.getState().active).toBe(0);

    // Additional scrolls while parked schedule no frames.
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    expect(queuedFrames.size).toBe(0);

    // Revealing catches up and moves active heading to 1.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(queuedFrames.size).toBe(1);
    runQueuedFrames();
    expect(outline.getState().active).toBe(1);

    detach();
  });

  test("GridViewport defers parked scroll and resize layout reads and catches up on reveal", async () => {
    const scroller = dom.window.document.createElement("div");
    let width = 320;
    let height = 400;
    let scrollTop = 0;
    let widthReads = 0;
    Object.defineProperties(scroller, {
      clientWidth: {
        configurable: true,
        get: () => {
          widthReads++;
          return width;
        },
      },
      clientHeight: { configurable: true, get: () => height },
      scrollTop: {
        configurable: true,
        get: () => scrollTop,
        set: (v: number) => {
          scrollTop = v;
        },
      },
    });
    dom.window.document.body.append(scroller);

    const widths: number[] = [];
    const viewport = new GridViewport(32);
    viewport.onWidth = (w) => widths.push(w);
    viewport.attach(scroller);
    expect(widths).toEqual([320]);
    const readsAfterAttach = widthReads;

    // Park the tab: resize & scroll must not read layout or notify.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();

    width = 480;
    height = 500;
    scrollTop = 64;
    fireResize(scroller);
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    expect(widthReads).toBe(readsAfterAttach);
    expect(widths).toEqual([320]);
    expect(viewport.getSnapshot().height).toBe(400);

    // Revealing catches up with both the resized dimensions AND the parked scroll row/top.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(widths).toEqual([320, 480]);
    expect(viewport.getSnapshot()).toEqual({ row: 16, height: 500, top: 64 });

    // Width-only resize + scroll while parked also catches up both width and scroll row on reveal.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    width = 640;
    scrollTop = 128;
    fireResize(scroller);
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    expect(widths).toEqual([320, 480]);
    expect(viewport.getSnapshot()).toEqual({ row: 16, height: 500, top: 64 });

    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(widths).toEqual([320, 480, 640]);
    expect(viewport.getSnapshot()).toEqual({ row: 32, height: 500, top: 128 });

    viewport.attach(null);
  });

  test("followTextCenter defers parked ui-scale/resize measurements and catches up on reveal", async () => {
    const doc = dom.window.document;
    const box = doc.createElement("div");
    box.className = "acpmux-composer-box";
    box.setAttribute("data-composer-grid", "1");
    const field = doc.createElement("div");
    field.style.lineHeight = "20px";
    field.style.fontSize = "14px";
    field.style.fontFamily = "sans-serif";
    box.append(field);
    doc.body.append(box);

    let canvasMeasures = 0;
    const origCreate = doc.createElement.bind(doc);
    doc.createElement = ((tag: string) => {
      const el = origCreate(tag);
      if (tag === "canvas") {
        (el as unknown as { getContext: () => unknown }).getContext = () => ({
          font: "",
          measureText: () => {
            canvasMeasures++;
            return { actualBoundingBoxAscent: 10 };
          },
        });
      }
      return el;
    }) as typeof doc.createElement;

    const stop = followTextCenter(field);
    expect(stop).toBeDefined();
    expect(canvasMeasures).toBe(1);

    // Park tab and trigger ui-scale change + resize: must not re-probe canvas/DOM.
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    dom.window.dispatchEvent(new dom.window.Event("cmux-ui-scale-change"));
    fireResize(field);
    expect(canvasMeasures).toBe(1);

    // Reveal catches up once.
    doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(canvasMeasures).toBe(2);

    stop?.();
  });

  test("ModelRowWindow defers parked scroll and resize work and catches up on reveal", async () => {
    const doc = dom.window.document;
    const list = doc.createElement("div");
    let scrollTop = 0;
    let clientHeight = 200;
    let clientWidth = 300;
    Object.defineProperties(list, {
      scrollTop: {
        configurable: true,
        get: () => scrollTop,
        set: (v: number) => {
          scrollTop = v;
        },
      },
      clientHeight: { configurable: true, get: () => clientHeight },
      clientWidth: { configurable: true, get: () => clientWidth },
    });
    doc.body.append(list);

    const items = Array.from({ length: 80 }, (_, i) => ({ key: `k-${i}` }));
    let ownCommits = 0;
    const root = createRoot(list);
    await act(async () => {
      root.render(
        <ModelRowWindow
          list={list}
          items={items}
          focus={0}
          followKey="f0"
          resetKey="r0"
          marksKey="m0"
          renderItem={(index) => (
            <div key={items[index]!.key} data-flip={items[index]!.key}>
              {index}
            </div>
          )}
          onShown={() => {}}
          onOwnCommit={() => {
            ownCommits++;
          }}
        />,
      );
    });
    const commitsAfterMount = ownCommits;

    // Park the tab: scroll and resize must not trigger state updates/commits.
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    scrollTop = 600;
    clientHeight = 280;
    await act(async () => {
      list.dispatchEvent(new dom.window.Event("scroll"));
      fireResize(list);
    });
    expect(ownCommits).toBe(commitsAfterMount);

    // Reveal catches up and commits the new viewport.
    await act(async () => {
      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await flushObservers();
    });
    expect(ownCommits).toBeGreaterThan(commitsAfterMount);

    await act(async () => {
      root.unmount();
    });
  });

  test("CloudPricingSheetPage cancels queued reportSize rAF on hide and catches up on reveal", async () => {
    const calls: Array<{ op: string; params: unknown }> = [];
    const client = {
      call: async (op: string, params: unknown) => {
        calls.push({ op, params });
        return {};
      },
      on: () => () => {},
    };

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);

    await act(async () => {
      root.render(<CloudPricingSheetPage client={client as never} />);
    });

    const card = host.firstElementChild as HTMLElement | null;
    if (card) {
      card.getBoundingClientRect = () => ({ height: 420 }) as DOMRect;
    }

    // Mount queued one rAF to report height.
    expect(queuedFrames.size).toBe(1);

    // Hide before the frame runs: frame must be cancelled.
    dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    expect(queuedFrames.size).toBe(0);
    expect(cancelledIds.length).toBe(1);
    expect(calls.filter((c) => c.op === "cmux.cloudPricing.ready").length).toBe(0);

    // Reveal reschedules and reports once the frame fires.
    dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
    await flushObservers();
    expect(queuedFrames.size).toBe(1);
    runQueuedFrames();
    if (card) {
      expect(calls.some((c) => c.op === "cmux.cloudPricing.ready")).toBe(true);
    }

    await act(async () => {
      root.unmount();
    });
  });

  test("useCardWindow defers parked column resize margin reads and catches up on reveal", async () => {
    const doc = dom.window.document;
    const main = doc.createElement("main");
    main.className = "content";
    const column = doc.createElement("div");
    column.className = "column";
    const host = doc.createElement("div");
    column.append(host);
    main.append(column);
    doc.body.append(main);

    let scrollerRectReads = 0;
    Object.defineProperty(main, "clientHeight", { configurable: true, get: () => 600 });
    main.getBoundingClientRect = () => {
      scrollerRectReads++;
      return { top: 0, height: 600 } as DOMRect;
    };

    const keys = ["a", "b", "c"];
    function Harness() {
      const win = useCardWindow(keys, 48);
      useEffect(() => {}, []);
      return (
        <div ref={win.list} className="rows">
          {win.items.map((item) => (
            <div key={item.key} data-index={item.index}>
              {item.key}
            </div>
          ))}
        </div>
      );
    }

    const root = createRoot(host);
    await act(async () => {
      root.render(<Harness />);
    });
    const readsAfterMount = scrollerRectReads;
    expect(readsAfterMount).toBeGreaterThan(0);

    // Park the tab and fire a column resize: no margin rect reads while parked.
    doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "1");
    await flushObservers();
    await act(async () => {
      fireResize(column);
    });
    expect(scrollerRectReads).toBe(readsAfterMount);

    // Reveal catches up with a margin read.
    await act(async () => {
      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await flushObservers();
    });
    expect(scrollerRectReads).toBeGreaterThan(readsAfterMount);

    await act(async () => {
      root.unmount();
    });
  });
});

describe("PR #2as hoisted regex & zero-split/zero-spread helpers", () => {
  test("chipFace providerMark, modelFace, and chipFace preserve router/bracket/name fallback rules", () => {
    expect(providerMark("openrouter/anthropic/claude-opus-5-5[1m]")).toBe("claude");
    expect(providerMark("/claude-sonnet-4")).toBe("claude");
    expect(providerMark("opencode/gpt-6/")).toBe("openai");
    expect(providerMark("o3-mini")).toBe("openai");
    expect(providerMark("google/gemini-3.1-pro")).toBe("gemini");
    expect(providerMark("///")).toBeUndefined();
    expect(providerMark(undefined)).toBeUndefined();

    const fallback = modelFace("opaque-wire-id", "Gemini 3.1 Pro", undefined);
    expect(fallback.mark).toBe("gemini");
    const harnessOnly = chipFace(undefined, "Claude Code", "claude");
    expect(harnessOnly.mark).toBe("claude");
  });

  test("mcpPresentation usefulMcpResponse and isMcpLifecycleOutput preserve exact filtering", () => {
    expect(usefulMcpResponse("waiting...")).toBeUndefined();
    expect(usefulMcpResponse('{"status":"running"}')).toBeUndefined();
    expect(usefulMcpResponse('{"path":"src/a.ts","line":12,"message":"ok","buildTime":4}')).toBe(
      "src/a.ts:12: ok\nsrc/a.ts:12: build Time: 4",
    );
    expect(isMcpLifecycleOutput('"pending…"')).toBe(true);
    expect(isMcpLifecycleOutput('{"content":[{"type":"text","text":"running..."}]}')).toBe(true);
    expect(isMcpLifecycleOutput('{"content":[{"type":"text","text":"done"}]}')).toBe(false);
    expect(isMcpLifecycleOutput('{"status":"waiting","isError":true}')).toBe(false);
  });

  test("trayDetail isCommandTitle, lastSaidLine, namedAction, and latestLine", () => {
    const t = (key: string) => key;
    expect(isCommandTitle("git status")).toBe(true);
    expect(isCommandTitle("find the issue")).toBe(false);
    expect(isCommandTitle("find . -name foo")).toBe(true);
    expect(lastSaidLine("first\n\n- **Closing summary**\n   \n")).toBe("Closing summary");
    expect(lastSaidLine("\n## Done now")).toBe("Done now");
    expect(lastSaidLine("\n\n   \n")).toBeUndefined();
    expect(namedAction(t, "Bash", true)).toBeUndefined();
    expect(latestLine(t, { action: "Bash", actionShell: true, lastMessage: "All tests pass\n" }, false)).toBe(
      "All tests pass",
    );
  });

  test("frontmatterRows handles scalars, comments, block scalars, flow/block lists, and nested maps", () => {
    const yaml = [
      "# header comment",
      'title: "Hello World"',
      "tags: [alpha, 'beta', gamma]",
      "summary: >",
      "  line one",
      "  line two",
      "items:",
      "  - first # inline comment",
      "    continued",
      "  - second",
      "meta:",
      "  owner: team # note",
      "  tier: 1",
    ].join("\n");
    expect(frontmatterRows(yaml)).toEqual([
      { key: "title", value: "Hello World" },
      { key: "tags", value: ["alpha", "beta", "gamma"] },
      { key: "summary", value: "line one line two" },
      { key: "items", value: ["first continued", "second"] },
      { key: "meta", value: "owner: team; tier: 1" },
    ]);
    expect(frontmatterRows("# only comments\n")).toBeNull();
  });

  test("commandWorkLabel handles substitutions, export skip, dedup, and truncation", () => {
    expect(commandWorkLabel("git status")).toBeUndefined();
    expect(commandWorkLabel("SHA=$(git rev-parse HEAD); cmux-ci run --ref $SHA")).toBe(
      "git rev-parse HEAD · cmux-ci run",
    );
    expect(commandWorkLabel("export FOO=$(/usr/bin/git status); cargo test")).toBe("git status · cargo test");
    expect(commandWorkLabel("A=$(one); B=$(two); C=$(three); four $(one)")).toBe("one · two · three …");
  });
});
